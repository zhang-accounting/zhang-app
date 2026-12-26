package com.zhangaccounting.tally_llm;

import java.io.Closeable;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.LongSupplier;

/**
 * Pure-Java file copy, stream interruption, and engine-generation-guarded
 * single-reply helper for {@link TallyLlmPlugin}.
 *
 * <p>Guarantees:
 * <ul>
 *   <li>All {@code InputStream} and {@code OutputStream} resources completely
 *       exit {@code try-with-resources} BEFORE any outcome is decided.</li>
 *   <li>Blocking reads are interrupted on detach/cancel by closing the active
 *       stream references immediately.</li>
 *   <li>Jobs remain tracked until main-thread delivery completes; if the
 *       engine detaches between background completion and main-thread
 *       execution, the temporary file is deleted and the detached {@code Result}
 *       is never invoked.</li>
 * </ul>
 */
final class TallyFileCopyHelper {

  private static final int CHUNK_SIZE = 256 * 1024;

  @FunctionalInterface
  interface InputStreamSupplier {
    InputStream open() throws Exception;
  }

  @FunctionalInterface
  interface OutputStreamFactory {
    OutputStream open(File file) throws IOException;
  }

  @FunctionalInterface
  interface MainThreadDispatcher {
    void post(Runnable action);
  }

  interface CopyCallback {
    void onSuccess(File tempFile);

    void onError(String code, String message);
  }

  enum Status {
    SUCCESS,
    FILE_TOO_LARGE,
    OPEN_FAILED,
    COPY_FAILED,
    CANCELLED
  }

  static final class CopyOutcome {
    final Status status;
    final File file;
    final String errorCode;
    final String errorMessage;

    private CopyOutcome(Status status, File file, String errorCode, String errorMessage) {
      this.status = status;
      this.file = file;
      this.errorCode = errorCode;
      this.errorMessage = errorMessage;
    }

    static CopyOutcome success(File file) {
      return new CopyOutcome(Status.SUCCESS, file, null, null);
    }

    static CopyOutcome fileTooLarge() {
      return new CopyOutcome(
          Status.FILE_TOO_LARGE, null, "FILE_TOO_LARGE", "Selected file exceeds expected size limit");
    }

    static CopyOutcome openFailed(String message) {
      return new CopyOutcome(Status.OPEN_FAILED, null, "IMPORT_OPEN_FAILED", message);
    }

    static CopyOutcome copyFailed(String message) {
      return new CopyOutcome(Status.COPY_FAILED, null, "IMPORT_COPY_FAILED", message);
    }

    static CopyOutcome cancelled(String message) {
      return new CopyOutcome(Status.CANCELLED, null, "DETACHED", message);
    }
  }

  /**
   * Tracks an active, queued, or awaiting-main-thread-delivery copy job until
   * main-thread delivery finishes or engine detachment invalidates it (M8).
   */
  static final class ActiveCopyJob {
    final File tempFile;
    final long engineGeneration;
    final AtomicBoolean cancelled = new AtomicBoolean(false);

    private final AtomicBoolean replied = new AtomicBoolean(false);
    private final AtomicReference<InputStream> activeInput = new AtomicReference<>();
    private final AtomicReference<OutputStream> activeOutput = new AtomicReference<>();
    private final CopyCallback callback;

    ActiveCopyJob(File tempFile, long engineGeneration, CopyCallback callback) {
      this.tempFile = tempFile;
      this.engineGeneration = engineGeneration;
      this.callback = callback;
    }

    boolean isCancelled() {
      return cancelled.get();
    }

    void attachInput(InputStream input) {
      activeInput.set(input);
      if (cancelled.get()) {
        closeQuietly(activeInput.getAndSet(null));
      }
    }

    void attachOutput(OutputStream output) {
      activeOutput.set(output);
      if (cancelled.get()) {
        closeQuietly(activeOutput.getAndSet(null));
      }
    }

    void clearStreams() {
      activeInput.set(null);
      activeOutput.set(null);
    }

    /**
     * Posts final delivery to [dispatcher] while keeping the job tracked until
     * [onMainSettled] runs on the main thread (M8).
     */
    void dispatchToMain(
        CopyOutcome outcome,
        MainThreadDispatcher dispatcher,
        LongSupplier currentEngineGeneration,
        Runnable onMainSettled) {
      // If already cancelled or engine generation already changed before post,
      // clean up immediately without invoking a detached callback.
      if (cancelled.get() || currentEngineGeneration.getAsLong() != engineGeneration) {
        deleteQuietly(tempFile);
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
                deleteQuietly(tempFile);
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

    /** Direct synchronous single-reply delivery for callers already on main thread. */
    void deliverOnceOnMain(CopyOutcome outcome) {
      if (cancelled.get()) {
        deleteQuietly(tempFile);
        replied.set(true);
        return;
      }
      if (!replied.compareAndSet(false, true)) {
        if (outcome.status == Status.SUCCESS) {
          deleteQuietly(tempFile);
        }
        return;
      }
      if (outcome.status == Status.SUCCESS && outcome.file != null) {
        callback.onSuccess(outcome.file);
      } else {
        deleteQuietly(tempFile);
        callback.onError(
            outcome.errorCode != null ? outcome.errorCode : "IMPORT_COPY_FAILED",
            outcome.errorMessage != null ? outcome.errorMessage : "Failed to copy selected file");
      }
    }

    /**
     * Invalidates the job on engine detach: interrupts any blocked stream
     * reads by closing active streams, deletes the temp file, and optionally
     * replies with an error if [notifyCallback] is true (false on detach).
     */
    void cancelAndCleanup(String code, String message, boolean notifyCallback) {
      cancelled.set(true);
      closeQuietly(activeInput.getAndSet(null));
      closeQuietly(activeOutput.getAndSet(null));
      deleteQuietly(tempFile);
      if (replied.compareAndSet(false, true) && notifyCallback) {
        callback.onError(code, message);
      }
    }
  }

  private TallyFileCopyHelper() {}

  static CopyOutcome copyStreamToTempFile(
      InputStreamSupplier inputSupplier,
      File tempFile,
      long maxBytes,
      ActiveCopyJob job) {
    return copyStreamToTempFile(
        inputSupplier,
        file -> new FileOutputStream(file),
        tempFile,
        maxBytes,
        job);
  }

  static CopyOutcome copyStreamToTempFile(
      InputStreamSupplier inputSupplier,
      OutputStreamFactory outputFactory,
      File tempFile,
      long maxBytes,
      ActiveCopyJob job) {
    boolean tooLarge = false;
    boolean openFailed = false;
    boolean wasCancelled = job != null && job.isCancelled();
    String failureMessage = null;

    if (!wasCancelled) {
      try (InputStream input = inputSupplier.open()) {
        if (input == null) {
          openFailed = true;
          failureMessage = "Unable to open selected document stream";
        } else {
          if (job != null) {
            job.attachInput(input);
            if (job.isCancelled()) {
              wasCancelled = true;
            }
          }
          if (!wasCancelled) {
            long totalCopied = 0L;
            byte[] buffer = new byte[CHUNK_SIZE];
            try (OutputStream output = outputFactory.open(tempFile)) {
              if (job != null) {
                job.attachOutput(output);
                if (job.isCancelled()) {
                  wasCancelled = true;
                }
              }
              if (!wasCancelled) {
                int read;
                while ((read = input.read(buffer)) != -1) {
                  if (job != null && job.isCancelled()) {
                    wasCancelled = true;
                    break;
                  }
                  totalCopied += read;
                  if (maxBytes > 0L && totalCopied > maxBytes) {
                    tooLarge = true;
                    break;
                  }
                  output.write(buffer, 0, read);
                }
                if (!tooLarge && !wasCancelled) {
                  output.flush();
                  if (output instanceof FileOutputStream) {
                    ((FileOutputStream) output).getFD().sync();
                  }
                }
              }
            }
          }
        }
      } catch (Exception e) {
        failureMessage = e.getMessage() != null ? e.getMessage() : e.getClass().getSimpleName();
      } finally {
        if (job != null) {
          job.clearStreams();
        }
      }
    }

    if (job != null && job.isCancelled()) {
      wasCancelled = true;
    }

    // All streams are now completely closed; decide ONE unique outcome and
    // clean up tempFile on every non-success path.
    if (wasCancelled) {
      deleteQuietly(tempFile);
      return CopyOutcome.cancelled("Plugin detached before selected file could be copied");
    }
    if (tooLarge) {
      deleteQuietly(tempFile);
      return CopyOutcome.fileTooLarge();
    }
    if (openFailed) {
      deleteQuietly(tempFile);
      return CopyOutcome.openFailed(failureMessage);
    }
    if (failureMessage != null) {
      deleteQuietly(tempFile);
      return CopyOutcome.copyFailed(failureMessage);
    }
    return CopyOutcome.success(tempFile);
  }

  static void closeQuietly(Closeable closeable) {
    if (closeable == null) return;
    try {
      closeable.close();
    } catch (Exception ignored) {
      // Best-effort interruption/cleanup.
    }
  }

  static void deleteQuietly(File file) {
    if (file == null) return;
    try {
      if (file.exists()) {
        //noinspection ResultOfMethodCallIgnored
        file.delete();
      }
    } catch (Exception ignored) {
      // Best-effort cleanup.
    }
  }
}
