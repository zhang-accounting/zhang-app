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

import com.google.android.gms.tasks.Task;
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
 *       {@link Intent#ACTION_OPEN_DOCUMENT} ({@code image/*}), bounded
 *       bitmap downsampling, and bundled ML Kit Chinese/Japanese recognizers on
 *       {@code com.zhangaccounting.tally_llm/ocr}.</li>
 * </ul>
 *
 * <p>All background jobs are tracked through main-thread delivery against a
 * monotonic {@code engineGeneration} with atomic single-reply guards, unique
 * per-scan request codes, FileProvider URI revocation, ref-counted async ML Kit
 * bitmap leases, and engine-scoped temporary file cleanup.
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

  private static final int REQUEST_CODE_PICK_GGUF = 0x5441;

  private final Handler mainHandler = new Handler(Looper.getMainLooper());
  private final Object jobsLock = new Object();
  private final Set<TallyFileCopyHelper.ActiveCopyJob> activeCopyJobs = new HashSet<>();
  private final Set<TallyOcrHelper.ActiveOcrJob> activeOcrJobs = new HashSet<>();
  private final TallyOcrHelper.OcrRequestTracker ocrRequestTracker =
      new TallyOcrHelper.OcrRequestTracker();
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

  @Override
  public void onAttachedToEngine(FlutterPluginBinding binding) {
    engineGeneration.incrementAndGet();
    applicationContext = binding.getApplicationContext();
    ioExecutor = Executors.newSingleThreadExecutor();
    ocrExecutor = Executors.newSingleThreadExecutor();

    // Sweep stale orphaned receipt photos left by previously killed processes
    // while strictly excluding files registered by any other live engine.
    final Context ctx = applicationContext;
    ocrExecutor.execute(
        () ->
            TallyOcrHelper.sweepOrphanFiles(
                new File(ctx.getCacheDir(), OCR_CACHE_SUBDIR), TallyOcrHelper.ACTIVE_OCR_FILES));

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

    // Tear down ONLY requests & files owned by this engine (never wipe the
    // shared cache/tally_ocr directory where another live engine may be active).
    ocrRequestTracker.detachAllOwned();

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

  private void detachActivity(boolean cancelActive) {
    if (activityBinding != null) {
      activityBinding.removeActivityResultListener(this);
      activityBinding = null;
    }
    activity = null;
    if (cancelActive) {
      if (pendingPickResult != null) {
        MethodChannel.Result callback = pendingPickResult;
        pendingPickResult = null;
        pendingPickMaxBytes = -1L;
        callback.success(null);
      }
      cancelAllOcrWork(true);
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
        cancelAllOcrWork(true);
        result.success(null);
        break;
      default:
        result.notImplemented();
        break;
    }
  }

  private int parseMaxOcrDimension(MethodCall call) {
    Object raw = call.argument("maxImageDimension");
    if (raw instanceof Number) {
      return TallyOcrHelper.clampMaxDimension(((Number) raw).intValue());
    }
    return TallyOcrHelper.DEFAULT_OCR_MAX_DIMENSION;
  }

  private boolean hasActiveOcrSession() {
    if (ocrRequestTracker.hasActivePending()) return true;
    synchronized (jobsLock) {
      return !activeOcrJobs.isEmpty();
    }
  }

  private TallyOcrHelper.OcrCallback wrapResultCallback(MethodChannel.Result result) {
    return new TallyOcrHelper.OcrCallback() {
      @Override
      public void onSuccess(String text, int lineCount, long elapsedMs) {
        result.success(ocrPayload("ok", text, lineCount, elapsedMs));
      }

      @Override
      public void onNoText(long elapsedMs) {
        result.success(ocrPayload("no_text", "", 0, elapsedMs));
      }

      @Override
      public void onCancelled(long elapsedMs) {
        result.success(ocrPayload("cancelled", "", 0, elapsedMs));
      }

      @Override
      public void onError(String code, String message) {
        result.error(code, message, null);
      }
    };
  }

  private void handleScanFromCamera(MethodCall call, MethodChannel.Result result) {
    final Activity hostActivity = activity;
    final Context ctx = applicationContext;
    if (hostActivity == null || ctx == null) {
      result.error("NO_ACTIVITY", "No active Android activity for camera capture", null);
      return;
    }
    if (hasActiveOcrSession()) {
      result.error("SCAN_ALREADY_ACTIVE", "A receipt scan is already in progress", null);
      return;
    }

    PackageManager pm = hostActivity.getPackageManager();
    if (pm == null || !pm.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)) {
      result.error("CAMERA_UNAVAILABLE", "Camera hardware is not available on this device", null);
      return;
    }

    Intent intent = new Intent(MediaStore.ACTION_IMAGE_CAPTURE);
    if (intent.resolveActivity(pm) == null) {
      result.error("CAMERA_UNAVAILABLE", "No camera app available to capture receipt", null);
      return;
    }

    File ocrDir = new File(ctx.getCacheDir(), OCR_CACHE_SUBDIR);
    if (!ocrDir.exists() && !ocrDir.mkdirs()) {
      result.error("IMAGE_LOAD_FAILED", "Could not create temporary receipt cache directory", null);
      return;
    }
    TallyOcrHelper.sweepOrphanFiles(ocrDir, TallyOcrHelper.ACTIVE_OCR_FILES);

    File tempFile = new File(ocrDir, "receipt_" + UUID.randomUUID().toString() + ".jpg");
    final Uri outputUri;
    try {
      String authority = ctx.getPackageName() + ".tally_llm.ocr.fileprovider";
      outputUri = TallyOcrFileProvider.getUriForFile(ctx, authority, tempFile);
    } catch (Exception e) {
      TallyFileCopyHelper.deleteQuietly(tempFile);
      result.error("LAUNCH_FAILED", "Failed to create receipt file URI: " + e.getMessage(), null);
      return;
    }

    final Runnable revokeUri =
        () ->
            ctx.revokeUriPermission(
                outputUri,
                Intent.FLAG_GRANT_WRITE_URI_PERMISSION | Intent.FLAG_GRANT_READ_URI_PERMISSION);

    intent.putExtra(MediaStore.EXTRA_OUTPUT, outputUri);
    intent.addFlags(
        Intent.FLAG_GRANT_WRITE_URI_PERMISSION | Intent.FLAG_GRANT_READ_URI_PERMISSION);

    int maxDim = parseMaxOcrDimension(call);
    long generation = engineGeneration.get();
    TallyOcrHelper.PendingPickerRequest pending =
        ocrRequestTracker.registerPending(
            true,
            tempFile,
            maxDim,
            generation,
            System.nanoTime(),
            revokeUri,
            wrapResultCallback(result));
    if (pending == null) {
      revokeUri.run();
      TallyFileCopyHelper.deleteQuietly(tempFile);
      result.error(
          "OCR_FAILED",
          "Too many undrained receipt picker requests; try again once previous pickers close",
          null);
      return;
    }

    try {
      hostActivity.startActivityForResult(intent, pending.requestCode);
    } catch (SecurityException se) {
      if (ocrRequestTracker.abortLaunch(pending.requestCode)) {
        result.error("PERMISSION_DENIED", "Camera permission denied: " + se.getMessage(), null);
      }
    } catch (ActivityNotFoundException anf) {
      if (ocrRequestTracker.abortLaunch(pending.requestCode)) {
        result.error("CAMERA_UNAVAILABLE", "Camera app unavailable: " + anf.getMessage(), null);
      }
    } catch (Exception e) {
      if (ocrRequestTracker.abortLaunch(pending.requestCode)) {
        result.error("LAUNCH_FAILED", e.getMessage(), null);
      }
    }
  }

  private void handleScanFromGallery(MethodCall call, MethodChannel.Result result) {
    final Activity hostActivity = activity;
    final Context ctx = applicationContext;
    if (hostActivity == null || ctx == null) {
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
    long generation = engineGeneration.get();
    TallyOcrHelper.PendingPickerRequest pending =
        ocrRequestTracker.registerPending(
            false,
            null,
            maxDim,
            generation,
            System.nanoTime(),
            null,
            wrapResultCallback(result));
    if (pending == null) {
      result.error(
          "OCR_FAILED",
          "Too many undrained receipt picker requests; try again once previous pickers close",
          null);
      return;
    }

    try {
      hostActivity.startActivityForResult(intent, pending.requestCode);
    } catch (Exception e) {
      if (ocrRequestTracker.abortLaunch(pending.requestCode)) {
        result.error("LAUNCH_FAILED", e.getMessage(), null);
      }
    }
  }

  private void cancelAllOcrWork(boolean notifyCancelled) {
    long now = System.nanoTime();
    ocrRequestTracker.cancelAllPending(notifyCancelled, now);

    List<TallyOcrHelper.ActiveOcrJob> jobsToCancel;
    synchronized (jobsLock) {
      jobsToCancel = new ArrayList<>(activeOcrJobs);
      activeOcrJobs.clear();
    }
    for (TallyOcrHelper.ActiveOcrJob job : jobsToCancel) {
      job.cancelAndCleanup(notifyCancelled, now);
    }
  }

  // MARK: - Activity Results

  @Override
  public boolean onActivityResult(int requestCode, int resultCode, Intent data) {
    if (requestCode == REQUEST_CODE_PICK_GGUF) {
      return handleGgufPickResult(resultCode, data);
    }
    TallyOcrHelper.PickerResultMatch match = ocrRequestTracker.onActivityResult(requestCode);
    if (match.kind == TallyOcrHelper.PickerResultMatch.Kind.NOT_OWNED) {
      return false;
    }
    if (match.kind == TallyOcrHelper.PickerResultMatch.Kind.LATE_CANCELLED_CLEANED) {
      return true;
    }
    return handleOcrPickResult(match.request, resultCode, data);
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

  private boolean handleOcrPickResult(
      TallyOcrHelper.PendingPickerRequest pending, int resultCode, Intent data) {
    final TallyOcrHelper.OcrCallback callback = pending.callback;
    final File cameraFile = pending.cameraTempFile;
    final int maxDimension = pending.maxDimension;
    final long boundGeneration = pending.engineGeneration;

    // Verify engine generation bound at launch time is still live.
    if (engineGeneration.get() != boundGeneration) {
      TallyOcrHelper.unregisterAndDeleteFile(cameraFile, TallyOcrHelper.ACTIVE_OCR_FILES);
      return true;
    }

    if (resultCode != Activity.RESULT_OK) {
      TallyOcrHelper.unregisterAndDeleteFile(cameraFile, TallyOcrHelper.ACTIVE_OCR_FILES);
      long elapsedMs = Math.max(0L, (System.nanoTime() - pending.startedAtNanos) / 1_000_000L);
      callback.onCancelled(elapsedMs);
      return true;
    }

    final Uri galleryUri = !pending.isCamera && data != null ? data.getData() : null;
    if (!pending.isCamera && galleryUri == null) {
      long elapsedMs = Math.max(0L, (System.nanoTime() - pending.startedAtNanos) / 1_000_000L);
      callback.onCancelled(elapsedMs);
      return true;
    }

    if (pending.isCamera
        && (cameraFile == null || !cameraFile.exists() || cameraFile.length() == 0L)) {
      TallyOcrHelper.unregisterAndDeleteFile(cameraFile, TallyOcrHelper.ACTIVE_OCR_FILES);
      callback.onError("IMAGE_LOAD_FAILED", "Captured receipt image was empty or missing");
      return true;
    }

    final Context ctx = applicationContext;
    final ExecutorService executor = ocrExecutor;
    if (ctx == null || executor == null) {
      TallyOcrHelper.unregisterAndDeleteFile(cameraFile, TallyOcrHelper.ACTIVE_OCR_FILES);
      callback.onError("DETACHED", "Plugin detached before receipt OCR could start");
      return true;
    }

    final long ocrStartedAt = System.nanoTime();
    final TallyOcrHelper.ActiveOcrJob job =
        new TallyOcrHelper.ActiveOcrJob(cameraFile, boundGeneration, ocrStartedAt, callback);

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
      job.cleanupTempFile();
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

    final AtomicReference<TallyOcrHelper.DeferredResourceLease> bitmapLeaseRef =
        new AtomicReference<>();
    try {
      TallyOcrHelper.OcrOutcome guardedFailure =
          TallyOcrHelper.runWithOomGuard(
              job,
              () -> {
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

                Bitmap bitmap =
                    decodeDownsampledBitmap(resolver, cameraFile, galleryUri, maxDimension, job);
                // Camera file is no longer needed once decoded into RAM.
                job.cleanupTempFile();

                if (bitmap == null) {
                  if (job.isCancelled()) {
                    dispatchOcrOutcome(
                        job,
                        TallyOcrHelper.OcrOutcome.cancelled(job.elapsedMs(System.nanoTime())));
                  } else {
                    dispatchOcrOutcome(
                        job,
                        TallyOcrHelper.OcrOutcome.error(
                            "IMAGE_LOAD_FAILED", "Could not decode receipt image"));
                  }
                  return;
                }

                final Bitmap decodedBitmap = bitmap;
                final TallyOcrHelper.DeferredResourceLease bitmapLease =
                    new TallyOcrHelper.DeferredResourceLease(
                        () -> {
                          if (!decodedBitmap.isRecycled()) {
                            decodedBitmap.recycle();
                          }
                        });
                bitmapLeaseRef.set(bitmapLease);

                if (job.isCancelled()) {
                  dispatchOcrOutcome(
                      job, TallyOcrHelper.OcrOutcome.cancelled(job.elapsedMs(System.nanoTime())));
                  return;
                }

                InputImage inputImage = InputImage.fromBitmap(decodedBitmap, rotationDegrees);
                TallyOcrHelper.ReconstructedText chineseResult =
                    recognizeWithClient(
                        TextRecognition.getClient(
                            new ChineseTextRecognizerOptions.Builder().build()),
                        inputImage,
                        bitmapLease,
                        job);
                if (job.isCancelled()) {
                  dispatchOcrOutcome(
                      job, TallyOcrHelper.OcrOutcome.cancelled(job.elapsedMs(System.nanoTime())));
                  return;
                }

                TallyOcrHelper.ReconstructedText japaneseResult =
                    recognizeWithClient(
                        TextRecognition.getClient(
                            new JapaneseTextRecognizerOptions.Builder().build()),
                        inputImage,
                        bitmapLease,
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
                  dispatchOcrOutcome(
                      job, TallyOcrHelper.OcrOutcome.ok(best.text, best.lineCount, elapsedMs));
                }
              });

      if (guardedFailure != null) {
        dispatchOcrOutcome(job, guardedFailure);
      }
    } finally {
      job.clearCancelHook();
      job.clearStream();
      TallyOcrHelper.DeferredResourceLease lease = bitmapLeaseRef.getAndSet(null);
      if (lease != null) {
        // Release owner's ref; if an interrupted ML Kit Task is still reading
        // the Bitmap, its completion listener releases the final ref safely.
        lease.release();
      }
      job.cleanupTempFile();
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
      final TextRecognizer recognizer,
      InputImage image,
      final TallyOcrHelper.DeferredResourceLease bitmapLease,
      TallyOcrHelper.ActiveOcrJob job)
      throws Exception {
    if (job.isCancelled() || !bitmapLease.acquire()) {
      try {
        recognizer.close();
      } catch (Exception ignored) {
      }
      return TallyOcrHelper.ReconstructedText.EMPTY;
    }

    Task<Text> task;
    try {
      task = recognizer.process(image);
    } catch (Throwable t) {
      try {
        recognizer.close();
      } catch (Exception ignored) {
      } finally {
        bitmapLease.release();
      }
      if (t instanceof Exception) {
        throw (Exception) t;
      }
      if (t instanceof Error) {
        throw (Error) t;
      }
      throw new RuntimeException(t);
    }

    // Always close the recognizer and release the shared bitmap lease ONLY when
    // the asynchronous ML Kit Task actually completes, even if Tasks.await is
    // interrupted early by cancelActiveScan.
    task.addOnCompleteListener(
        Runnable::run,
        completed -> {
          try {
            recognizer.close();
          } catch (Exception ignored) {
            // Best-effort native recognizer release.
          } finally {
            bitmapLease.release();
          }
        });

    Text result = Tasks.await(task);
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
          boxes.add(
              new TallyOcrHelper.TextBox(
                  lineText, 0, boxes.size() * 20, 100, boxes.size() * 20 + 18));
        }
      }
    }
    return TallyOcrHelper.reconstructReadingOrder(boxes);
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
    int limit = TallyOcrHelper.clampMaxDimension(maxDimension);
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
        TallyOcrHelper.computeInSampleSize(bounds.outWidth, bounds.outHeight, limit);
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
    if (longest > limit) {
      float ratio = (float) limit / (float) longest;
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
