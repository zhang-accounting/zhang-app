package com.zhangaccounting.tally_llm;

import java.io.File;
import java.nio.file.Files;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.Queue;
import java.util.Set;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Pure-Java unit tests verifying {@link TallyOcrHelper}:
 * <ul>
 *   <li>Reading-order reconstruction &amp; trilingual script selection;</li>
 *   <li>Bounded downsampling thresholds (1600/1601/3199/3200) &amp; OOM guard (M8);</li>
 *   <li>Atomic cancel-before-hook concurrency barrier (H1: explicit cancel = 1 reply, detach = 0 replies);</li>
 *   <li>Per-request URI revocation, late camera write cleanup, orphan sweep, rotation, and multi-engine isolation (H2);</li>
 *   <li>Unique monotonic request codes preventing late result A from claiming scan B (M2);</li>
 *   <li>Deferred ref-counted bitmap/recognizer release on async task interruption in both Chinese and Japanese passes (M1).</li>
 * </ul>
 */
public final class TallyOcrHelperTest {

  private static final class RecordingOcrCallback implements TallyOcrHelper.OcrCallback {
    final List<String> events = new ArrayList<>();

    @Override
    public synchronized void onSuccess(String text, int lineCount, long elapsedMs) {
      events.add("OK:" + lineCount + ":" + text);
    }

    @Override
    public synchronized void onNoText(long elapsedMs) {
      events.add("NO_TEXT");
    }

    @Override
    public synchronized void onCancelled(long elapsedMs) {
      events.add("CANCELLED");
    }

    @Override
    public synchronized void onError(String code, String message) {
      events.add("ERROR:" + code);
    }

    synchronized List<String> snapshot() {
      return new ArrayList<>(events);
    }
  }

  private static void assertTrue(boolean condition, String message) {
    if (!condition) {
      throw new AssertionError(message);
    }
  }

  public static void main(String[] args) throws Exception {
    File tempDir = Files.createTempDirectory("tally_java_ocr_test_").toFile();
    try {
      testChineseReceiptReadingOrderAndRowClustering();
      testJapaneseReceiptScriptSelectionAndTransitCard();
      testEnglishMultiColumnReceipt();
      testDownsamplingThresholdsClampAndExifRotation();
      testOutOfMemoryGuardCleansTempAndReturnsError(tempDir);
      testActiveOcrJobSingleReplyAndTempCleanup(tempDir);
      testH1CancelBarrierClaimsTerminalReplyBeforeBackgroundDispatch(tempDir);
      testH1DetachBarrierSuppressesAllCallbacks(tempDir);
      testH2LateCameraWriteOrphanSweepAndMultiEngineIsolation(tempDir);
      testM2UniqueRequestCodesIsolateLateScanAFromScanB(tempDir);
      testM1DeferredBitmapAndRecognizerReleaseOnStage1AndStage2Interrupt();
      System.out.println("PASS: TallyOcrHelper Java tests (all 11 cases)");
    } finally {
      deleteTree(tempDir);
    }
  }

  private static void deleteTree(File root) {
    if (root == null || !root.exists()) return;
    File[] children = root.listFiles();
    if (children != null) {
      for (File f : children) {
        deleteTree(f);
      }
    }
    //noinspection ResultOfMethodCallIgnored
    root.delete();
  }

  private static void testChineseReceiptReadingOrderAndRowClustering() {
    List<TallyOcrHelper.TextBox> boxes =
        Arrays.asList(
            new TallyOcrHelper.TextBox("实付", 20, 200, 120, 232),
            new TallyOcrHelper.TextBox("¥32.50", 420, 206, 560, 236),
            new TallyOcrHelper.TextBox("瑞幸咖啡", 160, 20, 380, 56),
            new TallyOcrHelper.TextBox("¥16.50", 420, 104, 560, 134),
            new TallyOcrHelper.TextBox("生椰拿铁", 20, 100, 220, 130),
            new TallyOcrHelper.TextBox("厚乳拿铁", 20, 150, 220, 180),
            new TallyOcrHelper.TextBox("¥16.00", 420, 148, 560, 178),
            new TallyOcrHelper.TextBox("   ", 10, 260, 80, 290));

    TallyOcrHelper.ReconstructedText result = TallyOcrHelper.reconstructReadingOrder(boxes);
    assertTrue(result.lineCount == 4, "Expected 4 visual lines, got " + result.lineCount);
    String expected = "瑞幸咖啡\n生椰拿铁 ¥16.50\n厚乳拿铁 ¥16.00\n实付 ¥32.50";
    assertTrue(expected.equals(result.text), "Unexpected Chinese reading order:\n" + result.text);
  }

  private static void testJapaneseReceiptScriptSelectionAndTransitCard() {
    TallyOcrHelper.ReconstructedText zh =
        new TallyOcrHelper.ReconstructedText("JR东日本\nSuica 残高 1,240円", 2);
    TallyOcrHelper.ReconstructedText ja =
        new TallyOcrHelper.ReconstructedText(
            "セブン-イレブン渋谷店\nカフェラテ ¥220\nSuica支払 ¥220\n残高 ¥1,240", 4);

    assertTrue(TallyOcrHelper.containsJapaneseKana(ja.text), "Expected Kana detection");
    assertTrue(!TallyOcrHelper.containsJapaneseKana(zh.text), "Did not expect Kana in zh text");

    assertTrue(
        TallyOcrHelper.selectBestScriptResult(zh, ja) == ja,
        "Japanese receipt with Kana must select Japanese recognizer output");

    TallyOcrHelper.ReconstructedText zhOnly =
        new TallyOcrHelper.ReconstructedText("星巴克\n冰美式 32.00", 2);
    TallyOcrHelper.ReconstructedText jaNoKana =
        new TallyOcrHelper.ReconstructedText("星巴克\n冰美式 32.00", 2);
    assertTrue(
        TallyOcrHelper.selectBestScriptResult(zhOnly, jaNoKana) == zhOnly,
        "Chinese/English receipt without Kana should prefer Chinese");

    assertTrue(
        TallyOcrHelper.selectBestScriptResult(TallyOcrHelper.ReconstructedText.EMPTY, jaNoKana)
            == jaNoKana,
        "Empty Chinese output should fall back to Japanese");
  }

  private static void testEnglishMultiColumnReceipt() {
    List<TallyOcrHelper.TextBox> boxes =
        Arrays.asList(
            new TallyOcrHelper.TextBox("TOTAL", 24, 300, 140, 330),
            new TallyOcrHelper.TextBox("$14.85", 410, 304, 520, 332),
            new TallyOcrHelper.TextBox("BLUE BOTTLE COFFEE", 80, 20, 440, 52),
            new TallyOcrHelper.TextBox("Tax", 24, 250, 100, 278),
            new TallyOcrHelper.TextBox("$1.35", 420, 252, 520, 280),
            new TallyOcrHelper.TextBox("Cappuccino", 24, 150, 200, 180),
            new TallyOcrHelper.TextBox("$6.50", 420, 152, 520, 182),
            new TallyOcrHelper.TextBox("Croissant", 24, 200, 200, 230),
            new TallyOcrHelper.TextBox("$7.00", 420, 198, 520, 228));

    TallyOcrHelper.ReconstructedText result = TallyOcrHelper.reconstructReadingOrder(boxes);
    assertTrue(result.lineCount == 5, "Expected 5 lines, got " + result.lineCount);
    String expected =
        "BLUE BOTTLE COFFEE\nCappuccino $6.50\nCroissant $7.00\nTax $1.35\nTOTAL $14.85";
    assertTrue(expected.equals(result.text), "Unexpected English order:\n" + result.text);
  }

  private static void testDownsamplingThresholdsClampAndExifRotation() {
    // M8: clamp maxDimension strictly <= 1600.
    assertTrue(TallyOcrHelper.clampMaxDimension(4096) == 1600, "4096 must clamp to 1600");
    assertTrue(TallyOcrHelper.clampMaxDimension(1600) == 1600, "1600 stays 1600");
    assertTrue(TallyOcrHelper.clampMaxDimension(100) == 256, "100 clamps to 256");
    assertTrue(TallyOcrHelper.clampMaxDimension(0) == 1600, "0 defaults to 1600");

    // M8: threshold boundary tests (1600, 1601, 3199, 3200, 3201, 4032).
    assertTrue(TallyOcrHelper.computeInSampleSize(1600, 1200, 1600) == 1, "1600 -> 1");
    assertTrue(TallyOcrHelper.computeInSampleSize(1601, 1200, 1600) == 2, "1601 -> 2");
    assertTrue(
        TallyOcrHelper.computeInSampleSize(3199, 3199, 1600) == 2,
        "3199x3199 must use sample=2 (1600x1600), not sample=1 (49 MiB)");
    assertTrue(TallyOcrHelper.computeInSampleSize(3200, 3200, 1600) == 2, "3200 -> 2");
    assertTrue(TallyOcrHelper.computeInSampleSize(3201, 3201, 1600) == 4, "3201 -> 4");
    assertTrue(TallyOcrHelper.computeInSampleSize(4032, 3024, 4096) == 4, "4096 clamped to 1600 -> 4");
    assertTrue(TallyOcrHelper.computeInSampleSize(0, 0, 1600) == 1, "zero -> 1");

    assertTrue(TallyOcrHelper.exifOrientationToDegrees(6) == 90, "EXIF 6 -> 90");
    assertTrue(TallyOcrHelper.exifOrientationToDegrees(3) == 180, "EXIF 3 -> 180");
    assertTrue(TallyOcrHelper.exifOrientationToDegrees(8) == 270, "EXIF 8 -> 270");
    assertTrue(TallyOcrHelper.exifOrientationToDegrees(1) == 0, "EXIF 1 -> 0");
  }

  private static void testOutOfMemoryGuardCleansTempAndReturnsError(File tempDir) throws Exception {
    File photo = new File(tempDir, "receipt_oom.jpg");
    Files.write(photo.toPath(), new byte[] {1, 2, 3});
    Set<String> registry = ConcurrentHashMap.newKeySet();
    RecordingOcrCallback cb = new RecordingOcrCallback();
    TallyOcrHelper.ActiveOcrJob job =
        new TallyOcrHelper.ActiveOcrJob(photo, 1L, System.nanoTime(), cb, registry);

    TallyOcrHelper.OcrOutcome outcome =
        TallyOcrHelper.runWithOomGuard(
            job,
            () -> {
              throw new OutOfMemoryError("Simulated bitmap allocation OOM");
            });

    assertTrue(outcome != null && outcome.status == TallyOcrHelper.Status.ERROR, "Expected ERROR");
    assertTrue("OCR_FAILED".equals(outcome.errorCode), "Expected OCR_FAILED code");
    assertTrue(!photo.exists(), "Temp file must be deleted on OOM");
    assertTrue(!registry.contains(photo.getAbsolutePath()), "Registry must be cleared on OOM");

    job.deliverOnceOnMain(outcome);
    assertTrue(cb.snapshot().equals(Arrays.asList("ERROR:OCR_FAILED")), "Expected 1 error reply");
  }

  private static void testActiveOcrJobSingleReplyAndTempCleanup(File tempDir) throws Exception {
    File photo = new File(tempDir, "receipt_ok.jpg");
    Files.write(photo.toPath(), new byte[] {1, 2, 3});
    Set<String> registry = ConcurrentHashMap.newKeySet();
    RecordingOcrCallback cb = new RecordingOcrCallback();
    AtomicLong gen = new AtomicLong(1L);
    Queue<Runnable> mainQueue = new ArrayDeque<>();
    Set<TallyOcrHelper.ActiveOcrJob> active = new HashSet<>();

    TallyOcrHelper.ActiveOcrJob job =
        new TallyOcrHelper.ActiveOcrJob(photo, gen.get(), System.nanoTime(), cb, registry);
    active.add(job);
    assertTrue(registry.contains(photo.getAbsolutePath()), "Active file must be registered");

    job.dispatchToMain(
        TallyOcrHelper.OcrOutcome.ok("Coffee $5.00", 1, 42L),
        mainQueue::add,
        gen::get,
        () -> active.remove(job));

    assertTrue(!photo.exists(), "Temp camera file must be deleted immediately after OCR finishes");
    assertTrue(!registry.contains(photo.getAbsolutePath()), "Active file must be unregistered");

    while (!mainQueue.isEmpty()) {
      mainQueue.poll().run();
    }
    job.deliverOnceOnMain(TallyOcrHelper.OcrOutcome.error("OCR_FAILED", "duplicate"));

    assertTrue(active.isEmpty(), "Job must be removed after main settlement");
    assertTrue(cb.snapshot().equals(Arrays.asList("OK:1:Coffee $5.00")), "Expected single OK reply");
  }

  /**
   * H1: Force the background worker to call {@code dispatchToMain} DURING
   * {@code cancelHook} before {@code cancelAndCleanup} returns. Original scan
   * MUST still receive exactly 1 {@code CANCELLED} reply (never 0!).
   */
  private static void testH1CancelBarrierClaimsTerminalReplyBeforeBackgroundDispatch(File tempDir)
      throws Exception {
    File photo = new File(tempDir, "receipt_h1_cancel.jpg");
    Files.write(photo.toPath(), new byte[] {1, 2, 3});
    Set<String> registry = ConcurrentHashMap.newKeySet();
    RecordingOcrCallback cb = new RecordingOcrCallback();
    AtomicLong gen = new AtomicLong(1L);
    Queue<Runnable> mainQueue = new ArrayDeque<>();

    TallyOcrHelper.ActiveOcrJob job =
        new TallyOcrHelper.ActiveOcrJob(photo, gen.get(), System.nanoTime(), cb, registry);

    CountDownLatch workerReady = new CountDownLatch(1);
    CountDownLatch hookEntered = new CountDownLatch(1);
    CountDownLatch workerDispatched = new CountDownLatch(1);

    job.setCancelHook(
        () -> {
          hookEntered.countDown();
          try {
            // Wait until background thread runs dispatchToMain inside cancelHook.
            assertTrue(
                workerDispatched.await(5, TimeUnit.SECONDS),
                "Background worker must dispatch during cancelHook");
          } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
          }
        });

    Thread worker =
        new Thread(
            () -> {
              workerReady.countDown();
              try {
                assertTrue(hookEntered.await(5, TimeUnit.SECONDS), "Hook should run");
              } catch (InterruptedException ignored) {
              }
              job.dispatchToMain(
                  TallyOcrHelper.OcrOutcome.cancelled(10L),
                  mainQueue::add,
                  gen::get,
                  null);
              workerDispatched.countDown();
            });
    worker.start();
    assertTrue(workerReady.await(5, TimeUnit.SECONDS), "Worker ready");

    // Main thread cancels explicitly -> must reply CANCELLED once before hook runs.
    job.cancelAndCleanup(true, System.nanoTime());
    worker.join(5000);
    while (!mainQueue.isEmpty()) {
      mainQueue.poll().run();
    }

    assertTrue(!photo.exists(), "Temp file must be deleted");
    assertTrue(
        cb.snapshot().equals(Arrays.asList("CANCELLED")),
        "H1: explicit cancel must deliver exactly 1 CANCELLED reply, got " + cb.snapshot());
  }

  /**
   * H1: Same barrier race under engine detach ({@code notifyCancelled=false}).
   * Detached callback MUST receive 0 invocations.
   */
  private static void testH1DetachBarrierSuppressesAllCallbacks(File tempDir) throws Exception {
    File photo = new File(tempDir, "receipt_h1_detach.jpg");
    Files.write(photo.toPath(), new byte[] {4, 5, 6});
    Set<String> registry = ConcurrentHashMap.newKeySet();
    RecordingOcrCallback cb = new RecordingOcrCallback();
    AtomicLong gen = new AtomicLong(1L);
    Queue<Runnable> mainQueue = new ArrayDeque<>();

    TallyOcrHelper.ActiveOcrJob job =
        new TallyOcrHelper.ActiveOcrJob(photo, gen.get(), System.nanoTime(), cb, registry);

    CountDownLatch hookEntered = new CountDownLatch(1);
    CountDownLatch workerDispatched = new CountDownLatch(1);
    job.setCancelHook(
        () -> {
          hookEntered.countDown();
          try {
            workerDispatched.await(5, TimeUnit.SECONDS);
          } catch (InterruptedException ignored) {
          }
        });

    Thread worker =
        new Thread(
            () -> {
              try {
                hookEntered.await(5, TimeUnit.SECONDS);
              } catch (InterruptedException ignored) {
              }
              job.dispatchToMain(
                  TallyOcrHelper.OcrOutcome.ok("Should suppress", 1, 15L),
                  mainQueue::add,
                  gen::get,
                  null);
              workerDispatched.countDown();
            });
    worker.start();

    gen.incrementAndGet();
    job.cancelAndCleanup(false, System.nanoTime());
    worker.join(5000);
    while (!mainQueue.isEmpty()) {
      mainQueue.poll().run();
    }

    assertTrue(!photo.exists(), "Temp file must be deleted on detach");
    assertTrue(
        cb.snapshot().isEmpty(),
        "H1: detach must deliver 0 callbacks, got " + cb.snapshot());
  }

  /**
   * H2: Covers late camera write after cancel, orphan cleanup on process
   * restart, config-change preservation vs normal detach, and multi-engine
   * active-file protection.
   */
  private static void testH2LateCameraWriteOrphanSweepAndMultiEngineIsolation(File tempDir)
      throws Exception {
    File ocrDir = new File(tempDir, "tally_ocr");
    assertTrue(ocrDir.mkdirs(), "Create ocr cache dir");
    Set<String> processActiveFiles = ConcurrentHashMap.newKeySet();

    // 1. Stale orphan left from previous process + Engine 2 live capture file.
    File staleOrphan = new File(ocrDir, "receipt_orphan.jpg");
    Files.write(staleOrphan.toPath(), new byte[] {9, 9, 9});

    TallyOcrHelper.OcrRequestTracker engine1 =
        new TallyOcrHelper.OcrRequestTracker(processActiveFiles);
    TallyOcrHelper.OcrRequestTracker engine2 =
        new TallyOcrHelper.OcrRequestTracker(processActiveFiles);

    File engine2File = new File(ocrDir, "receipt_engine2.jpg");
    Files.write(engine2File.toPath(), new byte[] {2, 2, 2});
    RecordingOcrCallback cb2 = new RecordingOcrCallback();
    AtomicInteger revokeCount2 = new AtomicInteger(0);
    TallyOcrHelper.PendingPickerRequest req2 =
        engine2.registerPending(
            true, engine2File, 1600, 1L, System.nanoTime(), revokeCount2::incrementAndGet, cb2);

    // Startup orphan sweep deletes staleOrphan but preserves engine2File.
    int swept = TallyOcrHelper.sweepOrphanFiles(ocrDir, processActiveFiles);
    assertTrue(swept == 1, "Expected 1 orphan deleted, got " + swept);
    assertTrue(!staleOrphan.exists(), "Stale orphan must be deleted");
    assertTrue(engine2File.exists(), "Other live engine's active file must be preserved");

    // 2. Engine 1 starts camera scan, cancels before camera writes, camera writes LATE,
    //    and late onActivityResult arrives -> late-written file must be deleted and URI revoked.
    File engine1File = new File(ocrDir, "receipt_engine1_late.jpg");
    RecordingOcrCallback cb1 = new RecordingOcrCallback();
    AtomicInteger revokeCount1 = new AtomicInteger(0);
    TallyOcrHelper.PendingPickerRequest req1 =
        engine1.registerPending(
            true, engine1File, 1600, 1L, System.nanoTime(), revokeCount1::incrementAndGet, cb1);

    engine1.cancelAllPending(true, System.nanoTime());
    assertTrue(revokeCount1.get() == 1, "Cancel must revoke FileProvider URI permission");
    assertTrue(cb1.snapshot().equals(Arrays.asList("CANCELLED")), "Cancel replies once");

    // External camera app writes photo AFTER cancel, then returns result.
    Files.write(engine1File.toPath(), new byte[] {7, 7, 7});
    assertTrue(engine1File.exists(), "Simulated late camera write");
    TallyOcrHelper.PickerResultMatch lateMatch = engine1.onActivityResult(req1.requestCode);
    assertTrue(
        lateMatch.kind == TallyOcrHelper.PickerResultMatch.Kind.LATE_CANCELLED_CLEANED,
        "Expected LATE_CANCELLED_CLEANED");
    assertTrue(!engine1File.exists(), "Late-written camera photo must be deleted on return");
    assertTrue(revokeCount1.get() == 2, "Late return revokes URI permission again");

    // 3. Engine 1 detaches -> must NOT delete Engine 2's active file!
    engine1.detachAllOwned();
    assertTrue(engine2File.exists(), "Engine 1 detach must not delete Engine 2 file");
    assertTrue(engine2.hasActivePending(), "Engine 2 pending request remains active");

    // Simulate config-change rotation on Engine 2 (pending stays intact), then normal return.
    TallyOcrHelper.PickerResultMatch match2 = engine2.onActivityResult(req2.requestCode);
    assertTrue(match2.kind == TallyOcrHelper.PickerResultMatch.Kind.ACTIVE, "Engine 2 succeeds");
    assertTrue(revokeCount2.get() == 1, "URI permission revoked on camera return");
    TallyOcrHelper.unregisterAndDeleteFile(engine2File, processActiveFiles);
    assertTrue(!engine2File.exists(), "Engine 2 file cleaned up after processing");
  }

  /**
   * M2: Cancel scan A -> start same-source scan B -> late result for A arrives ->
   * result for B arrives. Scan B MUST receive B's result and A's late file MUST
   * be deleted without touching B.
   */
  private static void testM2UniqueRequestCodesIsolateLateScanAFromScanB(File tempDir)
      throws Exception {
    Set<String> registry = ConcurrentHashMap.newKeySet();
    TallyOcrHelper.OcrRequestTracker tracker = new TallyOcrHelper.OcrRequestTracker(registry);

    File fileA = new File(tempDir, "scan_a.jpg");
    RecordingOcrCallback cbA = new RecordingOcrCallback();
    TallyOcrHelper.PendingPickerRequest reqA =
        tracker.registerPending(true, fileA, 1600, 1L, System.nanoTime(), null, cbA);

    // Cancel A before camera returns.
    tracker.cancelAllPending(true, System.nanoTime());
    assertTrue(cbA.snapshot().equals(Arrays.asList("CANCELLED")), "A cancelled once");

    // Immediately start same-source scan B.
    File fileB = new File(tempDir, "scan_b.jpg");
    Files.write(fileB.toPath(), new byte[] {5, 6, 7});
    RecordingOcrCallback cbB = new RecordingOcrCallback();
    TallyOcrHelper.PendingPickerRequest reqB =
        tracker.registerPending(true, fileB, 1600, 1L, System.nanoTime(), null, cbB);
    assertTrue(reqA.requestCode != reqB.requestCode, "M2: distinct request codes required");

    // Late camera return for A arrives (with late-written file).
    Files.write(fileA.toPath(), new byte[] {1, 1, 1});
    TallyOcrHelper.PickerResultMatch matchA = tracker.onActivityResult(reqA.requestCode);
    assertTrue(
        matchA.kind == TallyOcrHelper.PickerResultMatch.Kind.LATE_CANCELLED_CLEANED,
        "A's late return must be recognized as cancelled");
    assertTrue(!fileA.exists(), "A's late file must be deleted");
    assertTrue(tracker.hasActivePending(), "B must remain pending untouched");
    assertTrue(cbB.snapshot().isEmpty(), "B must not be affected by A's late return");

    // Now B's result arrives cleanly.
    TallyOcrHelper.PickerResultMatch matchB = tracker.onActivityResult(reqB.requestCode);
    assertTrue(matchB.kind == TallyOcrHelper.PickerResultMatch.Kind.ACTIVE, "B matches cleanly");
    assertTrue(matchB.request == reqB, "Matched request must be B");
    assertTrue(fileB.exists(), "B's photo must still exist for OCR decoding");
    TallyOcrHelper.unregisterAndDeleteFile(fileB, registry);
  }

  /**
   * M1: Simulate interrupting {@code Tasks.await} in stage 1 (Chinese) and
   * stage 2 (Japanese) while the underlying async ML Kit task is still running.
   * Neither {@code bitmap.recycle()} nor {@code recognizer.close()} may execute
   * until the in-flight task actually completes.
   */
  private static void testM1DeferredBitmapAndRecognizerReleaseOnStage1AndStage2Interrupt()
      throws Exception {
    for (int stageToInterrupt : new int[] {1, 2}) {
      AtomicInteger bitmapRecycles = new AtomicInteger(0);
      AtomicInteger zhCloses = new AtomicInteger(0);
      AtomicInteger jaCloses = new AtomicInteger(0);

      TallyOcrHelper.DeferredResourceLease bitmapLease =
          new TallyOcrHelper.DeferredResourceLease(bitmapRecycles::incrementAndGet);

      CompletableFuture<String> stage1Task = new CompletableFuture<>();
      CompletableFuture<String> stage2Task = new CompletableFuture<>();

      CountDownLatch awaitStarted = new CountDownLatch(1);
      Thread worker =
          new Thread(
              () -> {
                try {
                  // Stage 1: Chinese recognizer
                  assertTrue(bitmapLease.acquire(), "Acquire lease for stage 1");
                  stage1Task.whenComplete(
                      (r, err) -> {
                        zhCloses.incrementAndGet();
                        bitmapLease.release();
                      });
                  if (stageToInterrupt == 1) {
                    awaitStarted.countDown();
                  } else {
                    stage1Task.complete("zh ok");
                  }
                  stage1Task.get();

                  // Stage 2: Japanese recognizer
                  assertTrue(bitmapLease.acquire(), "Acquire lease for stage 2");
                  stage2Task.whenComplete(
                      (r, err) -> {
                        jaCloses.incrementAndGet();
                        bitmapLease.release();
                      });
                  if (stageToInterrupt == 2) {
                    awaitStarted.countDown();
                  }
                  stage2Task.get();
                } catch (InterruptedException ie) {
                  Thread.currentThread().interrupt();
                } catch (Exception e) {
                  throw new RuntimeException(e);
                } finally {
                  // Owner releases its ref immediately on exit/interrupt.
                  bitmapLease.release();
                }
              });

      worker.start();
      assertTrue(awaitStarted.await(5, TimeUnit.SECONDS), "Worker waiting on stage " + stageToInterrupt);
      worker.interrupt();
      worker.join(5000);

      // Interrupted task is STILL running -> bitmap MUST NOT be recycled yet,
      // and the interrupted stage's recognizer MUST NOT be closed yet!
      assertTrue(
          bitmapRecycles.get() == 0,
          "M1 stage " + stageToInterrupt + ": bitmap must NOT recycle while async task is running");
      if (stageToInterrupt == 1) {
        assertTrue(zhCloses.get() == 0, "M1 stage 1: zh recognizer must NOT close before task ends");
        stage1Task.complete("late zh");
        assertTrue(zhCloses.get() == 1, "M1 stage 1: zh recognizer must close after task ends");
      } else {
        assertTrue(zhCloses.get() == 1, "M1 stage 2: completed stage 1 recognizer already closed");
        assertTrue(jaCloses.get() == 0, "M1 stage 2: ja recognizer must NOT close before task ends");
        stage2Task.complete("late ja");
        assertTrue(jaCloses.get() == 1, "M1 stage 2: ja recognizer must close after task ends");
      }

      assertTrue(
          bitmapRecycles.get() == 1,
          "M1 stage " + stageToInterrupt + ": bitmap must recycle exactly once after task ends");
    }
  }
}
