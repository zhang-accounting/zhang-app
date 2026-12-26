package com.zhangaccounting.tally_llm;

import java.io.ByteArrayInputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.FilterInputStream;
import java.io.FilterOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Queue;
import java.util.Set;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Pure-Java unit tests verifying {@link TallyFileCopyHelper} H4 & M8 invariants:
 * 1. Normal copy succeeds and delivers exactly once.
 * 2. {@code InputStream.close()} throwing on normal copy triggers one error and deletes temp file.
 * 3. {@code InputStream.close()} throwing on oversized copy triggers one {@code FILE_TOO_LARGE} and deletes temp file.
 * 4. {@code OutputStream.close()} throwing triggers one error and deletes temp file.
 * 5. Engine detach between background completion and main-thread execution deletes temp file and never invokes stale callback (M8).
 * 6. Engine detach while background thread is blocked in {@code InputStream.read()} closes the stream, unblocks the thread, and deletes temp file (M8).
 */
public final class TallyFileCopyHelperTest {

  private static final class RecordingCallback implements TallyFileCopyHelper.CopyCallback {
    final List<String> events = new ArrayList<>();

    @Override
    public void onSuccess(File tempFile) {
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
      testDetachBetweenBackgroundCompletionAndMainDeliveryDeletesTempWithoutCallback(tempDir);
      testDetachWhileBlockedInReadClosesStreamAndCleansTemp(tempDir);
      System.out.println("PASS: TallyFileCopyHelper Java tests (all 6 cases)");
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
    TallyFileCopyHelper.ActiveCopyJob job = new TallyFileCopyHelper.ActiveCopyJob(out, 1L, cb);

    byte[] payload = new byte[] {0x47, 0x47, 0x55, 0x46, 1, 2, 3, 4};
    TallyFileCopyHelper.CopyOutcome outcome =
        TallyFileCopyHelper.copyStreamToTempFile(
            () -> new ByteArrayInputStream(payload), out, payload.length, job);
    job.deliverOnceOnMain(outcome);
    job.deliverOnceOnMain(TallyFileCopyHelper.CopyOutcome.copyFailed("duplicate"));

    assertTrue(cb.events.size() == 1, "Expected 1 callback, got " + cb.events);
    assertTrue(cb.events.get(0).equals("SUCCESS:ok.gguf"), "Expected success, got " + cb.events);
    assertTrue(out.exists() && out.length() == payload.length, "Expected valid temp file");
    //noinspection ResultOfMethodCallIgnored
    out.delete();
  }

  private static void testNormalCopyInputCloseThrowsSingleErrorAndDeletesTemp(File tempDir) {
    File out = new File(tempDir, "close_err.gguf");
    RecordingCallback cb = new RecordingCallback();
    TallyFileCopyHelper.ActiveCopyJob job = new TallyFileCopyHelper.ActiveCopyJob(out, 1L, cb);

    byte[] payload = new byte[] {0x47, 0x47, 0x55, 0x46, 5, 6, 7, 8};
    TallyFileCopyHelper.CopyOutcome outcome =
        TallyFileCopyHelper.copyStreamToTempFile(
            () -> failingOnCloseInput(payload, "close boom"), out, payload.length, job);
    job.deliverOnceOnMain(outcome);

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
    TallyFileCopyHelper.ActiveCopyJob job = new TallyFileCopyHelper.ActiveCopyJob(out, 1L, cb);

    byte[] payload = new byte[64];
    TallyFileCopyHelper.CopyOutcome outcome =
        TallyFileCopyHelper.copyStreamToTempFile(
            () -> failingOnCloseInput(payload, "close boom on oversize"), out, 16, job);
    job.deliverOnceOnMain(outcome);

    assertTrue(cb.events.size() == 1, "Expected exactly 1 callback, got " + cb.events);
    assertTrue(
        cb.events.get(0).equals("ERROR:FILE_TOO_LARGE"),
        "Expected FILE_TOO_LARGE, got " + cb.events);
    assertTrue(!out.exists(), "Temp file must be deleted on oversized + close error");
  }

  private static void testOutputCloseThrowsSingleErrorAndDeletesTemp(File tempDir) {
    File out = new File(tempDir, "out_close_err.gguf");
    RecordingCallback cb = new RecordingCallback();
    TallyFileCopyHelper.ActiveCopyJob job = new TallyFileCopyHelper.ActiveCopyJob(out, 1L, cb);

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
            job);
    job.deliverOnceOnMain(outcome);

    assertTrue(cb.events.size() == 1, "Expected exactly 1 callback, got " + cb.events);
    assertTrue(
        cb.events.get(0).equals("ERROR:IMPORT_COPY_FAILED"),
        "Expected IMPORT_COPY_FAILED, got " + cb.events);
    assertTrue(!out.exists(), "Temp file must be deleted when OutputStream.close() throws");
  }

  private static void testDetachBetweenBackgroundCompletionAndMainDeliveryDeletesTempWithoutCallback(
      File tempDir) {
    File out = new File(tempDir, "detach_mid_post.gguf");
    RecordingCallback cb = new RecordingCallback();
    AtomicLong engineGen = new AtomicLong(1L);
    Set<TallyFileCopyHelper.ActiveCopyJob> activeJobs = new HashSet<>();
    Queue<Runnable> mainQueue = new ArrayDeque<>();

    TallyFileCopyHelper.ActiveCopyJob job =
        new TallyFileCopyHelper.ActiveCopyJob(out, engineGen.get(), cb);
    activeJobs.add(job);

    byte[] payload = new byte[] {0x47, 0x47, 0x55, 0x46, 1, 2, 3, 4};
    TallyFileCopyHelper.CopyOutcome outcome =
        TallyFileCopyHelper.copyStreamToTempFile(
            () -> new ByteArrayInputStream(payload), out, payload.length, job);

    // Background thread posts to main thread; job MUST stay tracked until main runs.
    job.dispatchToMain(
        outcome, mainQueue::add, engineGen::get, () -> activeJobs.remove(job));
    assertTrue(activeJobs.contains(job), "Job must remain tracked while queued on main thread");
    assertTrue(out.exists(), "Temp file exists before detach");

    // Engine detaches BEFORE mainQueue drains.
    engineGen.incrementAndGet();
    for (TallyFileCopyHelper.ActiveCopyJob j : new ArrayList<>(activeJobs)) {
      j.cancelAndCleanup("DETACHED", "Engine detached", false);
    }
    activeJobs.clear();
    assertTrue(!out.exists(), "Detach must immediately delete queued temp file");

    // Main-thread runnable now runs against the incremented engine generation.
    while (!mainQueue.isEmpty()) {
      mainQueue.poll().run();
    }

    assertTrue(
        cb.events.isEmpty(),
        "Detached Result must NEVER be invoked after engine detach, got " + cb.events);
    assertTrue(!out.exists(), "Temp file must remain deleted after queued main runnable runs");
  }

  private static void testDetachWhileBlockedInReadClosesStreamAndCleansTemp(File tempDir)
      throws Exception {
    File out = new File(tempDir, "blocked_read.gguf");
    RecordingCallback cb = new RecordingCallback();
    AtomicLong engineGen = new AtomicLong(1L);
    TallyFileCopyHelper.ActiveCopyJob job =
        new TallyFileCopyHelper.ActiveCopyJob(out, engineGen.get(), cb);

    CountDownLatch enteredRead = new CountDownLatch(1);
    CountDownLatch closedLatch = new CountDownLatch(1);
    AtomicBoolean streamClosed = new AtomicBoolean(false);

    InputStream blockingInput =
        new InputStream() {
          private boolean sentFirstChunk = false;

          @Override
          public int read() throws IOException {
            byte[] one = new byte[1];
            int n = read(one, 0, 1);
            return n == -1 ? -1 : (one[0] & 0xFF);
          }

          @Override
          public int read(byte[] b, int off, int len) throws IOException {
            if (!sentFirstChunk) {
              sentFirstChunk = true;
              b[off] = 0x47;
              b[off + 1] = 0x47;
              b[off + 2] = 0x55;
              b[off + 3] = 0x46;
              return 4;
            }
            enteredRead.countDown();
            try {
              closedLatch.await(5, TimeUnit.SECONDS);
            } catch (InterruptedException ignored) {
            }
            if (streamClosed.get()) {
              throw new IOException("Stream closed on detach");
            }
            return -1;
          }

          @Override
          public void close() {
            streamClosed.set(true);
            closedLatch.countDown();
          }
        };

    AtomicBoolean workerDone = new AtomicBoolean(false);
    TallyFileCopyHelper.CopyOutcome[] outcomeBox = new TallyFileCopyHelper.CopyOutcome[1];
    Thread worker =
        new Thread(
            () -> {
              outcomeBox[0] =
                  TallyFileCopyHelper.copyStreamToTempFile(() -> blockingInput, out, 1024, job);
              workerDone.set(true);
            });
    worker.start();

    assertTrue(enteredRead.await(5, TimeUnit.SECONDS), "Worker should enter blocking read");

    // Trigger detach/cancel while worker is blocked inside InputStream.read().
    engineGen.incrementAndGet();
    job.cancelAndCleanup("DETACHED", "Engine detached", false);

    worker.join(5000);
    assertTrue(workerDone.get(), "Blocked read must unblock promptly when stream is closed");
    assertTrue(streamClosed.get(), "Active InputStream must be closed on cancel/detach");
    assertTrue(
        outcomeBox[0].status == TallyFileCopyHelper.Status.CANCELLED,
        "Expected CANCELLED outcome, got " + outcomeBox[0].status);
    assertTrue(!out.exists(), "Temp file must be cleaned up after blocked read unblocks");
    assertTrue(cb.events.isEmpty(), "Detached callback must not be invoked");
  }
}
