package com.zhangaccounting.tally_llm;

import java.io.ByteArrayInputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.FilterInputStream;
import java.io.FilterOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Pure-Java unit tests verifying {@link TallyFileCopyHelper} H4 & M4 invariants:
 * - {@code InputStream.close()} throwing on normal copy triggers exactly ONE error callback and deletes temp file.
 * - {@code InputStream.close()} throwing on oversized copy triggers exactly ONE {@code FILE_TOO_LARGE} callback and deletes temp file.
 * - {@code OutputStream.close()} throwing triggers exactly ONE error callback and deletes temp file.
 * - Detach/cancel cleanup deletes temp file and delivers at most ONE callback even if a worker finishes concurrently.
 */
public final class TallyFileCopyHelperTest {

  private static final class RecordingCallback implements TallyFileCopyHelper.CopyCallback {
    final List<String> events = new ArrayList<>();
    File successFile;

    @Override
    public void onSuccess(File tempFile) {
      successFile = tempFile;
      events.add("SUCCESS:" + tempFile.getName());
    }

    @Override
    public void onError(String code, String message) {
      events.add("ERROR:" + code);
    }
  }

  private static InputStream failingOnCloseInput(byte[] data, String closeError) {
    return new FilterInputStream(new ByteArrayInputStream(data)) {
      @Override
      public void close() throws IOException {
        super.close();
        throw new IOException(closeError);
      }
    };
  }

  private static void assertTrue(boolean condition, String message) {
    if (!condition) {
      throw new AssertionError(message);
    }
  }

  public static void main(String[] args) throws Exception {
    File tempDir = Files.createTempDirectory("tally_java_copy_test_").toFile();
    try {
      testNormalCopySucceedsOnce(tempDir);
      testNormalCopyInputCloseThrowsSingleErrorAndDeletesTemp(tempDir);
      testOversizedCopyInputCloseThrowsSingleFileTooLargeAndDeletesTemp(tempDir);
      testOutputCloseThrowsSingleErrorAndDeletesTemp(tempDir);
      testCancelAndConcurrentDeliverRepliesOnceAndDeletesTemp(tempDir);
      System.out.println("PASS: TallyFileCopyHelper Java tests (all 5 cases)");
    } finally {
      File[] leftover = tempDir.listFiles();
      if (leftover != null) {
        for (File f : leftover) {
          //noinspection ResultOfMethodCallIgnored
          f.delete();
        }
      }
      //noinspection ResultOfMethodCallIgnored
      tempDir.delete();
    }
  }

  private static void testNormalCopySucceedsOnce(File tempDir) {
    File out = new File(tempDir, "ok.gguf");
    RecordingCallback cb = new RecordingCallback();
    TallyFileCopyHelper.ActiveCopyJob job = new TallyFileCopyHelper.ActiveCopyJob(out, cb);

    byte[] payload = new byte[] {0x47, 0x47, 0x55, 0x46, 1, 2, 3, 4};
    TallyFileCopyHelper.CopyOutcome outcome =
        TallyFileCopyHelper.copyStreamToTempFile(
            () -> new ByteArrayInputStream(payload), out, payload.length, job.cancelled);
    job.deliverOnce(outcome);
    // Second deliver attempt must be ignored.
    job.deliverOnce(TallyFileCopyHelper.CopyOutcome.copyFailed("duplicate"));

    assertTrue(cb.events.size() == 1, "Expected 1 callback, got " + cb.events);
    assertTrue(cb.events.get(0).equals("SUCCESS:ok.gguf"), "Expected success, got " + cb.events);
    assertTrue(out.exists() && out.length() == payload.length, "Expected valid temp file");
    //noinspection ResultOfMethodCallIgnored
    out.delete();
  }

  private static void testNormalCopyInputCloseThrowsSingleErrorAndDeletesTemp(File tempDir) {
    File out = new File(tempDir, "close_err.gguf");
    RecordingCallback cb = new RecordingCallback();
    TallyFileCopyHelper.ActiveCopyJob job = new TallyFileCopyHelper.ActiveCopyJob(out, cb);

    byte[] payload = new byte[] {0x47, 0x47, 0x55, 0x46, 5, 6, 7, 8};
    TallyFileCopyHelper.CopyOutcome outcome =
        TallyFileCopyHelper.copyStreamToTempFile(
            () -> failingOnCloseInput(payload, "close boom"), out, payload.length, job.cancelled);
    job.deliverOnce(outcome);

    assertTrue(cb.events.size() == 1, "Expected exactly 1 callback, got " + cb.events);
    assertTrue(
        cb.events.get(0).equals("ERROR:IMPORT_COPY_FAILED"),
        "Expected IMPORT_COPY_FAILED, got " + cb.events);
    assertTrue(!out.exists(), "Temp file must be deleted when InputStream.close() throws");
  }

  private static void testOversizedCopyInputCloseThrowsSingleFileTooLargeAndDeletesTemp(
      File tempDir) {
    File out = new File(tempDir, "oversize_close_err.gguf");
    RecordingCallback cb = new RecordingCallback();
    TallyFileCopyHelper.ActiveCopyJob job = new TallyFileCopyHelper.ActiveCopyJob(out, cb);

    byte[] payload = new byte[64];
    TallyFileCopyHelper.CopyOutcome outcome =
        TallyFileCopyHelper.copyStreamToTempFile(
            () -> failingOnCloseInput(payload, "close boom on oversize"),
            out,
            16,
            job.cancelled);
    job.deliverOnce(outcome);

    assertTrue(cb.events.size() == 1, "Expected exactly 1 callback, got " + cb.events);
    assertTrue(
        cb.events.get(0).equals("ERROR:FILE_TOO_LARGE"),
        "Expected FILE_TOO_LARGE, got " + cb.events);
    assertTrue(!out.exists(), "Temp file must be deleted on oversized + close error");
  }

  private static void testOutputCloseThrowsSingleErrorAndDeletesTemp(File tempDir) {
    File out = new File(tempDir, "out_close_err.gguf");
    RecordingCallback cb = new RecordingCallback();
    TallyFileCopyHelper.ActiveCopyJob job = new TallyFileCopyHelper.ActiveCopyJob(out, cb);

    byte[] payload = new byte[] {0x47, 0x47, 0x55, 0x46, 9, 10};
    TallyFileCopyHelper.CopyOutcome outcome =
        TallyFileCopyHelper.copyStreamToTempFile(
            () -> new ByteArrayInputStream(payload),
            file ->
                new FilterOutputStream(new FileOutputStream(file)) {
                  @Override
                  public void close() throws IOException {
                    super.close();
                    throw new IOException("disk flush failure");
                  }
                },
            out,
            payload.length,
            job.cancelled);
    job.deliverOnce(outcome);

    assertTrue(cb.events.size() == 1, "Expected exactly 1 callback, got " + cb.events);
    assertTrue(
        cb.events.get(0).equals("ERROR:IMPORT_COPY_FAILED"),
        "Expected IMPORT_COPY_FAILED, got " + cb.events);
    assertTrue(!out.exists(), "Temp file must be deleted when OutputStream.close() throws");
  }

  private static void testCancelAndConcurrentDeliverRepliesOnceAndDeletesTemp(File tempDir)
      throws Exception {
    File out = new File(tempDir, "detached.gguf");
    Files.write(out.toPath(), new byte[] {1, 2, 3, 4});

    RecordingCallback cb = new RecordingCallback();
    TallyFileCopyHelper.ActiveCopyJob job = new TallyFileCopyHelper.ActiveCopyJob(out, cb);

    // Simulate engine detach before/during worker delivery.
    job.cancelAndCleanup("DETACHED", "Engine detached");
    assertTrue(!out.exists(), "Detach must delete temp file");

    // Simulate worker writing late temp file and trying to deliver success.
    Files.write(out.toPath(), new byte[] {5, 6, 7, 8});
    job.deliverOnce(TallyFileCopyHelper.CopyOutcome.success(out));

    assertTrue(cb.events.size() == 1, "Expected single callback after detach, got " + cb.events);
    assertTrue(
        cb.events.get(0).equals("ERROR:DETACHED"),
        "Expected DETACHED error, got " + cb.events);
    assertTrue(!out.exists(), "Late success delivery after detach must delete temp file");

    // Also test pre-cancelled copyStreamToTempFile skips copying cleanly.
    AtomicBoolean preCancelled = new AtomicBoolean(true);
    TallyFileCopyHelper.CopyOutcome cancelledOutcome =
        TallyFileCopyHelper.copyStreamToTempFile(
            () -> new ByteArrayInputStream(new byte[] {1, 2, 3}),
            out,
            10,
            preCancelled);
    assertTrue(
        cancelledOutcome.status == TallyFileCopyHelper.Status.CANCELLED,
        "Pre-cancelled copy must return CANCELLED");
    assertTrue(!out.exists(), "Pre-cancelled copy must not leave temp file");
  }
}
