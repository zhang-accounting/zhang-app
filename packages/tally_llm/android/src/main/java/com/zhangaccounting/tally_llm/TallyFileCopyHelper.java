package com.zhangaccounting.tally_llm;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Pure-Java file copy and single-reply helper for {@link TallyLlmPlugin}.
 *
 * <p>Guarantees that all {@code InputStream} and {@code OutputStream} resources
 * exit their {@code try-with-resources} scopes BEFORE any result is delivered,
 * deletes temporary files on every failure or cancellation path, and enforces
 * at-most-once callback delivery.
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

  /** Tracks an active or queued copy job through a single completion point. */
  static final class ActiveCopyJob {
    final File tempFile;
    final AtomicBoolean cancelled = new AtomicBoolean(false);
    private final AtomicBoolean replied = new AtomicBoolean(false);
    private final CopyCallback callback;

    ActiveCopyJob(File tempFile, CopyCallback callback) {
      this.tempFile = tempFile;
      this.callback = callback;
    }

    boolean isCancelled() {
      return cancelled.get();
    }

    /** Delivers [outcome] at most once; cleans up temp file if already cancelled. */
    void deliverOnce(CopyOutcome outcome) {
      if (cancelled.get()) {
        deleteQuietly(tempFile);
        if (replied.compareAndSet(false, true)) {
          callback.onError("DETACHED", "Plugin detached before selected file could be copied");
        }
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

    /** Marks the job cancelled (e.g. on engine detach), removes temp file, and replies once. */
    void cancelAndCleanup(String code, String message) {
      cancelled.set(true);
      deleteQuietly(tempFile);
      if (replied.compareAndSet(false, true)) {
        callback.onError(code, message);
      }
    }
  }

  private TallyFileCopyHelper() {}

  static CopyOutcome copyStreamToTempFile(
      InputStreamSupplier inputSupplier,
      File tempFile,
      long maxBytes,
      AtomicBoolean cancelled) {
    return copyStreamToTempFile(
        inputSupplier,
        file -> new FileOutputStream(file),
        tempFile,
        maxBytes,
        cancelled);
  }

  static CopyOutcome copyStreamToTempFile(
      InputStreamSupplier inputSupplier,
      OutputStreamFactory outputFactory,
      File tempFile,
      long maxBytes,
      AtomicBoolean cancelled) {
    boolean tooLarge = false;
    boolean openFailed = false;
    boolean wasCancelled = cancelled != null && cancelled.get();
    String failureMessage = null;

    if (!wasCancelled) {
      try (InputStream input = inputSupplier.open()) {
        if (input == null) {
          openFailed = true;
          failureMessage = "Unable to open selected document stream";
        } else {
          long totalCopied = 0L;
          byte[] buffer = new byte[CHUNK_SIZE];
          try (OutputStream output = outputFactory.open(tempFile)) {
            int read;
            while ((read = input.read(buffer)) != -1) {
              if (cancelled != null && cancelled.get()) {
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
      } catch (Exception e) {
        failureMessage = e.getMessage() != null ? e.getMessage() : e.getClass().getSimpleName();
      }
    }

    if (cancelled != null && cancelled.get()) {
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
