#ifndef TALLY_UTF8_H
#define TALLY_UTF8_H

#include <cstddef>
#include <cstdint>
#include <string>

namespace tally_utf8 {

// Strict RFC 3629 Unicode scalar validation for streaming BPE byte buffers.
//
// Moves all complete valid UTF-8 scalar sequences from `pending` into
// `flushed`, leaving only a valid incomplete trailing prefix (1..3 bytes) in
// `pending` for the next token piece.
//
// Rejects and replaces with U+FFFD (\xEF\xBF\xBD):
// - Overlong 2/3/4-byte encodings (0xC0..0xC1, 0xE0 0x80..0x9F, 0xF0 0x80..0x8F)
// - UTF-16 surrogates U+D800..U+DFFF (0xED 0xA0..0xBF)
// - Code points > U+10FFFF (0xF4 0x90..0xBF, 0xF5..0xFF)
// - Lone continuation bytes (0x80..0xBF) and embedded NUL (0x00)
//
// When `is_final` is true, any remaining truncated tail bytes are also
// replaced with U+FFFD so the final output is guaranteed valid UTF-8.
inline void flush_streaming_utf8(std::string& pending,
                                 std::string& flushed,
                                 bool is_final = false) {
  flushed.clear();
  static constexpr const char kReplacement[] = "\xEF\xBF\xBD";

  size_t i = 0;
  const size_t n = pending.size();
  while (i < n) {
    const uint8_t b0 = static_cast<uint8_t>(pending[i]);

    // 1-byte ASCII (disallow embedded NUL so C/Dart boundaries never truncate).
    if (b0 >= 0x01U && b0 <= 0x7FU) {
      flushed.push_back(static_cast<char>(b0));
      ++i;
      continue;
    }

    size_t seq_len = 0;
    uint8_t b1_min = 0x80U;
    uint8_t b1_max = 0xBFU;

    if (b0 >= 0xC2U && b0 <= 0xDFU) {
      seq_len = 2;
    } else if (b0 == 0xE0U) {
      seq_len = 3;
      b1_min = 0xA0U;  // Disallow overlong 3-byte sequences.
    } else if ((b0 >= 0xE1U && b0 <= 0xECU) || (b0 >= 0xEEU && b0 <= 0xEFU)) {
      seq_len = 3;
    } else if (b0 == 0xEDU) {
      seq_len = 3;
      b1_max = 0x9FU;  // Disallow UTF-16 surrogate range U+D800..U+DFFF.
    } else if (b0 == 0xF0U) {
      seq_len = 4;
      b1_min = 0x90U;  // Disallow overlong 4-byte sequences.
    } else if (b0 >= 0xF1U && b0 <= 0xF3U) {
      seq_len = 4;
    } else if (b0 == 0xF4U) {
      seq_len = 4;
      b1_max = 0x8FU;  // Disallow scalars > U+10FFFF.
    } else {
      flushed.append(kReplacement, 3);
      ++i;
      continue;
    }

    // Validate all bytes currently available in the sequence.
    const size_t avail = n - i;
    bool prefix_valid = true;
    if (avail >= 2) {
      const uint8_t b1 = static_cast<uint8_t>(pending[i + 1]);
      if (b1 < b1_min || b1 > b1_max) {
        prefix_valid = false;
      }
    }
    if (prefix_valid && avail >= 3 && seq_len >= 3) {
      const uint8_t b2 = static_cast<uint8_t>(pending[i + 2]);
      if (b2 < 0x80U || b2 > 0xBFU) {
        prefix_valid = false;
      }
    }
    if (prefix_valid && avail >= 4 && seq_len == 4) {
      const uint8_t b3 = static_cast<uint8_t>(pending[i + 3]);
      if (b3 < 0x80U || b3 > 0xBFU) {
        prefix_valid = false;
      }
    }

    if (!prefix_valid) {
      // Maximal subpart replacement: emit U+FFFD and re-sync from next byte.
      flushed.append(kReplacement, 3);
      ++i;
      continue;
    }

    if (avail < seq_len) {
      if (is_final) {
        // Truncated valid prefix at end-of-stream: emit a single U+FFFD.
        flushed.append(kReplacement, 3);
        i = n;
      }
      break;
    }

    flushed.append(pending, i, seq_len);
    i += seq_len;
  }

  if (i > 0) {
    pending.erase(0, i);
  }
}

// Pure-C, never-throwing UTF-8-safe prefix copy for diagnostic messages.
// Copies complete valid RFC 3629 UTF-8 scalar sequences from `src` up to at
// most `max_bytes` bytes (and strictly < `out_cap`) so multibyte characters
// (e.g. CJK paths) are NEVER sliced mid-codepoint. Any invalid byte in `src`
// is replaced with '?' (1 byte). Always NUL-terminates `out` when out_cap > 0.
inline size_t sanitize_utf8_prefix(const char* src,
                                   size_t max_bytes,
                                   char* out,
                                   size_t out_cap) noexcept {
  if (out == nullptr || out_cap == 0) return 0;
  if (src == nullptr) {
    out[0] = '\0';
    return 0;
  }
  const size_t limit = (max_bytes < out_cap - 1) ? max_bytes : (out_cap - 1);
  size_t i = 0;
  size_t w = 0;

  while (src[i] != '\0' && w < limit) {
    const uint8_t b0 = static_cast<uint8_t>(src[i]);

    if (b0 >= 0x01U && b0 <= 0x7FU) {
      out[w++] = static_cast<char>(b0);
      ++i;
      continue;
    }

    size_t seq_len = 0;
    uint8_t b1_min = 0x80U;
    uint8_t b1_max = 0xBFU;
    if (b0 >= 0xC2U && b0 <= 0xDFU) {
      seq_len = 2;
    } else if (b0 == 0xE0U) {
      seq_len = 3;
      b1_min = 0xA0U;
    } else if ((b0 >= 0xE1U && b0 <= 0xECU) || (b0 >= 0xEEU && b0 <= 0xEFU)) {
      seq_len = 3;
    } else if (b0 == 0xEDU) {
      seq_len = 3;
      b1_max = 0x9FU;
    } else if (b0 == 0xF0U) {
      seq_len = 4;
      b1_min = 0x90U;
    } else if (b0 >= 0xF1U && b0 <= 0xF3U) {
      seq_len = 4;
    } else if (b0 == 0xF4U) {
      seq_len = 4;
      b1_max = 0x8FU;
    } else {
      out[w++] = '?';
      ++i;
      continue;
    }

    bool valid = true;
    for (size_t k = 1; k < seq_len; ++k) {
      const uint8_t bk = static_cast<uint8_t>(src[i + k]);
      if (bk == 0) {
        valid = false;
        break;
      }
      if (k == 1) {
        if (bk < b1_min || bk > b1_max) {
          valid = false;
          break;
        }
      } else {
        if (bk < 0x80U || bk > 0xBFU) {
          valid = false;
          break;
        }
      }
    }

    if (!valid) {
      out[w++] = '?';
      ++i;
      continue;
    }

    // Stop cleanly before any complete multibyte scalar that would exceed limit.
    if (w + seq_len > limit) {
      break;
    }

    for (size_t k = 0; k < seq_len; ++k) {
      out[w++] = src[i + k];
    }
    i += seq_len;
  }

  out[w] = '\0';
  return w;
}

}  // namespace tally_utf8

#endif  // TALLY_UTF8_H
