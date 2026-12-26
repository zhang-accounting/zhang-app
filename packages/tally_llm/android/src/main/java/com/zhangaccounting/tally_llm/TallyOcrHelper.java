package com.zhangaccounting.tally_llm;

import java.io.Closeable;
import java.io.File;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.Deque;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.LongSupplier;

/**
 * Pure-Java receipt OCR reading-order reconstruction, pixel-budget image
 * downsampling, script selection, request/file lifecycle tracking, async
 * resource leasing, and engine-generation-guarded single-reply job scheduling
 * for {@link TallyLlmPlugin}.
 *
 * <p>Intentionally free of {@code android.*} imports so unit tests compile and
 * execute directly on a standard JDK in CI.
 */
final class TallyOcrHelper {

  static final double LINE_GROUPING_HEIGHT_RATIO = 0.55;
  static final int MIN_OCR_MAX_DIMENSION = 256;
  static final int DEFAULT_OCR_MAX_DIMENSION = 1600;
  static final int MAX_OCR_MAX_DIMENSION = 1600;

  static final int REQUEST_CODE_BASE = 0x5500;
  static final int REQUEST_CODE_SPAN = 1000;
  private static final int MAX_CANCELLED_CAMERA_HISTORY = 32;

  // Standard EXIF orientation tag values (matching ExifInterface constants).
  static final int EXIF_ORIENTATION_ROTATE_180 = 3;
  static final int EXIF_ORIENTATION_ROTATE_90 = 6;
  static final int EXIF_ORIENTATION_ROTATE_270 = 8;

  /**
   * Process-wide registry of temporary receipt photo paths owned by live
   * engines/requests. Startup orphan sweeps exclude any path present here so
   * multi-engine processes never delete another engine's active capture file.
   */
  static final Set<String> ACTIVE_OCR_FILES = ConcurrentHashMap.newKeySet();

  @FunctionalInterface
  interface MainThreadDispatcher {
    void post(Runnable action);
  }

  @FunctionalInterface
  interface OcrWorkRunner {
    void run() throws Exception;
  }

  interface OcrCallback {
    void onSuccess(String text, int lineCount, long elapsedMs);

    void onNoText(long elapsedMs);

    void onCancelled(long elapsedMs);

    void onError(String code, String message);
  }

  /** Immutable bounding box for a recognized OCR line/segment (top-down pixels). */
  static final class TextBox {
    final String text;
    final double left;
    final double top;
    final double right;
    final double bottom;

    TextBox(String text, double left, double top, double right, double bottom) {
      this.text = text;
      this.left = left;
      this.top = top;
      this.right = right;
      this.bottom = bottom;
    }

    double centerY() {
      return (top + bottom) * 0.5;
    }

    double height() {
      return Math.max(bottom - top, 1.0);
    }
  }

  /** Reading-order reconstructed OCR text and visual line count. */
  static final class ReconstructedText {
    static final ReconstructedText EMPTY = new ReconstructedText("", 0);

    final String text;
    final int lineCount;

    ReconstructedText(String text, int lineCount) {
      this.text = text != null ? text : "";
      this.lineCount = Math.max(0, lineCount);
    }

    boolean isEmpty() {
      return lineCount == 0 || text.isEmpty();
    }
  }

  enum Status {
    OK,
    NO_TEXT,
    CANCELLED,
    ERROR
  }

  static final class OcrOutcome {
    final Status status;
    final String text;
    final int lineCount;
    final long elapsedMs;
    final String errorCode;
    final String errorMessage;

    private OcrOutcome(
        Status status,
        String text,
        int lineCount,
        long elapsedMs,
        String errorCode,
        String errorMessage) {
      this.status = status;
      this.text = text;
      this.lineCount = lineCount;
      this.elapsedMs = Math.max(0L, elapsedMs);
      this.errorCode = errorCode;
      this.errorMessage = errorMessage;
    }

    static OcrOutcome ok(String text, int lineCount, long elapsedMs) {
      return new OcrOutcome(Status.OK, text, lineCount, elapsedMs, null, null);
    }

    static OcrOutcome noText(long elapsedMs) {
      return new OcrOutcome(Status.NO_TEXT, "", 0, elapsedMs, null, null);
    }

    static OcrOutcome cancelled(long elapsedMs) {
      return new OcrOutcome(Status.CANCELLED, "", 0, elapsedMs, null, null);
    }

    static OcrOutcome error(String code, String message) {
      return new OcrOutcome(Status.ERROR, "", 0, 0L, code, message);
    }
  }

  /**
   * Reference-counted resource lease for shared native inputs (such as an
   * Android {@code Bitmap}) passed into asynchronous ML Kit {@code Task}s.
   * Ensures the underlying resource is recycled/closed exactly once and ONLY
   * after both the caller and every dispatched async task finish using it.
   */
  static final class DeferredResourceLease {
    private final AtomicInteger refCount = new AtomicInteger(1);
    private final AtomicBoolean released = new AtomicBoolean(false);
    private final Runnable releaseAction;

    DeferredResourceLease(Runnable releaseAction) {
      this.releaseAction = releaseAction;
    }

    boolean acquire() {
      while (true) {
        int current = refCount.get();
        if (current <= 0) {
          return false;
        }
        if (refCount.compareAndSet(current, current + 1)) {
          return true;
        }
      }
    }

    void release() {
      int remaining = refCount.decrementAndGet();
      if (remaining == 0 && released.compareAndSet(false, true)) {
        if (releaseAction != null) {
          releaseAction.run();
        }
      }
    }

    boolean isReleased() {
      return released.get();
    }

    int currentRefCount() {
      return Math.max(0, refCount.get());
    }
  }

  /**
   * Per-request metadata for a launched camera or gallery picker intent.
   * Allocated a unique monotonic {@code requestCode} and bound to the engine's
   * {@code engineGeneration} at launch time.
   */
  static final class PendingPickerRequest {
    final int requestCode;
    final boolean isCamera;
    final File cameraTempFile;
    final int maxDimension;
    final long engineGeneration;
    final long startedAtNanos;
    final Runnable revokeUriAction;
    final OcrCallback callback;
    final AtomicBoolean settled = new AtomicBoolean(false);

    PendingPickerRequest(
        int requestCode,
        boolean isCamera,
        File cameraTempFile,
        int maxDimension,
        long engineGeneration,
        long startedAtNanos,
        Runnable revokeUriAction,
        OcrCallback callback) {
      this.requestCode = requestCode;
      this.isCamera = isCamera;
      this.cameraTempFile = cameraTempFile;
      this.maxDimension = maxDimension;
      this.engineGeneration = engineGeneration;
      this.startedAtNanos = startedAtNanos;
      this.revokeUriAction = revokeUriAction;
      this.callback = callback;
    }

    void revokeUriQuietly() {
      if (revokeUriAction != null) {
        try {
          revokeUriAction.run();
        } catch (Exception ignored) {
          // Best-effort URI permission revocation.
        }
      }
    }
  }

  private static final class CancelledCameraEntry {
    final int requestCode;
    final File tempFile;
    final Runnable revokeUriAction;

    CancelledCameraEntry(int requestCode, File tempFile, Runnable revokeUriAction) {
      this.requestCode = requestCode;
      this.tempFile = tempFile;
      this.revokeUriAction = revokeUriAction;
    }

    void cleanup() {
      if (revokeUriAction != null) {
        try {
          revokeUriAction.run();
        } catch (Exception ignored) {
        }
      }
      TallyFileCopyHelper.deleteQuietly(tempFile);
    }
  }

  /** Result of matching an incoming {@code onActivityResult} request code. */
  static final class PickerResultMatch {
    enum Kind {
      NOT_OWNED,
      LATE_CANCELLED_CLEANED,
      ACTIVE
    }

    static final PickerResultMatch NOT_OWNED = new PickerResultMatch(Kind.NOT_OWNED, null);
    static final PickerResultMatch LATE_CANCELLED_CLEANED =
        new PickerResultMatch(Kind.LATE_CANCELLED_CLEANED, null);

    final Kind kind;
    final PendingPickerRequest request;

    private PickerResultMatch(Kind kind, PendingPickerRequest request) {
      this.kind = kind;
      this.request = request;
    }

    static PickerResultMatch active(PendingPickerRequest request) {
      return new PickerResultMatch(Kind.ACTIVE, request);
    }
  }

  /**
   * Per-engine tracker for unique OCR picker request codes, FileProvider URI
   * revocation, late camera-write cleanup, and engine-scoped file teardown.
   */
  static final class OcrRequestTracker {
    private final Set<String> globalActiveFiles;
    private final Map<Integer, PendingPickerRequest> pendingByCode = new HashMap<>();
    private final Map<Integer, CancelledCameraEntry> cancelledCameraByCode = new HashMap<>();
    private final Deque<Integer> cancelledCameraOrder = new ArrayDeque<>();
    private int nextSequence = 0;

    OcrRequestTracker() {
      this(ACTIVE_OCR_FILES);
    }

    OcrRequestTracker(Set<String> globalActiveFiles) {
      this.globalActiveFiles = globalActiveFiles;
    }

    synchronized boolean hasActivePending() {
      return !pendingByCode.isEmpty();
    }

    synchronized int allocateRequestCode() {
      for (int attempt = 0; attempt < REQUEST_CODE_SPAN; attempt++) {
        int code = REQUEST_CODE_BASE + ((nextSequence++) % REQUEST_CODE_SPAN);
        if (!pendingByCode.containsKey(code) && !cancelledCameraByCode.containsKey(code)) {
          return code;
        }
      }
      return REQUEST_CODE_BASE + ((nextSequence++) % REQUEST_CODE_SPAN);
    }

    synchronized PendingPickerRequest registerPending(
        boolean isCamera,
        File cameraTempFile,
        int maxDimension,
        long engineGeneration,
        long startedAtNanos,
        Runnable revokeUriAction,
        OcrCallback callback) {
      int code = allocateRequestCode();
      registerActiveFile(cameraTempFile, globalActiveFiles);
      PendingPickerRequest req =
          new PendingPickerRequest(
              code,
              isCamera,
              cameraTempFile,
              maxDimension,
              engineGeneration,
              startedAtNanos,
              revokeUriAction,
              callback);
      pendingByCode.put(code, req);
      return req;
    }

    /** Aborts a request whose {@code startActivityForResult} failed immediately. */
    synchronized boolean abortLaunch(int requestCode) {
      PendingPickerRequest req = pendingByCode.remove(requestCode);
      if (req == null) return false;
      req.revokeUriQuietly();
      unregisterAndDeleteFile(req.cameraTempFile, globalActiveFiles);
      return req.settled.compareAndSet(false, true);
    }

    /**
     * Cancels all pending picker requests owned by this engine. Revokes URI
     * permissions, deletes any already-written camera files, retains cancelled
     * camera request codes so late external camera writes are deleted when
     * {@code onActivityResult} returns, and optionally delivers a single
     * {@code cancelled} callback.
     */
    void cancelAllPending(boolean notifyCancelled, long nowNanos) {
      List<PendingPickerRequest> toCancel;
      synchronized (this) {
        toCancel = new ArrayList<>(pendingByCode.values());
        pendingByCode.clear();
        for (PendingPickerRequest req : toCancel) {
          if (req.isCamera && req.cameraTempFile != null) {
            recordCancelledCameraLocked(
                new CancelledCameraEntry(req.requestCode, req.cameraTempFile, req.revokeUriAction));
          }
        }
      }

      for (PendingPickerRequest req : toCancel) {
        boolean won = req.settled.compareAndSet(false, true);
        req.revokeUriQuietly();
        unregisterAndDeleteFile(req.cameraTempFile, globalActiveFiles);
        if (won && notifyCancelled && req.callback != null) {
          long elapsedMs = Math.max(0L, (nowNanos - req.startedAtNanos) / 1_000_000L);
          req.callback.onCancelled(elapsedMs);
        }
      }
    }

    /**
     * Tears down all pending and late-cancelled camera entries owned by this
     * engine on {@code onDetachedFromEngine} without touching files owned by
     * other engines.
     */
    void detachAllOwned() {
      cancelAllPending(false, System.nanoTime());
      List<CancelledCameraEntry> cancelledEntries;
      synchronized (this) {
        cancelledEntries = new ArrayList<>(cancelledCameraByCode.values());
        cancelledCameraByCode.clear();
        cancelledCameraOrder.clear();
      }
      for (CancelledCameraEntry entry : cancelledEntries) {
        entry.cleanup();
      }
    }

    /**
     * Matches an incoming {@code onActivityResult} code against active or
     * recently cancelled camera requests.
     */
    PickerResultMatch onActivityResult(int requestCode) {
      CancelledCameraEntry lateCancelled;
      PendingPickerRequest active;
      synchronized (this) {
        lateCancelled = cancelledCameraByCode.remove(requestCode);
        if (lateCancelled != null) {
          cancelledCameraOrder.remove(requestCode);
          active = null;
        } else {
          active = pendingByCode.remove(requestCode);
        }
      }

      if (lateCancelled != null) {
        // External camera returned after cancellation; revoke permission again
        // and delete any photo written after cancel.
        lateCancelled.cleanup();
        return PickerResultMatch.LATE_CANCELLED_CLEANED;
      }

      if (active == null) {
        return PickerResultMatch.NOT_OWNED;
      }

      active.revokeUriQuietly();
      if (!active.settled.compareAndSet(false, true)) {
        unregisterAndDeleteFile(active.cameraTempFile, globalActiveFiles);
        return PickerResultMatch.LATE_CANCELLED_CLEANED;
      }
      return PickerResultMatch.active(active);
    }

    private void recordCancelledCameraLocked(CancelledCameraEntry entry) {
      cancelledCameraByCode.put(entry.requestCode, entry);
      cancelledCameraOrder.addLast(entry.requestCode);
      while (cancelledCameraOrder.size() > MAX_CANCELLED_CAMERA_HISTORY) {
        Integer oldest = cancelledCameraOrder.pollFirst();
        if (oldest != null) {
          cancelledCameraByCode.remove(oldest);
        }
      }
    }
  }

  /**
   * Tracks an active background OCR job through main-thread delivery against a
   * monotonic {@code engineGeneration}.
   *
   * <p>Guarantees:
   * <ul>
   *   <li>{@link #cancelAndCleanup(boolean, long)} atomically claims terminal
   *       reply ownership BEFORE notifying the background thread, so an
   *       explicit cancel can NEVER lose the race and hang Dart's scan Future,
   *       while engine detach ({@code notifyCancelled=false}) claims ownership
   *       and suppresses all callbacks.</li>
   *   <li>Temporary camera files are always deleted and unregistered from
   *       {@link #ACTIVE_OCR_FILES} on completion, error, cancel, or detach.</li>
   *   <li>The Flutter {@code Result} callback is invoked at most once.</li>
   * </ul>
   */
  static final class ActiveOcrJob {
    final File tempFile;
    final long engineGeneration;
    final long startedAtNanos;
    final AtomicBoolean cancelled = new AtomicBoolean(false);

    private final AtomicBoolean replied = new AtomicBoolean(false);
    private final AtomicReference<Closeable> activeStream = new AtomicReference<>();
    private final AtomicReference<Runnable> cancelHook = new AtomicReference<>();
    private final Set<String> globalActiveFiles;
    private final OcrCallback callback;

    ActiveOcrJob(File tempFile, long engineGeneration, long startedAtNanos, OcrCallback callback) {
      this(tempFile, engineGeneration, startedAtNanos, callback, ACTIVE_OCR_FILES);
    }

    ActiveOcrJob(
        File tempFile,
        long engineGeneration,
        long startedAtNanos,
        OcrCallback callback,
        Set<String> globalActiveFiles) {
      this.tempFile = tempFile;
      this.engineGeneration = engineGeneration;
      this.startedAtNanos = startedAtNanos;
      this.callback = callback;
      this.globalActiveFiles = globalActiveFiles;
      registerActiveFile(tempFile, globalActiveFiles);
    }

    boolean isCancelled() {
      return cancelled.get();
    }

    long elapsedMs(long nowNanos) {
      return Math.max(0L, (nowNanos - startedAtNanos) / 1_000_000L);
    }

    void attachStream(Closeable stream) {
      activeStream.set(stream);
      if (cancelled.get()) {
        TallyFileCopyHelper.closeQuietly(activeStream.getAndSet(null));
      }
    }

    void clearStream() {
      activeStream.set(null);
    }

    void setCancelHook(Runnable hook) {
      cancelHook.set(hook);
      if (cancelled.get()) {
        Runnable r = cancelHook.getAndSet(null);
        if (r != null) {
          r.run();
        }
      }
    }

    void clearCancelHook() {
      cancelHook.set(null);
    }

    void cleanupTempFile() {
      unregisterAndDeleteFile(tempFile, globalActiveFiles);
    }

    void dispatchToMain(
        OcrOutcome outcome,
        MainThreadDispatcher dispatcher,
        LongSupplier currentEngineGeneration,
        Runnable onMainSettled) {
      // OCR never passes temporary camera files back to Dart; delete immediately.
      cleanupTempFile();

      // Do NOT blindly set replied=true here: if cancelAndCleanup is executing
      // concurrently on the main thread, cancelAndCleanup owns the single
      // terminal reply (or detach suppression).
      if (cancelled.get() || currentEngineGeneration.getAsLong() != engineGeneration) {
        if (onMainSettled != null) {
          onMainSettled.run();
        }
        return;
      }

      dispatcher.post(
          () -> {
            try {
              if (cancelled.get() || currentEngineGeneration.getAsLong() != engineGeneration) {
                return;
              }
              deliverOnceOnMain(outcome);
            } finally {
              if (onMainSettled != null) {
                onMainSettled.run();
              }
            }
          });
    }

    void deliverOnceOnMain(OcrOutcome outcome) {
      cleanupTempFile();
      if (cancelled.get()) {
        return;
      }
      if (!replied.compareAndSet(false, true)) {
        return;
      }
      switch (outcome.status) {
        case OK:
          callback.onSuccess(outcome.text, outcome.lineCount, outcome.elapsedMs);
          break;
        case NO_TEXT:
          callback.onNoText(outcome.elapsedMs);
          break;
        case CANCELLED:
          callback.onCancelled(outcome.elapsedMs);
          break;
        case ERROR:
          callback.onError(
              outcome.errorCode != null ? outcome.errorCode : "OCR_FAILED",
              outcome.errorMessage != null
                  ? outcome.errorMessage
                  : "Offline text recognition failed");
          break;
      }
    }

    /**
     * Atomically claims terminal reply ownership FIRST (and delivers a single
     * {@code cancelled} reply when {@code notifyCancelled} is true, or
     * suppresses all replies on detach when {@code false}), and ONLY THEN
     * closes streams, triggers {@code cancelHook}, and deletes the temp file.
     */
    void cancelAndCleanup(boolean notifyCancelled, long nowNanos) {
      cancelled.set(true);
      boolean wonReply = replied.compareAndSet(false, true);
      if (wonReply && notifyCancelled) {
        callback.onCancelled(elapsedMs(nowNanos));
      }

      TallyFileCopyHelper.closeQuietly(activeStream.getAndSet(null));
      Runnable hook = cancelHook.getAndSet(null);
      if (hook != null) {
        try {
          hook.run();
        } catch (Exception ignored) {
          // Best-effort cancellation hook.
        }
      }
      cleanupTempFile();
    }
  }

  private static final class LineGroup {
    final List<TextBox> items = new ArrayList<>();
    double sumCenterY = 0.0;
    double sumHeight = 0.0;

    LineGroup(TextBox first) {
      add(first);
    }

    void add(TextBox box) {
      items.add(box);
      sumCenterY += box.centerY();
      sumHeight += box.height();
    }

    double avgCenterY() {
      return sumCenterY / items.size();
    }

    double avgHeight() {
      return sumHeight / items.size();
    }
  }

  private TallyOcrHelper() {}

  /**
   * Executes background OCR work while catching {@link OutOfMemoryError} as
   * well as checked/runtime exceptions, converting them cleanly into
   * {@link OcrOutcome} without crashing the process.
   */
  static OcrOutcome runWithOomGuard(ActiveOcrJob job, OcrWorkRunner runner) {
    try {
      runner.run();
      return null;
    } catch (InterruptedException ie) {
      Thread.currentThread().interrupt();
      return OcrOutcome.cancelled(job.elapsedMs(System.nanoTime()));
    } catch (OutOfMemoryError oom) {
      job.cleanupTempFile();
      if (job.isCancelled()) {
        return OcrOutcome.cancelled(job.elapsedMs(System.nanoTime()));
      }
      return OcrOutcome.error("OCR_FAILED", "Insufficient memory to decode receipt image");
    } catch (Exception e) {
      if (job.isCancelled()) {
        return OcrOutcome.cancelled(job.elapsedMs(System.nanoTime()));
      }
      String msg = e.getMessage() != null ? e.getMessage() : e.getClass().getSimpleName();
      return OcrOutcome.error("OCR_FAILED", msg);
    }
  }

  static void registerActiveFile(File file, Set<String> registry) {
    if (file == null || registry == null) return;
    registry.add(file.getAbsolutePath());
  }

  static void unregisterAndDeleteFile(File file, Set<String> registry) {
    if (file == null) return;
    try {
      TallyFileCopyHelper.deleteQuietly(file);
    } finally {
      if (registry != null) {
        registry.remove(file.getAbsolutePath());
      }
    }
  }

  /**
   * Deletes stale orphaned receipt photos left in {@code ocrDir} (e.g. from a
   * previous process killed during camera capture) while preserving any file
   * currently registered in {@code activeFiles} across live engines.
   */
  static int sweepOrphanFiles(File ocrDir, Set<String> activeFiles) {
    if (ocrDir == null || !ocrDir.isDirectory()) return 0;
    File[] files = ocrDir.listFiles();
    if (files == null) return 0;
    int removed = 0;
    for (File f : files) {
      if (f == null || !f.isFile()) continue;
      if (activeFiles != null && activeFiles.contains(f.getAbsolutePath())) {
        continue;
      }
      if (f.delete()) {
        removed++;
      }
    }
    return removed;
  }

  /** Clamps caller-requested image dimension strictly within {@code [256, 1600]}. */
  static int clampMaxDimension(int requested) {
    if (requested <= 0) {
      return DEFAULT_OCR_MAX_DIMENSION;
    }
    if (requested < MIN_OCR_MAX_DIMENSION) {
      return MIN_OCR_MAX_DIMENSION;
    }
    if (requested > MAX_OCR_MAX_DIMENSION) {
      return MAX_OCR_MAX_DIMENSION;
    }
    return requested;
  }

  /**
   * Reconstructs receipt reading order from top-down bounding boxes:
   * clusters boxes sharing a horizontal row by Y center (tolerance
   * {@value #LINE_GROUPING_HEIGHT_RATIO} of line height), sorts boxes within
   * each row left-to-right by X, joins row tokens with a single space, and
   * joins rows with {@code "\n"}.
   */
  static ReconstructedText reconstructReadingOrder(List<TextBox> rawBoxes) {
    if (rawBoxes == null || rawBoxes.isEmpty()) {
      return ReconstructedText.EMPTY;
    }

    List<TextBox> items = new ArrayList<>(rawBoxes.size());
    for (TextBox box : rawBoxes) {
      if (box == null || box.text == null) continue;
      String trimmed = box.text.trim();
      if (trimmed.isEmpty()) continue;
      items.add(new TextBox(trimmed, box.left, box.top, box.right, box.bottom));
    }
    if (items.isEmpty()) {
      return ReconstructedText.EMPTY;
    }

    items.sort(
        Comparator.comparingDouble(TextBox::centerY)
            .thenComparingDouble(b -> b.left));

    List<LineGroup> groups = new ArrayList<>();
    for (TextBox item : items) {
      if (!groups.isEmpty()) {
        LineGroup last = groups.get(groups.size() - 1);
        double tolerance = Math.max(item.height(), last.avgHeight()) * LINE_GROUPING_HEIGHT_RATIO;
        if (Math.abs(item.centerY() - last.avgCenterY()) <= tolerance) {
          last.add(item);
          continue;
        }
      }
      groups.add(new LineGroup(item));
    }

    groups.sort(Comparator.comparingDouble(LineGroup::avgCenterY));

    StringBuilder sb = new StringBuilder();
    int lineCount = 0;
    for (LineGroup group : groups) {
      group.items.sort(Comparator.comparingDouble(b -> b.left));
      StringBuilder lineBuilder = new StringBuilder();
      for (TextBox box : group.items) {
        if (lineBuilder.length() > 0) {
          lineBuilder.append(' ');
        }
        lineBuilder.append(box.text);
      }
      if (lineBuilder.length() > 0) {
        if (lineCount > 0) {
          sb.append('\n');
        }
        sb.append(lineBuilder);
        lineCount++;
      }
    }

    return lineCount == 0
        ? ReconstructedText.EMPTY
        : new ReconstructedText(sb.toString(), lineCount);
  }

  /**
   * Returns {@code true} if {@code text} contains Hiragana, Katakana, or
   * half-width Katakana code points, strongly indicating a Japanese receipt.
   */
  static boolean containsJapaneseKana(String text) {
    if (text == null || text.isEmpty()) return false;
    for (int i = 0; i < text.length(); i++) {
      char c = text.charAt(i);
      if ((c >= 0x3040 && c <= 0x309F)
          || (c >= 0x30A0 && c <= 0x30FF)
          || (c >= 0xFF65 && c <= 0xFF9F)) {
        return true;
      }
    }
    return false;
  }

  /**
   * Chooses between offline Chinese+Latin and Japanese+Latin ML Kit outputs:
   * prefers Japanese when Japanese Kana is detected; otherwise prefers Chinese
   * (which covers Simplified/Traditional Chinese and Latin/English), falling
   * back to Japanese when Chinese produced no text.
   */
  static ReconstructedText selectBestScriptResult(
      ReconstructedText chineseResult, ReconstructedText japaneseResult) {
    ReconstructedText zh = chineseResult != null ? chineseResult : ReconstructedText.EMPTY;
    ReconstructedText ja = japaneseResult != null ? japaneseResult : ReconstructedText.EMPTY;

    if (!ja.isEmpty() && containsJapaneseKana(ja.text)) {
      return ja;
    }
    if (!zh.isEmpty()) {
      return zh;
    }
    return ja;
  }

  /**
   * Computes a power-of-two {@code BitmapFactory.Options.inSampleSize} that
   * keeps the decoded longest edge strictly {@code <= clampedMaxDimension} (and
   * pixel count {@code <= clampedMaxDimension^2}) so intermediate ARGB_8888
   * allocations stay strictly bounded (~10 MiB at 1600px) and never spike to
   * 48+ MiB on 3199x3199 or higher-resolution photos.
   */
  static int computeInSampleSize(int width, int height, int maxDimension) {
    if (width <= 0 || height <= 0 || maxDimension <= 0) {
      return 1;
    }
    int limit = clampMaxDimension(maxDimension);
    int longest = Math.max(width, height);
    int sampleSize = 1;
    while (((longest + sampleSize - 1) / sampleSize) > limit) {
      if (sampleSize > (Integer.MAX_VALUE / 2)) {
        break;
      }
      sampleSize *= 2;
    }
    return sampleSize;
  }

  /** Maps an EXIF orientation integer to clockwise rotation degrees for ML Kit. */
  static int exifOrientationToDegrees(int exifOrientation) {
    switch (exifOrientation) {
      case EXIF_ORIENTATION_ROTATE_90:
        return 90;
      case EXIF_ORIENTATION_ROTATE_180:
        return 180;
      case EXIF_ORIENTATION_ROTATE_270:
        return 270;
      default:
        return 0;
    }
  }
}
