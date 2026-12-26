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
import java.io.FileOutputStream;
import java.io.InputStream;
import java.util.HashMap;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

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
 * matching the iOS storage bridge.
 */
public final class TallyLlmPlugin
    implements FlutterPlugin,
        MethodChannel.MethodCallHandler,
        ActivityAware,
        PluginRegistry.ActivityResultListener {

  private static final String STORAGE_CHANNEL = "com.zhangaccounting.tally_llm/storage";
  private static final int REQUEST_CODE_PICK_GGUF = 0x5441;

  private final Handler mainHandler = new Handler(Looper.getMainLooper());
  private ExecutorService ioExecutor;
  private Context applicationContext;
  private MethodChannel storageChannel;
  private Activity activity;
  private ActivityPluginBinding activityBinding;
  private MethodChannel.Result pendingPickResult;
  private long pendingPickMaxBytes = -1L;

  @Override
  public void onAttachedToEngine(FlutterPluginBinding binding) {
    applicationContext = binding.getApplicationContext();
    ioExecutor = Executors.newSingleThreadExecutor();
    storageChannel = new MethodChannel(binding.getBinaryMessenger(), STORAGE_CHANNEL);
    storageChannel.setMethodCallHandler(this);
  }

  @Override
  public void onDetachedFromEngine(FlutterPluginBinding binding) {
    if (storageChannel != null) {
      storageChannel.setMethodCallHandler(null);
      storageChannel = null;
    }
    if (ioExecutor != null) {
      ioExecutor.shutdownNow();
      ioExecutor = null;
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
    if (ctx == null || executor == null) {
      callback.error("DETACHED", "Plugin detached before selected file could be copied", null);
      return true;
    }

    executor.execute(() -> copyUriToTempFile(ctx, uri, maxBytes, callback));
    return true;
  }

  private void copyUriToTempFile(
      Context ctx, Uri uri, long maxBytes, MethodChannel.Result callback) {
    File tempFile =
        new File(ctx.getCacheDir(), "tally_import_" + UUID.randomUUID().toString() + ".gguf");
    ContentResolver resolver = ctx.getContentResolver();
    String displayName = queryDisplayName(resolver, uri);

    try (InputStream input = resolver.openInputStream(uri)) {
      if (input == null) {
        postError(callback, "IMPORT_OPEN_FAILED", "Unable to open selected document stream");
        return;
      }
      long totalCopied = 0L;
      byte[] buffer = new byte[256 * 1024];
      try (FileOutputStream output = new FileOutputStream(tempFile)) {
        int read;
        while ((read = input.read(buffer)) != -1) {
          totalCopied += read;
          if (maxBytes > 0L && totalCopied > maxBytes) {
            output.close();
            //noinspection ResultOfMethodCallIgnored
            tempFile.delete();
            postError(callback, "FILE_TOO_LARGE", "Selected file exceeds expected size limit");
            return;
          }
          output.write(buffer, 0, read);
        }
        output.getFD().sync();
      }

      Map<String, Object> response = new HashMap<>();
      response.put("path", tempFile.getAbsolutePath());
      response.put("displayName", displayName);
      response.put("isTemporaryCopy", Boolean.TRUE);
      mainHandler.post(() -> callback.success(response));
    } catch (Exception e) {
      //noinspection ResultOfMethodCallIgnored
      tempFile.delete();
      postError(callback, "IMPORT_COPY_FAILED", e.getMessage());
    }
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

  private void postError(MethodChannel.Result callback, String code, String message) {
    mainHandler.post(() -> callback.error(code, message, null));
  }
}
