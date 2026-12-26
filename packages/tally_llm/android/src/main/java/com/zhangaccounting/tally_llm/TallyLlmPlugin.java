package com.zhangaccounting.tally_llm;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Rect;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.provider.MediaStore;
import android.provider.OpenableColumns;

import androidx.exifinterface.media.ExifInterface;

import com.google.android.gms.tasks.Tasks;
import com.google.mlkit.vision.common.InputImage;
import com.google.mlkit.vision.text.Text;
import com.google.mlkit.vision.text.TextRecognition;
import com.google.mlkit.vision.text.TextRecognizer;
import com.google.mlkit.vision.text.chinese.ChineseTextRecognizerOptions;
import com.google.mlkit.vision.text.japanese.JapaneseTextRecognizerOptions;

import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.PluginRegistry;

/**
 * Lightweight Android plugin side of {@code tally_llm}.
 *
 * <p>Provides:
 * <ul>
 *   <li>Document picking via {@link Intent#ACTION_OPEN_DOCUMENT} and a no-op
 *       {@code excludeFromBackup} on {@code com.zhangaccounting.tally_llm/storage}.</li>
 *   <li>100% offline receipt OCR via {@link MediaStore#ACTION_IMAGE_CAPTURE}
 *       (with cache-only {@link TallyOcrFileProvider}),
 *       {@link Intent#ACTION_OPEN_DOCUMENT} ({@code image/*}), downsampled
 *       bitmap decoding, and bundled ML Kit Chinese/Japanese recognizers on
 *       {@code com.zhangaccounting.tally_llm/ocr}.</li>
 * </ul>
 *
 * <p>All background jobs are tracked through main-thread delivery against a
 * monotonic {@code engineGeneration} with atomic single-reply guards so
 * detaching or cancelling always deletes temporary files and never invokes a
 * detached or duplicate {@code Result}.
 */
public final class TallyLlmPlugin
    implements FlutterPlugin,
        MethodChannel.MethodCallHandler,
        ActivityAware,
        PluginRegistry.ActivityResultListener {

  private static final String STORAGE_CHANNEL = "com.zhangaccounting.tally_llm/storage";
  private static final String OCR_CHANNEL = "com.zhangaccounting.tally_llm/ocr";
  private static final String OCR_ENGINE_NAME = "mlkit";
  private static final String OCR_CACHE_SUBDIR = "tally_ocr";
  private static final int DEFAULT_OCR_MAX_DIMENSION = 1600;

  private static final int REQUEST_CODE_PICK_GGUF = 0x5441;
  private static final int REQUEST_CODE_OCR_CAMERA = 0x5442;
  private static final int REQUEST_CODE_OCR_GALLERY = 0x5443;

  private final Handler mainHandler = new Handler(Looper.getMainLooper());
  private final Object jobsLock = new Object();
  private final Set<TallyFileCopyHelper.ActiveCopyJob> activeCopyJobs = new HashSet<>();
  private final Set<TallyOcrHelper.ActiveOcrJob> activeOcrJobs = new HashSet<>();
  private final AtomicLong engineGeneration = new AtomicLong(0L);

  private ExecutorService ioExecutor;
  private ExecutorService ocrExecutor;
  private Context applicationContext;
  private MethodChannel storageChannel;
  private MethodChannel ocrChannel;
  private Activity activity;
  private ActivityPluginBinding activityBinding;

  // Storage document picker pending state.
  private MethodChannel.Result pendingPickResult;
  private long pendingPickMaxBytes = -1L;

  // Receipt OCR picker pending state (before image is returned to onActivityResult).
  private PendingOcrPicker pendingOcrPicker;

  private static final class PendingOcrPicker {
    final int requestCode;
    final MethodChannel.Result result;
    final File cameraTempFile;
    final int maxDimension;
    final long startedAtNanos;
    final AtomicBoolean settled = new AtomicBoolean(false);

    PendingOcrPicker(
        int requestCode,
        MethodChannel.Result result,
        File cameraTempFile,
        int maxDimension,
        long startedAtNanos) {
      this.requestCode = requestCode;
      this.result = result;
      this.cameraTempFile = cameraTempFile;
      this.maxDimension = maxDimension;
      this.startedAtNanos = startedAtNanos;
    }

    void cancel(boolean notifyCancelled) {
      TallyFileCopyHelper.deleteQuietly(cameraTempFile);
      if (settled.compareAndSet(false, true) && notifyCancelled) {
        long elapsedMs = Math.max(0L, (System.nanoTime() - startedAtNanos) / 1_000_000L);
        result.success(ocrPayload("cancelled", "", 0, elapsedMs));
      }
    }
  }

  @Override
  public void onAttachedToEngine(FlutterPluginBinding binding) {
    engineGeneration.incrementAndGet();
    applicationContext = binding.getApplicationContext();
    ioExecutor = Executors.newSingleThreadExecutor();
    ocrExecutor = Executors.newSingleThreadExecutor();

    storageChannel = new MethodChannel(binding.getBinaryMessenger(), STORAGE_CHANNEL);
    storageChannel.setMethodCallHandler(this);

    ocrChannel = new MethodChannel(binding.getBinaryMessenger(), OCR_CHANNEL);
    ocrChannel.setMethodCallHandler(this::onOcrMethodCall);
  }

  @Override
  public void onDetachedFromEngine(FlutterPluginBinding binding) {
    // Advance engine generation first so any queued main-thread runnable
    // immediately discards its result and deletes its temp file.
    engineGeneration.incrementAndGet();

    if (storageChannel != null) {
      storageChannel.setMethodCallHandler(null);
      storageChannel = null;
    }
    if (ocrChannel != null) {
      ocrChannel.setMethodCallHandler(null);
      ocrChannel = null;
    }

    pendingPickResult = null;
    pendingPickMaxBytes = -1L;

    PendingOcrPicker ocrPicker = pendingOcrPicker;
    pendingOcrPicker = null;
    if (ocrPicker != null) {
      ocrPicker.cancel(false);
    }

    List<TallyFileCopyHelper.ActiveCopyJob> copyJobsToCancel;
    List<TallyOcrHelper.ActiveOcrJob> ocrJobsToCancel;
    synchronized (jobsLock) {
      copyJobsToCancel = new ArrayList<>(activeCopyJobs);
      activeCopyJobs.clear();
      ocrJobsToCancel = new ArrayList<>(activeOcrJobs);
      activeOcrJobs.clear();
    }
    for (TallyFileCopyHelper.ActiveCopyJob job : copyJobsToCancel) {
      // Interrupt blocked streams and delete undelivered temp files without
      // invoking a detached FlutterJNI Result.
      job.cancelAndCleanup(
          "DETACHED", "Plugin detached before selected file could be copied", false);
    }
    long now = System.nanoTime();
    for (TallyOcrHelper.ActiveOcrJob job : ocrJobsToCancel) {
      job.cancelAndCleanup(false, now);
    }

    ExecutorService copyExec = ioExecutor;
    ioExecutor = null;
    if (copyExec != null) {
      copyExec.shutdownNow();
    }

    ExecutorService ocrExec = ocrExecutor;
    ocrExecutor = null;
    if (ocrExec != null) {
      ocrExec.shutdownNow();
    }

    cleanupOcrCacheDir(applicationContext);
    applicationContext = null;
  }

  @Override
  public void onAttachedToActivity(ActivityPluginBinding binding) {
    activity = binding.getActivity();
    activityBinding = binding;
    binding.addActivityResultListener(this);
  }

  @Override
  public void onDetachedFromActivityForConfigChanges() {
    detachActivity(false);
  }

  @Override
  public void onReattachedToActivityForConfigChanges(ActivityPluginBinding binding) {
    onAttachedToActivity(binding);
  }

  @Override
  public void onDetachedFromActivity() {
    detachActivity(true);
  }

  private void detachActivity(boolean cancelPending) {
    if (activityBinding != null) {
      activityBinding.removeActivityResultListener(this);
      activityBinding = null;
    }
    activity = null;
    if (cancelPending) {
      if (pendingPickResult != null) {
        MethodChannel.Result callback = pendingPickResult;
        pendingPickResult = null;
        pendingPickMaxBytes = -1L;
        callback.success(null);
      }
      if (pendingOcrPicker != null) {
        PendingOcrPicker picker = pendingOcrPicker;
        pendingOcrPicker = null;
        picker.cancel(true);
      }
    }
  }

  // MARK: - Storage Channel

  @Override
  public void onMethodCall(MethodCall call, MethodChannel.Result result) {
    switch (call.method) {
      case "excludeFromBackup":
        // Android has no iCloud backup attribute; always succeeds.
        result.success(Boolean.TRUE);
        break;
      case "pickLocalGgufFile":
        handlePickLocalGgufFile(call, result);
        break;
      default:
        result.notImplemented();
        break;
    }
  }

  private void handlePickLocalGgufFile(MethodCall call, MethodChannel.Result result) {
    if (activity == null) {
      result.error("NO_ACTIVITY", "No active Android activity for document picker", null);
      return;
    }
    if (pendingPickResult != null) {
      result.error("PENDING_PICK", "A file picker session is already active", null);
      return;
    }

    long maxBytes = -1L;
    Object rawMax = call.argument("maxBytes");
    if (rawMax instanceof Number) {
      long value = ((Number) rawMax).longValue();
      if (value > 0L) {
        maxBytes = value;
      }
    }

    Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
    intent.addCategory(Intent.CATEGORY_OPENABLE);
    intent.setType("*/*");

    pendingPickResult = result;
    pendingPickMaxBytes = maxBytes;
    try {
      activity.startActivityForResult(intent, REQUEST_CODE_PICK_GGUF);
    } catch (Exception e) {
      pendingPickResult = null;
      pendingPickMaxBytes = -1L;
      result.error("PICKER_LAUNCH_FAILED", e.getMessage(), null);
    }
  }

  // MARK: - Offline Receipt OCR Channel

  private void onOcrMethodCall(MethodCall call, MethodChannel.Result result) {
    switch (call.method) {
      case "scanFromCamera":
        handleScanFromCamera(call, result);
        break;
      case "scanFromGallery":
        handleScanFromGallery(call, result);
        break;
      case "cancelActiveScan":
        handleCancelActiveOcr(result);
        break;
      default:
        result.notImplemented();
        break;
    }
  }

  private int parseMaxOcrDimension(MethodCall call) {
    Object raw = call.argument("maxImageDimension");
    if (raw instanceof Number) {
      int value = ((Number) raw).intValue();
      if (value >= 256 && value <= 4096) {
        return value;
      }
    }
    return DEFAULT_OCR_MAX_DIMENSION;
  }

  private boolean hasActiveOcrSession() {
    if (pendingOcrPicker != null) return true;
    synchronized (jobsLock) {
      return !activeOcrJobs.isEmpty();
    }
  }

  private void handleScanFromCamera(MethodCall call, MethodChannel.Result result) {
    if (activity == null || applicationContext == null) {
      result.error("NO_ACTIVITY", "No active Android activity for camera capture", null);
      return;
    }
    if (hasActiveOcrSession()) {
      result.error("SCAN_ALREADY_ACTIVE", "A receipt scan is already in progress", null);
      return;
    }

    PackageManager pm = activity.getPackageManager();
    if (pm == null || !pm.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)) {
      result.error("CAMERA_UNAVAILABLE", "Camera hardware is not available on this device", null);
      return;
    }

    Intent intent = new Intent(MediaStore.ACTION_IMAGE_CAPTURE);
    if (intent.resolveActivity(pm) == null) {
      result.error("CAMERA_UNAVAILABLE", "No camera app available to capture receipt", null);
      return;
    }

    File ocrDir = new File(applicationContext.getCacheDir(), OCR_CACHE_SUBDIR);
    if (!ocrDir.exists() && !ocrDir.mkdirs()) {
      result.error("IMAGE_LOAD_FAILED", "Could not create temporary receipt cache directory", null);
      return;
    }

    File tempFile = new File(ocrDir, "receipt_" + UUID.randomUUID().toString() + ".jpg");
    Uri outputUri;
    try {
      String authority = applicationContext.getPackageName() + ".tally_llm.ocr.fileprovider";
      outputUri = TallyOcrFileProvider.getUriForFile(applicationContext, authority, tempFile);
    } catch (Exception e) {
      TallyFileCopyHelper.deleteQuietly(tempFile);
      result.error("LAUNCH_FAILED", "Failed to create receipt file URI: " + e.getMessage(), null);
      return;
    }

    intent.putExtra(MediaStore.EXTRA_OUTPUT, outputUri);
    intent.addFlags(
        Intent.FLAG_GRANT_WRITE_URI_PERMISSION | Intent.FLAG_GRANT_READ_URI_PERMISSION);

    int maxDim = parseMaxOcrDimension(call);
    PendingOcrPicker picker =
        new PendingOcrPicker(
            REQUEST_CODE_OCR_CAMERA, result, tempFile, maxDim, System.nanoTime());
    pendingOcrPicker = picker;

    try {
      activity.startActivityForResult(intent, REQUEST_CODE_OCR_CAMERA);
    } catch (SecurityException se) {
      pendingOcrPicker = null;
      TallyFileCopyHelper.deleteQuietly(tempFile);
      if (picker.settled.compareAndSet(false, true)) {
        result.error("PERMISSION_DENIED", "Camera permission denied: " + se.getMessage(), null);
      }
    } catch (ActivityNotFoundException anf) {
      pendingOcrPicker = null;
      TallyFileCopyHelper.deleteQuietly(tempFile);
      if (picker.settled.compareAndSet(false, true)) {
        result.error("CAMERA_UNAVAILABLE", "Camera app unavailable: " + anf.getMessage(), null);
      }
    } catch (Exception e) {
      pendingOcrPicker = null;
      TallyFileCopyHelper.deleteQuietly(tempFile);
      if (picker.settled.compareAndSet(false, true)) {
        result.error("LAUNCH_FAILED", e.getMessage(), null);
      }
    }
  }

  private void handleScanFromGallery(MethodCall call, MethodChannel.Result result) {
    if (activity == null || applicationContext == null) {
      result.error("NO_ACTIVITY", "No active Android activity for photo picker", null);
      return;
    }
    if (hasActiveOcrSession()) {
      result.error("SCAN_ALREADY_ACTIVE", "A receipt scan is already in progress", null);
      return;
    }

    Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
    intent.addCategory(Intent.CATEGORY_OPENABLE);
    intent.setType("image/*");

    int maxDim = parseMaxOcrDimension(call);
    PendingOcrPicker picker =
        new PendingOcrPicker(REQUEST_CODE_OCR_GALLERY, result, null, maxDim, System.nanoTime());
    pendingOcrPicker = picker;

    try {
      activity.startActivityForResult(intent, REQUEST_CODE_OCR_GALLERY);
    } catch (Exception e) {
      pendingOcrPicker = null;
      if (picker.settled.compareAndSet(false, true)) {
        result.error("LAUNCH_FAILED", e.getMessage(), null);
      }
    }
  }

  private void handleCancelActiveOcr(MethodChannel.Result result) {
    PendingOcrPicker picker = pendingOcrPicker;
    pendingOcrPicker = null;
    if (picker != null) {
      picker.cancel(true);
    }

    List<TallyOcrHelper.ActiveOcrJob> jobsToCancel;
    synchronized (jobsLock) {
      jobsToCancel = new ArrayList<>(activeOcrJobs);
      activeOcrJobs.clear();
    }
    long now = System.nanoTime();
    for (TallyOcrHelper.ActiveOcrJob job : jobsToCancel) {
      job.cancelAndCleanup(true, now);
    }
    result.success(null);
  }

  // MARK: - Activity Results

  @Override
  public boolean onActivityResult(int requestCode, int resultCode, Intent data) {
    if (requestCode == REQUEST_CODE_PICK_GGUF) {
      return handleGgufPickResult(resultCode, data);
    }
    if (requestCode == REQUEST_CODE_OCR_CAMERA || requestCode == REQUEST_CODE_OCR_GALLERY) {
      return handleOcrPickResult(requestCode, resultCode, data);
    }
    return false;
  }

  private boolean handleGgufPickResult(int resultCode, Intent data) {
    MethodChannel.Result callback = pendingPickResult;
    long maxBytes = pendingPickMaxBytes;
    pendingPickResult = null;
    pendingPickMaxBytes = -1L;

    if (callback == null) {
      return true;
    }
    if (resultCode != Activity.RESULT_OK || data == null || data.getData() == null) {
      callback.success(null);
      return true;
    }

    final Uri uri = data.getData();
    final Context ctx = applicationContext;
    final ExecutorService executor = ioExecutor;
    final long generation = engineGeneration.get();
    if (ctx == null || executor == null) {
      callback.error("DETACHED", "Plugin detached before selected file could be copied", null);
      return true;
    }

    final File tempFile =
        new File(ctx.getCacheDir(), "tally_import_" + UUID.randomUUID().toString() + ".gguf");
    final ContentResolver resolver = ctx.getContentResolver();
    final AtomicReference<String> displayNameRef = new AtomicReference<>("model.gguf");

    final TallyFileCopyHelper.ActiveCopyJob job =
        new TallyFileCopyHelper.ActiveCopyJob(
            tempFile,
            generation,
            new TallyFileCopyHelper.CopyCallback() {
              @Override
              public void onSuccess(File file) {
                Map<String, Object> response = new HashMap<>();
                response.put("path", file.getAbsolutePath());
                response.put("displayName", displayNameRef.get());
                response.put("isTemporaryCopy", Boolean.TRUE);
                callback.success(response);
              }

              @Override
              public void onError(String code, String message) {
                callback.error(code, message, null);
              }
            });

    synchronized (jobsLock) {
      activeCopyJobs.add(job);
    }

    try {
      executor.execute(() -> runTrackedCopyJob(resolver, uri, maxBytes, displayNameRef, job));
    } catch (Exception e) {
      synchronized (jobsLock) {
        activeCopyJobs.remove(job);
      }
      job.cancelAndCleanup("DETACHED", e.getMessage(), true);
    }
    return true;
  }

  private boolean handleOcrPickResult(int requestCode, int resultCode, Intent data) {
    PendingOcrPicker picker = pendingOcrPicker;
    if (picker == null || picker.requestCode != requestCode) {
      return true;
    }
    pendingOcrPicker = null;

    if (!picker.settled.compareAndSet(false, true)) {
      TallyFileCopyHelper.deleteQuietly(picker.cameraTempFile);
      return true;
    }

    final MethodChannel.Result callback = picker.result;
    final File cameraFile = picker.cameraTempFile;
    final int maxDimension = picker.maxDimension;

    if (resultCode != Activity.RESULT_OK) {
      TallyFileCopyHelper.deleteQuietly(cameraFile);
      long elapsedMs = Math.max(0L, (System.nanoTime() - picker.startedAtNanos) / 1_000_000L);
      callback.success(ocrPayload("cancelled", "", 0, elapsedMs));
      return true;
    }

    final Uri galleryUri =
        requestCode == REQUEST_CODE_OCR_GALLERY && data != null ? data.getData() : null;
    if (requestCode == REQUEST_CODE_OCR_GALLERY && galleryUri == null) {
      long elapsedMs = Math.max(0L, (System.nanoTime() - picker.startedAtNanos) / 1_000_000L);
      callback.success(ocrPayload("cancelled", "", 0, elapsedMs));
      return true;
    }

    if (requestCode == REQUEST_CODE_OCR_CAMERA
        && (cameraFile == null || !cameraFile.exists() || cameraFile.length() == 0L)) {
      TallyFileCopyHelper.deleteQuietly(cameraFile);
      callback.error("IMAGE_LOAD_FAILED", "Captured receipt image was empty or missing", null);
      return true;
    }

    final Context ctx = applicationContext;
    final ExecutorService executor = ocrExecutor;
    final long generation = engineGeneration.get();
    if (ctx == null || executor == null) {
      TallyFileCopyHelper.deleteQuietly(cameraFile);
      callback.error("DETACHED", "Plugin detached before receipt OCR could start", null);
      return true;
    }

    final long ocrStartedAt = System.nanoTime();
    final TallyOcrHelper.ActiveOcrJob job =
        new TallyOcrHelper.ActiveOcrJob(
            cameraFile,
            generation,
            ocrStartedAt,
            new TallyOcrHelper.OcrCallback() {
              @Override
              public void onSuccess(String text, int lineCount, long elapsedMs) {
                callback.success(ocrPayload("ok", text, lineCount, elapsedMs));
              }

              @Override
              public void onNoText(long elapsedMs) {
                callback.success(ocrPayload("no_text", "", 0, elapsedMs));
              }

              @Override
              public void onCancelled(long elapsedMs) {
                callback.success(ocrPayload("cancelled", "", 0, elapsedMs));
              }

              @Override
              public void onError(String code, String message) {
                callback.error(code, message, null);
              }
            });

    synchronized (jobsLock) {
      activeOcrJobs.add(job);
    }

    final ContentResolver resolver = ctx.getContentResolver();
    try {
      executor.execute(
          () -> runTrackedOcrJob(resolver, cameraFile, galleryUri, maxDimension, job));
    } catch (Exception e) {
      synchronized (jobsLock) {
        activeOcrJobs.remove(job);
      }
      TallyFileCopyHelper.deleteQuietly(cameraFile);
      job.deliverOnceOnMain(TallyOcrHelper.OcrOutcome.error("OCR_FAILED", e.getMessage()));
    }
    return true;
  }

  private void runTrackedOcrJob(
      ContentResolver resolver,
      File cameraFile,
      Uri galleryUri,
      int maxDimension,
      TallyOcrHelper.ActiveOcrJob job) {
    final Thread workerThread = Thread.currentThread();
    job.setCancelHook(workerThread::interrupt);

    Bitmap bitmap = null;
    try {
      if (job.isCancelled()) {
        dispatchOcrOutcome(
            job, TallyOcrHelper.OcrOutcome.cancelled(job.elapsedMs(System.nanoTime())));
        return;
      }

      int rotationDegrees = readExifRotationDegrees(resolver, cameraFile, galleryUri, job);
      if (job.isCancelled()) {
        dispatchOcrOutcome(
            job, TallyOcrHelper.OcrOutcome.cancelled(job.elapsedMs(System.nanoTime())));
        return;
      }

      bitmap = decodeDownsampledBitmap(resolver, cameraFile, galleryUri, maxDimension, job);
      if (job.isCancelled()) {
        dispatchOcrOutcome(
            job, TallyOcrHelper.OcrOutcome.cancelled(job.elapsedMs(System.nanoTime())));
        return;
      }
      if (bitmap == null) {
        dispatchOcrOutcome(
            job,
            TallyOcrHelper.OcrOutcome.error(
                "IMAGE_LOAD_FAILED", "Could not decode receipt image"));
        return;
      }

      InputImage inputImage = InputImage.fromBitmap(bitmap, rotationDegrees);
      TallyOcrHelper.ReconstructedText chineseResult =
          recognizeWithClient(
              TextRecognition.getClient(new ChineseTextRecognizerOptions.Builder().build()),
              inputImage,
              job);
      if (job.isCancelled()) {
        dispatchOcrOutcome(
            job, TallyOcrHelper.OcrOutcome.cancelled(job.elapsedMs(System.nanoTime())));
        return;
      }

      TallyOcrHelper.ReconstructedText japaneseResult =
          recognizeWithClient(
              TextRecognition.getClient(new JapaneseTextRecognizerOptions.Builder().build()),
              inputImage,
              job);
      if (job.isCancelled()) {
        dispatchOcrOutcome(
            job, TallyOcrHelper.OcrOutcome.cancelled(job.elapsedMs(System.nanoTime())));
        return;
      }

      TallyOcrHelper.ReconstructedText best =
          TallyOcrHelper.selectBestScriptResult(chineseResult, japaneseResult);
      long elapsedMs = job.elapsedMs(System.nanoTime());
      if (best.isEmpty()) {
        dispatchOcrOutcome(job, TallyOcrHelper.OcrOutcome.noText(elapsedMs));
      } else {
        dispatchOcrOutcome(job, TallyOcrHelper.OcrOutcome.ok(best.text, best.lineCount, elapsedMs));
      }
    } catch (InterruptedException ie) {
      Thread.currentThread().interrupt();
      dispatchOcrOutcome(
          job, TallyOcrHelper.OcrOutcome.cancelled(job.elapsedMs(System.nanoTime())));
    } catch (Exception e) {
      if (job.isCancelled()) {
        dispatchOcrOutcome(
            job, TallyOcrHelper.OcrOutcome.cancelled(job.elapsedMs(System.nanoTime())));
      } else {
        String msg = e.getMessage() != null ? e.getMessage() : e.getClass().getSimpleName();
        dispatchOcrOutcome(job, TallyOcrHelper.OcrOutcome.error("OCR_FAILED", msg));
      }
    } finally {
      job.clearCancelHook();
      job.clearStream();
      if (bitmap != null && !bitmap.isRecycled()) {
        bitmap.recycle();
      }
      TallyFileCopyHelper.deleteQuietly(cameraFile);
      // Clear interrupt flag on pooled executor thread so future tasks stay healthy.
      Thread.interrupted();
    }
  }

  private void dispatchOcrOutcome(
      TallyOcrHelper.ActiveOcrJob job, TallyOcrHelper.OcrOutcome outcome) {
    job.dispatchToMain(
        outcome,
        mainHandler::post,
        engineGeneration::get,
        () -> {
          synchronized (jobsLock) {
            activeOcrJobs.remove(job);
          }
        });
  }

  private TallyOcrHelper.ReconstructedText recognizeWithClient(
      TextRecognizer recognizer, InputImage image, TallyOcrHelper.ActiveOcrJob job)
      throws Exception {
    try {
      if (job.isCancelled()) {
        return TallyOcrHelper.ReconstructedText.EMPTY;
      }
      Text result = Tasks.await(recognizer.process(image));
      if (job.isCancelled() || result == null) {
        return TallyOcrHelper.ReconstructedText.EMPTY;
      }
      List<TallyOcrHelper.TextBox> boxes = new ArrayList<>();
      for (Text.TextBlock block : result.getTextBlocks()) {
        for (Text.Line line : block.getLines()) {
          String lineText = line.getText();
          if (lineText == null || lineText.trim().isEmpty()) continue;
          Rect box = line.getBoundingBox();
          if (box != null) {
            boxes.add(new TallyOcrHelper.TextBox(lineText, box.left, box.top, box.right, box.bottom));
          } else {
            boxes.add(new TallyOcrHelper.TextBox(lineText, 0, boxes.size() * 20, 100, boxes.size() * 20 + 18));
          }
        }
      }
      return TallyOcrHelper.reconstructReadingOrder(boxes);
    } finally {
      try {
        recognizer.close();
      } catch (Exception ignored) {
        // Best-effort native recognizer release.
      }
    }
  }

  private int readExifRotationDegrees(
      ContentResolver resolver,
      File cameraFile,
      Uri galleryUri,
      TallyOcrHelper.ActiveOcrJob job) {
    try (InputStream input = openImageStream(resolver, cameraFile, galleryUri)) {
      if (input == null) return 0;
      job.attachStream(input);
      ExifInterface exif = new ExifInterface(input);
      int orientation =
          exif.getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL);
      return TallyOcrHelper.exifOrientationToDegrees(orientation);
    } catch (Exception ignored) {
      return 0;
    } finally {
      job.clearStream();
    }
  }

  private Bitmap decodeDownsampledBitmap(
      ContentResolver resolver,
      File cameraFile,
      Uri galleryUri,
      int maxDimension,
      TallyOcrHelper.ActiveOcrJob job)
      throws Exception {
    BitmapFactory.Options bounds = new BitmapFactory.Options();
    bounds.inJustDecodeBounds = true;
    try (InputStream boundsStream = openImageStream(resolver, cameraFile, galleryUri)) {
      if (boundsStream == null) return null;
      job.attachStream(boundsStream);
      BitmapFactory.decodeStream(boundsStream, null, bounds);
    } finally {
      job.clearStream();
    }

    if (job.isCancelled() || bounds.outWidth <= 0 || bounds.outHeight <= 0) {
      return null;
    }

    BitmapFactory.Options decodeOpts = new BitmapFactory.Options();
    decodeOpts.inSampleSize =
        TallyOcrHelper.computeInSampleSize(bounds.outWidth, bounds.outHeight, maxDimension);
    decodeOpts.inPreferredConfig = Bitmap.Config.ARGB_8888;

    Bitmap decoded;
    try (InputStream decodeStream = openImageStream(resolver, cameraFile, galleryUri)) {
      if (decodeStream == null) return null;
      job.attachStream(decodeStream);
      decoded = BitmapFactory.decodeStream(decodeStream, null, decodeOpts);
    } finally {
      job.clearStream();
    }

    if (decoded == null) return null;

    int width = decoded.getWidth();
    int height = decoded.getHeight();
    int longest = Math.max(width, height);
    if (longest > maxDimension && maxDimension > 0) {
      float ratio = (float) maxDimension / (float) longest;
      int targetW = Math.max(1, Math.round(width * ratio));
      int targetH = Math.max(1, Math.round(height * ratio));
      Bitmap scaled = Bitmap.createScaledBitmap(decoded, targetW, targetH, true);
      if (scaled != decoded) {
        decoded.recycle();
        decoded = scaled;
      }
    }
    return decoded;
  }

  private InputStream openImageStream(ContentResolver resolver, File cameraFile, Uri galleryUri)
      throws Exception {
    if (cameraFile != null) {
      return new FileInputStream(cameraFile);
    }
    if (galleryUri != null) {
      return resolver.openInputStream(galleryUri);
    }
    return null;
  }

  private static Map<String, Object> ocrPayload(
      String status, String text, int lineCount, long elapsedMs) {
    Map<String, Object> map = new HashMap<>();
    map.put("status", status);
    map.put("text", text != null ? text : "");
    map.put("lineCount", Math.max(0, lineCount));
    map.put("elapsedMs", Math.max(0L, elapsedMs));
    map.put("engine", OCR_ENGINE_NAME);
    return map;
  }

  private static void cleanupOcrCacheDir(Context ctx) {
    if (ctx == null) return;
    try {
      File dir = new File(ctx.getCacheDir(), OCR_CACHE_SUBDIR);
      File[] files = dir.listFiles();
      if (files != null) {
        for (File f : files) {
          TallyFileCopyHelper.deleteQuietly(f);
        }
      }
    } catch (Exception ignored) {
      // Best-effort temp cleanup.
    }
  }

  // MARK: - Storage Copy Job

  private void runTrackedCopyJob(
      ContentResolver resolver,
      Uri uri,
      long maxBytes,
      AtomicReference<String> displayNameRef,
      TallyFileCopyHelper.ActiveCopyJob job) {
    // Query provider display name off the main thread.
    if (!job.isCancelled()) {
      displayNameRef.set(queryDisplayName(resolver, uri));
    }

    TallyFileCopyHelper.CopyOutcome outcome =
        TallyFileCopyHelper.copyStreamToTempFile(
            () -> resolver.openInputStream(uri),
            job.tempFile,
            maxBytes,
            job);

    // Keep job in activeCopyJobs until main-thread delivery executes (or
    // detach drains it) so an engine detach between copy completion and
    // mainHandler execution still cleans up tempFile and suppresses callback.
    job.dispatchToMain(
        outcome,
        mainHandler::post,
        engineGeneration::get,
        () -> {
          synchronized (jobsLock) {
            activeCopyJobs.remove(job);
          }
        });
  }

  private String queryDisplayName(ContentResolver resolver, Uri uri) {
    try (Cursor cursor =
        resolver.query(uri, new String[] {OpenableColumns.DISPLAY_NAME}, null, null, null)) {
      if (cursor != null && cursor.moveToFirst()) {
        int index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME);
        if (index >= 0) {
          String name = cursor.getString(index);
          if (name != null && !name.isEmpty()) {
            return name;
          }
        }
      }
    } catch (Exception ignored) {
      // Fall back to URI segment.
    }
    String segment = uri.getLastPathSegment();
    return segment != null ? segment : "model.gguf";
  }
}
