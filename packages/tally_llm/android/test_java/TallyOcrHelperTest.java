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
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Pure-Java unit tests verifying {@link TallyOcrHelper} reading-order
 * reconstruction, trilingual script selection, downsampling math, EXIF
 * rotation mapping, and generation-guarded single-reply / detach cleanup.
 */
public final class TallyOcrHelperTest {

  private static final class RecordingOcrCallback implements TallyOcrHelper.OcrCallback {
    final List<String> events = new ArrayList<>();

    @Override
    public void onSuccess(String text, int lineCount, long elapsedMs) {
      events.add("OK:" + lineCount + ":" + text);
    }

    @Override
    public void onNoText(long elapsedMs) {
      events.add("NO_TEXT");
    }

    @Override
    public void onCancelled(long elapsedMs) {
      events.add("CANCELLED");
    }

    @Override
    public void onError(String code, String message) {
      events.add("ERROR:" + code);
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
      testInSampleSizeAndExifRotation();
      testActiveOcrJobSingleReplyAndTempCleanup(tempDir);
      testActiveOcrJobCancelDeletesTempAndRunsHook(tempDir);
      testActiveOcrJobDetachSuppressesCallbackAndDeletesTemp(tempDir);
      System.out.println("PASS: TallyOcrHelper Java tests (all 7 cases)");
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

  private static void testChineseReceiptReadingOrderAndRowClustering() {
    // Out-of-order boxes with slight vertical skew between left item and right price.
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
    assertTrue(
        expected.equals(result.text),
        "Unexpected Chinese reading order:\n" + result.text);
  }

  private static void testJapaneseReceiptScriptSelectionAndTransitCard() {
    TallyOcrHelper.ReconstructedText zh =
        new TallyOcrHelper.ReconstructedText("JR东日本\nSuica 残高 1,240円", 2);
    TallyOcrHelper.ReconstructedText ja =
        new TallyOcrHelper.ReconstructedText(
            "セブン-イレブン渋谷店\nカフェラテ ¥220\nSuica支払 ¥220\n残高 ¥1,240", 4);

    assertTrue(TallyOcrHelper.containsJapaneseKana(ja.text), "Expected Kana detection");
    assertTrue(!TallyOcrHelper.containsJapaneseKana(zh.text), "Did not expect Kana in zh text");

    TallyOcrHelper.ReconstructedText pickedJa = TallyOcrHelper.selectBestScriptResult(zh, ja);
    assertTrue(pickedJa == ja, "Japanese receipt with Kana must select Japanese recognizer output");

    TallyOcrHelper.ReconstructedText zhOnly =
        new TallyOcrHelper.ReconstructedText("星巴克\n冰美式 32.00", 2);
    TallyOcrHelper.ReconstructedText jaNoKana =
        new TallyOcrHelper.ReconstructedText("星巴克\n冰美式 32.00", 2);
    TallyOcrHelper.ReconstructedText pickedZh =
        TallyOcrHelper.selectBestScriptResult(zhOnly, jaNoKana);
    assertTrue(pickedZh == zhOnly, "Chinese/English receipt without Kana should prefer Chinese");

    TallyOcrHelper.ReconstructedText fallback =
        TallyOcrHelper.selectBestScriptResult(TallyOcrHelper.ReconstructedText.EMPTY, jaNoKana);
    assertTrue(fallback == jaNoKana, "Empty Chinese output should fall back to Japanese");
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

  private static void testInSampleSizeAndExifRotation() {
    assertTrue(TallyOcrHelper.computeInSampleSize(4032, 3024, 1600) == 2, "4032x3024 -> 2");
    assertTrue(TallyOcrHelper.computeInSampleSize(8000, 6000, 1600) == 4, "8000x6000 -> 4");
    assertTrue(TallyOcrHelper.computeInSampleSize(1200, 900, 1600) == 1, "1200x900 -> 1");
    assertTrue(TallyOcrHelper.computeInSampleSize(0, 0, 1600) == 1, "zero -> 1");

    assertTrue(TallyOcrHelper.exifOrientationToDegrees(6) == 90, "EXIF 6 -> 90");
    assertTrue(TallyOcrHelper.exifOrientationToDegrees(3) == 180, "EXIF 3 -> 180");
    assertTrue(TallyOcrHelper.exifOrientationToDegrees(8) == 270, "EXIF 8 -> 270");
    assertTrue(TallyOcrHelper.exifOrientationToDegrees(1) == 0, "EXIF 1 -> 0");
  }

  private static void testActiveOcrJobSingleReplyAndTempCleanup(File tempDir) throws Exception {
    File photo = new File(tempDir, "receipt_ok.jpg");
    Files.write(photo.toPath(), new byte[] {1, 2, 3});
    RecordingOcrCallback cb = new RecordingOcrCallback();
    AtomicLong gen = new AtomicLong(1L);
    Queue<Runnable> mainQueue = new ArrayDeque<>();
    Set<TallyOcrHelper.ActiveOcrJob> active = new HashSet<>();

    TallyOcrHelper.ActiveOcrJob job =
        new TallyOcrHelper.ActiveOcrJob(photo, gen.get(), System.nanoTime(), cb);
    active.add(job);

    job.dispatchToMain(
        TallyOcrHelper.OcrOutcome.ok("Coffee $5.00", 1, 42L),
        mainQueue::add,
        gen::get,
        () -> active.remove(job));

    assertTrue(!photo.exists(), "Temp camera file must be deleted immediately after OCR finishes");
    assertTrue(active.contains(job), "Job stays tracked until main delivery settles");

    while (!mainQueue.isEmpty()) {
      mainQueue.poll().run();
    }
    // Duplicate delivery must be ignored.
    job.deliverOnceOnMain(TallyOcrHelper.OcrOutcome.error("OCR_FAILED", "duplicate"));

    assertTrue(active.isEmpty(), "Job must be removed after main settlement");
    assertTrue(cb.events.size() == 1, "Expected exactly 1 callback, got " + cb.events);
    assertTrue(cb.events.get(0).equals("OK:1:Coffee $5.00"), "Unexpected event: " + cb.events);
  }

  private static void testActiveOcrJobCancelDeletesTempAndRunsHook(File tempDir) throws Exception {
    File photo = new File(tempDir, "receipt_cancel.jpg");
    Files.write(photo.toPath(), new byte[] {4, 5, 6});
    RecordingOcrCallback cb = new RecordingOcrCallback();
    AtomicBoolean hookCalled = new AtomicBoolean(false);

    TallyOcrHelper.ActiveOcrJob job =
        new TallyOcrHelper.ActiveOcrJob(photo, 1L, System.nanoTime(), cb);
    job.setCancelHook(() -> hookCalled.set(true));

    job.cancelAndCleanup(true, System.nanoTime());
    // Subsequent completion attempt must be dropped.
    job.deliverOnceOnMain(TallyOcrHelper.OcrOutcome.ok("Late", 1, 10L));

    assertTrue(hookCalled.get(), "Cancel hook must execute on cancel");
    assertTrue(!photo.exists(), "Temp file must be deleted on cancel");
    assertTrue(cb.events.size() == 1, "Expected 1 cancelled callback, got " + cb.events);
    assertTrue(cb.events.get(0).equals("CANCELLED"), "Unexpected event: " + cb.events);
  }

  private static void testActiveOcrJobDetachSuppressesCallbackAndDeletesTemp(File tempDir)
      throws Exception {
    File photo = new File(tempDir, "receipt_detach.jpg");
    Files.write(photo.toPath(), new byte[] {7, 8, 9});
    RecordingOcrCallback cb = new RecordingOcrCallback();
    AtomicLong gen = new AtomicLong(1L);
    Queue<Runnable> mainQueue = new ArrayDeque<>();
    Set<TallyOcrHelper.ActiveOcrJob> active = new HashSet<>();

    TallyOcrHelper.ActiveOcrJob job =
        new TallyOcrHelper.ActiveOcrJob(photo, gen.get(), System.nanoTime(), cb);
    active.add(job);

    // Background thread posts success to main queue.
    job.dispatchToMain(
        TallyOcrHelper.OcrOutcome.ok("Receipt", 1, 50L),
        mainQueue::add,
        gen::get,
        () -> active.remove(job));
    assertTrue(!photo.exists(), "Temp file deleted before main post");

    // Engine detaches BEFORE main queue executes.
    gen.incrementAndGet();
    for (TallyOcrHelper.ActiveOcrJob j : new ArrayList<>(active)) {
      j.cancelAndCleanup(false, System.nanoTime());
    }
    active.clear();

    // Queued main runnable drains against incremented generation.
    while (!mainQueue.isEmpty()) {
      mainQueue.poll().run();
    }

    assertTrue(
        cb.events.isEmpty(),
        "Detached OCR Result must NEVER be invoked after engine detach, got " + cb.events);
  }
}
