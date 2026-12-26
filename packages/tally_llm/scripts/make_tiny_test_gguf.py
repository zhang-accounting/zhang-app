#!/usr/bin/env python3
"""Generates a minimal valid 1-layer llama-architecture GGUF model (~120 KB)
for host CI verification of llama.cpp loading, KV prefix caching, GBNF
grammar-constrained decoding, streaming callbacks, and atomic cancellation.

Uses the gguf Python library bundled inside the pinned llama.cpp source tree.
"""

from __future__ import annotations

import os
import sys


def main() -> int:
    if len(sys.argv) != 3:
        print(
            f"Usage: {sys.argv[0]} <llama_cpp_source_dir> <output_gguf_path>",
            file=sys.stderr,
        )
        return 2

    llama_dir = os.path.abspath(sys.argv[1])
    out_path = os.path.abspath(sys.argv[2])
    gguf_py = os.path.join(llama_dir, "gguf-py")
    if not os.path.isdir(gguf_py):
        print(f"Error: gguf-py not found under {llama_dir}", file=sys.stderr)
        return 1

    sys.path.insert(0, gguf_py)
    import numpy as np  # noqa: PLC0415
    import gguf  # noqa: PLC0415

    # Small deterministic ASCII vocabulary covering BOS/EOS + printable ASCII
    # characters needed for JSON & GBNF tests (`{`, `}`, `"`, `:`, `1`, `a`, ...).
    # SentencePiece encodes ASCII space as U+2581 (▁).
    tokens: list[str] = ["<unk>", "<s>", "</s>", "\u2581"]
    token_types: list[int] = [
        gguf.TokenType.UNKNOWN,
        gguf.TokenType.CONTROL,
        gguf.TokenType.CONTROL,
        gguf.TokenType.NORMAL,
    ]
    for cp in range(33, 127):
        tokens.append(chr(cp))
        token_types.append(gguf.TokenType.NORMAL)
    tokens.append("\n")
    token_types.append(gguf.TokenType.NORMAL)

    vocab_size = len(tokens)
    # head_dim = n_embd / n_head = 256 / 2 = 128 (matches Qwen3 / Tally-1 0.6B)
    # so CPU Flash Attention + GGML_TYPE_Q8_0 KV cache are exercised identically.
    n_embd = 256
    n_ff = 256
    n_head = 2
    n_head_kv = 2
    n_ctx = 128

    writer = gguf.GGUFWriter(out_path, arch="llama")
    writer.add_name("tally-ci-tiny-test")
    writer.add_context_length(n_ctx)
    writer.add_embedding_length(n_embd)
    writer.add_block_count(1)
    writer.add_feed_forward_length(n_ff)
    writer.add_head_count(n_head)
    writer.add_head_count_kv(n_head_kv)
    writer.add_layer_norm_rms_eps(1e-5)
    writer.add_rope_freq_base(10000.0)
    writer.add_file_type(gguf.LlamaFileType.ALL_F32)

    writer.add_tokenizer_model("llama")
    writer.add_token_list(tokens)
    writer.add_token_scores([0.0] * vocab_size)
    writer.add_token_types(token_types)
    writer.add_bos_token_id(1)
    writer.add_eos_token_id(2)
    writer.add_unk_token_id(0)
    writer.add_add_bos_token(True)
    writer.add_add_eos_token(False)
    writer.add_bool("tokenizer.ggml.add_space_prefix", False)

    rng = np.random.default_rng(42)

    def mat(rows: int, cols: int) -> np.ndarray:
        return (rng.standard_normal((rows, cols)) * 0.02).astype(np.float32)

    def ones(n: int) -> np.ndarray:
        return np.ones((n,), dtype=np.float32)

    writer.add_tensor("token_embd.weight", mat(vocab_size, n_embd))
    writer.add_tensor("output_norm.weight", ones(n_embd))
    writer.add_tensor("output.weight", mat(vocab_size, n_embd))

    writer.add_tensor("blk.0.attn_norm.weight", ones(n_embd))
    writer.add_tensor("blk.0.attn_q.weight", mat(n_embd, n_embd))
    writer.add_tensor("blk.0.attn_k.weight", mat(n_embd, n_embd))
    writer.add_tensor("blk.0.attn_v.weight", mat(n_embd, n_embd))
    writer.add_tensor("blk.0.attn_output.weight", mat(n_embd, n_embd))
    writer.add_tensor("blk.0.ffn_norm.weight", ones(n_embd))
    writer.add_tensor("blk.0.ffn_gate.weight", mat(n_ff, n_embd))
    writer.add_tensor("blk.0.ffn_up.weight", mat(n_ff, n_embd))
    writer.add_tensor("blk.0.ffn_down.weight", mat(n_embd, n_ff))

    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    writer.write_header_to_file()
    writer.write_kv_data_to_file()
    writer.write_tensors_to_file()
    writer.close()

    size_kb = os.path.getsize(out_path) / 1024.0
    print(f"Generated tiny test GGUF: {out_path} ({size_kb:.1f} KiB, vocab={vocab_size})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
