/// Default character budget for normalized receipt OCR text so prompts remain
/// comfortably inside the `n_ctx = 2048` on-device context window even when
/// paired with `ACTIVE_ACCOUNTS` and few-shot examples.
const int tallyDefaultReceiptOcrMaxChars = 3500;

/// User-selected capture source in the offline receipt OCR sheet.
enum TallyReceiptScanSource { camera, gallery }

// Control characters (excluding `\n` and `\t`), zero-width joiners/spaces, BOM,
// and soft hyphen that occasionally appear in OCR output.
final RegExp _ocrNoiseControlRe = RegExp(
  r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F\u200B-\u200F\u202A-\u202E\u2060\uFEFF\u00AD]',
);

// Horizontal whitespace runs (ASCII spaces, tabs, NBSP, full-width ideographic
// spaces) collapsed to a single ASCII space within each line.
final RegExp _horizontalWhitespaceRe = RegExp(
  r'[ \t\u00A0\u1680\u2000-\u200A\u202F\u205F\u3000]+',
);

const String _truncationMarker = '\n...\n';

/// Normalizes raw offline OCR output into clean, line-preserved receipt text
/// ready for `TallyChannel.receiptOcr` and Gate 2 multi-line identifier masking.
///
/// Behavior:
/// - Normalizes `\r\n` and `\r` line endings to `\n`.
/// - Removes invisible control / zero-width noise characters.
/// - Collapses redundant horizontal whitespace (tabs, full-width spaces,
///   repeated spaces) within each line to a single space while preserving
///   "item name amount" same-line structure.
/// - Trims leading/trailing whitespace on every line and drops empty /
///   whitespace-only lines.
/// - Safely truncates outputs exceeding [maxChars] to stay within the
///   `n_ctx = 2048` budget: for multi-line receipts, preserves both the top
///   merchant header (~45%) and bottom totals/payment footer (~55%) separated
///   by `\n...\n`, never splitting UTF-16 surrogate pairs.
String normalizeReceiptOcrText(
  String raw, {
  int maxChars = tallyDefaultReceiptOcrMaxChars,
}) {
  if (raw.isEmpty || maxChars <= 0) return '';

  final unified = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final rawLines = unified.split('\n');
  final cleanedLines = <String>[];

  for (final rawLine in rawLines) {
    final withoutControls = rawLine.replaceAll(_ocrNoiseControlRe, '');
    final collapsed = withoutControls
        .replaceAll(_horizontalWhitespaceRe, ' ')
        .trim();
    if (collapsed.isNotEmpty) {
      cleanedLines.add(collapsed);
    }
  }

  if (cleanedLines.isEmpty) return '';

  final joined = cleanedLines.join('\n');
  if (joined.length <= maxChars) return joined;

  return _truncatePreservingHeaderAndFooter(
    cleanedLines,
    joined: joined,
    maxChars: maxChars,
  );
}

String _truncatePreservingHeaderAndFooter(
  List<String> lines, {
  required String joined,
  required int maxChars,
}) {
  // Too small to fit marker + both ends; fall back to clean head truncation.
  if (lines.length < 3 || maxChars <= _truncationMarker.length + 8) {
    return _truncateByCodeUnitsSafe(joined, maxChars);
  }

  final contentBudget = maxChars - _truncationMarker.length;
  final headBudget = (contentBudget * 0.45).floor();
  final tailBudget = contentBudget - headBudget;

  final headLines = <String>[];
  var headLen = 0;
  var headIdx = 0;
  while (headIdx < lines.length) {
    final line = lines[headIdx];
    final added = headLines.isEmpty ? line.length : line.length + 1;
    if (headLen + added > headBudget) break;
    headLines.add(line);
    headLen += added;
    headIdx++;
  }

  final tailLines = <String>[];
  var tailLen = 0;
  var tailIdx = lines.length - 1;
  while (tailIdx >= headIdx) {
    final line = lines[tailIdx];
    final added = tailLines.isEmpty ? line.length : line.length + 1;
    if (tailLen + added > tailBudget) break;
    tailLines.add(line);
    tailLen += added;
    tailIdx--;
  }

  // If either side could not fit even a single whole line (e.g. giant single
  // line), fall back to surrogate-safe head + tail slice.
  if (headLines.isEmpty || tailLines.isEmpty) {
    final headPart = _truncateByCodeUnitsSafe(joined, headBudget);
    final tailPart = _truncateTailByCodeUnitsSafe(joined, tailBudget);
    final combined = '$headPart$_truncationMarker$tailPart';
    return combined.length <= maxChars
        ? combined
        : _truncateByCodeUnitsSafe(combined, maxChars);
  }

  // Use any remaining budget to include additional footer lines (where receipt
  // totals, tax, and payment method appear) before stopping.
  var remaining = contentBudget - headLen - tailLen;
  while (tailIdx >= headIdx && remaining > 0) {
    final line = lines[tailIdx];
    final added = line.length + 1;
    if (added > remaining) break;
    tailLines.add(line);
    tailLen += added;
    remaining -= added;
    tailIdx--;
  }

  final orderedTail = tailLines.reversed.toList(growable: false);
  final result =
      '${headLines.join('\n')}$_truncationMarker${orderedTail.join('\n')}';
  return result.length <= maxChars
      ? result
      : _truncateByCodeUnitsSafe(result, maxChars);
}

/// Truncates [text] from the start to at most [maxCodeUnits] UTF-16 code units
/// without splitting surrogate pairs.
String _truncateByCodeUnitsSafe(String text, int maxCodeUnits) {
  if (maxCodeUnits <= 0) return '';
  if (text.length <= maxCodeUnits) return text;

  final buf = StringBuffer();
  var used = 0;
  for (final rune in text.runes) {
    final units = rune > 0xFFFF ? 2 : 1;
    if (used + units > maxCodeUnits) break;
    buf.writeCharCode(rune);
    used += units;
  }
  return buf.toString().trimRight();
}

/// Truncates [text] from the end to at most [maxCodeUnits] UTF-16 code units
/// without splitting surrogate pairs.
String _truncateTailByCodeUnitsSafe(String text, int maxCodeUnits) {
  if (maxCodeUnits <= 0) return '';
  if (text.length <= maxCodeUnits) return text;

  final runes = text.runes.toList(growable: false);
  final picked = <int>[];
  var used = 0;
  for (var i = runes.length - 1; i >= 0; i--) {
    final rune = runes[i];
    final units = rune > 0xFFFF ? 2 : 1;
    if (used + units > maxCodeUnits) break;
    picked.add(rune);
    used += units;
  }
  return String.fromCharCodes(picked.reversed).trimLeft();
}
