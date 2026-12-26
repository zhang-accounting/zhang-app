package com.zhangaccounting.tally_llm;

import java.io.Closeable;
import java.io.File;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.LongSupplier;

/**
 * Pure-Java receipt OCR reading-order reconstruction, image downsampling math,
 * script selection, and engine-generation-guarded single-reply job scheduler
 * for {@link TallyLlmPlugin}.
 *
 * <p>Intentionally free of {@code android.*} imports so unit tests compile and
 * execute directly on a standard JDK in CI.
 */
final class TallyOcrHelper {

  static final double LINE_GROUPING_HEIGHT_RATIO = 0.55;

  // Standard EXIF orientation tag values (matching ExifInterface constants).
  static final int EXIF_ORIENTATION_ROTATE_180 = 3;
  static final int EXIF_ORIENTATION_ROTATE_90 = 6;
  static final int EXIF_ORIENTATION_ROTATE_270 = 8;

  @FunctionalInterface
  interface MainThreadDispatcher {
    void post(Runnable action);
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
   * Tracks an active OCR job through main-thread delivery against a monotonic
   * {@code engineGeneration}. Guarantees:
   * <ul>
   *   <li>Temporary camera files are always deleted on completion, error,
   *       cancellation, or engine detach.</li>
   *   <li>The Flutter {@code Result} callback is invoked at most once.</li>
   *   <li>Detaching the engine suppresses any stale main-thread reply.</li>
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
    private final OcrCallback callback;

    ActiveOcrJob(File tempFile, long engineGeneration, long startedAtNanos, OcrCallback callback) {
      this.tempFile = tempFile;
      this.engineGeneration = engineGeneration;
      this.startedAtNanos = startedAtNanos;
      this.callback = callback;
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

    void dispatchToMain(
        OcrOutcome outcome,
        MainThreadDispatcher dispatcher,
        LongSupplier currentEngineGeneration,
        Runnable onMainSettled) {
      // OCR never passes temporary camera files back to Dart; delete immediately.
      TallyFileCopyHelper.deleteQuietly(tempFile);

      if (cancelled.get() || currentEngineGeneration.getAsLong() != engineGeneration) {
        replied.set(true);
        if (onMainSettled != null) {
          onMainSettled.run();
        }
        return;
      }

      dispatcher.post(
          () -> {
            try {
              if (cancelled.get() || currentEngineGeneration.getAsLong() != engineGeneration) {
                replied.set(true);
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
      TallyFileCopyHelper.deleteQuietly(tempFile);
      if (cancelled.get()) {
        replied.set(true);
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
     * Cancels the job, closes any open stream, runs any cancel hook, deletes
     * the temporary photo file, and optionally delivers a single cancelled
     * reply (false on engine detach so a detached FlutterJNI Result is never
     * invoked).
     */
    void cancelAndCleanup(boolean notifyCancelled, long nowNanos) {
      cancelled.set(true);
      TallyFileCopyHelper.closeQuietly(activeStream.getAndSet(null));
      Runnable hook = cancelHook.getAndSet(null);
      if (hook != null) {
        try {
          hook.run();
        } catch (Exception ignored) {
          // Best-effort cancellation hook.
        }
      }
      TallyFileCopyHelper.deleteQuietly(tempFile);
      if (replied.compareAndSet(false, true) && notifyCancelled) {
        callback.onCancelled(elapsedMs(nowNanos));
      }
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
   * Computes a power-of-two {@code BitmapFactory.Options.inSampleSize} so the
   * decoded bitmap stays close to {@code maxDimension} without loading full
   * multi-megapixel images into RAM.
   */
  static int computeInSampleSize(int width, int height, int maxDimension) {
    if (width <= 0 || height <= 0 || maxDimension <= 0) {
      return 1;
    }
    int longest = Math.max(width, height);
    int sampleSize = 1;
    while ((longest / (sampleSize * 2)) >= maxDimension) {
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
