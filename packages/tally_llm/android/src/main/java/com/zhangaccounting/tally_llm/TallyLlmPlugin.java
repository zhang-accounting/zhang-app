package com.zhangaccounting.tally_llm;

import android.app.Activity;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.provider.OpenableColumns;

import java.io.File;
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
 * <p>Provides zero-third-party-dependency document picking via
 * {@link Intent#ACTION_OPEN_DOCUMENT} and a no-op {@code excludeFromBackup}
 * matching the iOS storage bridge. All background copy jobs are tracked
 * through main-thread delivery against a monotonic {@code engineGeneration}
 * so detaching mid-copy or mid-post interrupts blocked streams, deletes
 * undelivered temporary copies, and never invokes a detached {@code Result}.
 */
public final class TallyLlmPlugin
    implements FlutterPlugin,
        MethodChannel.MethodCallHandler,
        ActivityAware,
        PluginRegistry.ActivityResultListener {

  private static final String STORAGE_CHANNEL = "com.zhangaccounting.tally_llm/storage";
  private static final int REQUEST_CODE_PICK_GGUF = 0x5441;

  private final Handler mainHandler = new Handler(Looper.getMainLooper());
  private final Object jobsLock = new Object();
  private final Set<TallyFileCopyHelper.ActiveCopyJob> activeCopyJobs = new HashSet<>();
  private final AtomicLong engineGeneration = new AtomicLong(0L);

  private ExecutorService ioExecutor;
  private Context applicationContext;
  private MethodChannel storageChannel;
  private Activity activity;
  private ActivityPluginBinding activityBinding;
  private MethodChannel.Result pendingPickResult;
  private long pendingPickMaxBytes = -1L;

  @Override
  public void onAttachedToEngine(FlutterPluginBinding binding) {
    engineGeneration.incrementAndGet();
    applicationContext = binding.getApplicationContext();
    ioExecutor = Executors.newSingleThreadExecutor();
    storageChannel = new MethodChannel(binding.getBinaryMessenger(), STORAGE_CHANNEL);
    storageChannel.setMethodCallHandler(this);
  }

  @Override
  public void onDetachedFromEngine(FlutterPluginBinding binding) {
    // M8: Advance engine generation first so any queued main-thread runnable
    // immediately discards its result and deletes its temp file.
    engineGeneration.incrementAndGet();

    if (storageChannel != null) {
      storageChannel.setMethodCallHandler(null);
      storageChannel = null;
    }

    pendingPickResult = null;
    pendingPickMaxBytes = -1L;

    List<TallyFileCopyHelper.ActiveCopyJob> jobsToCancel;
    synchronized (jobsLock) {
      jobsToCancel = new ArrayList<>(activeCopyJobs);
      activeCopyJobs.clear();
    }
    for (TallyFileCopyHelper.ActiveCopyJob job : jobsToCancel) {
      // Interrupt blocked streams and delete undelivered temp files without
      // invoking a detached FlutterJNI Result.
      job.cancelAndCleanup(
          "DETACHED", "Plugin detached before selected file could be copied", false);
    }

    ExecutorService executor = ioExecutor;
    ioExecutor = null;
    if (executor != null) {
      executor.shutdownNow();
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

  private void detachActivity(boolean cancelPending) {
    if (activityBinding != null) {
      activityBinding.removeActivityResultListener(this);
      activityBinding = null;
    }
    activity = null;
    if (cancelPending && pendingPickResult != null) {
      MethodChannel.Result callback = pendingPickResult;
      pendingPickResult = null;
      pendingPickMaxBytes = -1L;
      callback.success(null);
    }
  }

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

  @Override
  public boolean onActivityResult(int requestCode, int resultCode, Intent data) {
    if (requestCode != REQUEST_CODE_PICK_GGUF) {
      return false;
    }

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

  private void runTrackedCopyJob(
      ContentResolver resolver,
      Uri uri,
      long maxBytes,
      AtomicReference<String> displayNameRef,
      TallyFileCopyHelper.ActiveCopyJob job) {
    // M9: Query provider display name off the main thread.
    if (!job.isCancelled()) {
      displayNameRef.set(queryDisplayName(resolver, uri));
    }

    TallyFileCopyHelper.CopyOutcome outcome =
        TallyFileCopyHelper.copyStreamToTempFile(
            () -> resolver.openInputStream(uri),
            job.tempFile,
            maxBytes,
            job);

    // M8: Keep job in activeCopyJobs until main-thread delivery executes (or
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
