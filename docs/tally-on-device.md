# On-Device Smart Fill (Tally-1 0.6B)

`zhang-app` integrates the open-weights **Tally-1 0.6B** double-entry accounting parser to turn freeform text, bank/card notifications, and receipt photos into structured Zhang transaction drafts entirely on device.

## Overview & Privacy Guarantee

- **100% on-device offline inference**: All prompt assembly, constrained decoding, validation, and receipt OCR run locally on the user's phone. Transaction descriptions, receipt images, and Chart of Accounts metadata are never sent to external AI services.
- **Pinned, SHA-256-verified model artifact**:
  - Repository & revision: `Kilerd/tally-1-0.6b@v1.0.0`
  - File & quantization: `tally-1-0.6b-v1.0.0-Q4_K_M.gguf` (`Q4_K_M`)
  - Exact size: `284,642,208` bytes (`271.5 MiB`)
  - SHA-256: `8ecd780c1381a2a0c886c32f8a083efbc0b8d52860d332ae0b2d1ca9be6e6906`
- **Zero silent auto-commit**: On-device inference only prefills a **Simple** or **Advanced** transaction draft. Every entry still follows the standard server-validated submission path: `POST /api/transactions/preview` → explicit user review and confirmation → `POST /api/transactions` with an `Idempotency-Key`.
- **Zero-footprint fallback**: No model weights are bundled in the app binary and nothing is downloaded automatically. Until the user opts in under `/settings/tally`, the app operates identically with manual transaction entry. Devices without a supported 64-bit native runtime (such as 32-bit `armeabi-v7a` Android devices) degrade cleanly to manual entry via a persisted local circuit breaker.

## End-to-End Architecture

```text
  User Input (Freeform / Pasted SMS / Receipt Photo)
       │
       ├─[Receipt Photo]─► Offline OCR Channel (com.zhangaccounting.tally_llm/ocr)
       │                     • iOS: Apple Vision (downsampled <= 1600 px)
       │                     • Android: Bundled ML Kit Chinese + Japanese
       │                     └─► normalizeReceiptOcrText() -> channel: receipt_ocr
       ▼
  Pure Dart Contract Core (lib/features/tally/)
       • ChatML prompt (enable_thinking=False -> <think>\n\n</think>\n\n)
       • N-gram account recall + ledger history few-shot (minScore >= 0.45, Top-2)
       • Dynamic 12-key GBNF compiler (ActiveAccounts U {"__UNCERTAIN__", "__PROPOSE_NEW__"})
       ▼
  Native FFI Runtime Plugin (packages/tally_llm/)
       • Persistent Dart Worker Isolate -> Thin C-ABI v2 -> llama.cpp (b13718)
       • Per-ledger System Prompt KV prefix cache + cross-ledger clearKvCache()
       • Process-wide native owner-epoch handle reclaim & memory guard
       ▼
  Gates 1–4 Validator & Draft Mapper (lib/features/tally/)
       • Gate 1: Strict 12-key JSON schema, calendar date/time, sentinel rules
       • Gate 2: Source numeric anchoring (3-stage identifier/date/card masking)
       • Gate 3: Exact Decimal per-currency double-entry balance
       • Gate 4: Strict open Chart-of-Accounts whitelist
       • Maps to TallySimpleFormMapping or TallyAdvancedDraftMapping
       ▼
  Material 3 Record UI (TallySmartFillBar + Simple / Advanced Entry)
       • LedgerSessionToken isolation, one-tap Undo, sentinel review banners
       • POST /api/transactions/preview -> user confirm -> POST /api/transactions (Idempotency-Key)
```

### Layer Breakdown

1. **Pure Dart Contract Core (`lib/features/tally/`)**:
   - `tally_prompt.dart` builds a ChatML prompt split into a deterministic, KV-cacheable `systemPrefix` (sorted active accounts, optional notes, default currency) and a per-transaction `userSuffix` with `enable_thinking=False` (`<think>\n\n</think>\n\n`).
   - `tally_retrieval.dart` performs n-gram account recall and retrieves up to Top-2 similar historical transactions from the active ledger using a strict similarity threshold (`>= 0.45`) to avoid noisy few-shot injection.
   - `tally_gbnf.dart` compiles the active Chart of Accounts into a strict 12-key ordered `llama.cpp` GBNF grammar that constrains every posting account to `ActiveAccounts ∪ {"__UNCERTAIN__", "__PROPOSE_NEW__"}`.
   - `tally_validator.dart` enforces Gates 1–4 (schema & sentinel consistency, source-text numeric anchoring, exact `Decimal` per-currency balance, and open-account whitelist) before `tally_form_mapper.dart` maps the result to a Simple or Advanced draft (automatically falling back to an Advanced draft with review warnings when multi-posting splits, FX conversions, sentinels, or validation warnings occur).
2. **Thin C-ABI `llama.cpp` FFI Plugin (`packages/tally_llm/`)**:
   - Wraps pinned upstream `ggml-org/llama.cpp` tag `b13718` behind a versioned C-ABI (`ABI v2`, `native/tally_bridge.h`).
   - Runs all model loading, KV prefix warm-up, and streaming token generation inside a persistent Dart Worker Isolate (`IsolateTallyWorkerClient`) so the UI thread never blocks.
   - Tracks native engine ownership via a process-wide native owner-epoch counter so hot restarts or unexpected isolate exits reclaim native handles without leaking memory, and invokes `clearKvCache()` immediately on ledger switches.
3. **On-Demand Model Downloader (`lib/features/tally/tally_model_manager.dart`)**:
   - Downloads the pinned GGUF artifact on demand using `Dio` with HTTP `Range` resume support across three selectable sources (Hugging Face, mirror, or validated `http`/`https` custom URL) plus offline local `.gguf` file import.
   - Runs streaming SHA-256 verification in a background Isolate and persists a verified file receipt (`GGUF` magic, byte size, modification timestamp, SHA-256) so restarts validate quickly and re-hash if tampered.
   - Marks downloaded models with `NSURLIsExcludedFromBackupKey` (`URLResourceValues.isExcludedFromBackup = true`) on iOS so iCloud backup does not upload the 271.5 MiB weight file.
4. **Material 3 Smart-Fill UI (`TallySmartFillBar` & `/settings/tally`)**:
   - `TallySmartFillBar` integrates into the record screens with live streaming status, one-tap Undo to restore prior form state, and non-blocking review banners when `__UNCERTAIN__` or `__PROPOSE_NEW__` sentinels or Gate warnings appear.
   - `/settings/tally` provides a focused settings page for download/import, storage inspection, source selection, and model deletion.
   - Every inference request and mapped draft is bound to the active `LedgerSessionToken`, preventing late responses from leaking across `ServerProfile` switches.
5. **Offline Receipt OCR (`com.zhangaccounting.tally_llm/ocr`)**:
   - Captures or picks a receipt photo and runs fully offline OCR on device: **Apple Vision** on iOS and bundled **Google ML Kit Text Recognition v2 (Chinese + Japanese)** on Android.
   - `normalizeReceiptOcrText()` strips control/zero-width characters, normalizes horizontal whitespace while preserving item-and-amount line structure, and trims oversized receipts (default budget `3500` chars) by preserving both the merchant header (~45%) and totals/payment footer (~55%) before dispatching to the pipeline under `channel: receipt_ocr`.

## Apple Performance & Memory Engineering

- **Pure SwiftPM, zero CocoaPods**: `packages/tally_llm/ios/tally_llm/Package.swift` targets **iOS 15.0+** and embeds `tally_llm_native.xcframework` directly via SwiftPM. CI asserts that `ios/Podfile` does not exist. The signed App Store IPA is **35 MiB**, and Apple Vision adds **0 MB** to the binary for receipt OCR.
- **Full Metal GPU offload with precompiled shaders**: On iOS devices, `n_gpu_layers = -1` offloads all transformer layers to Metal GPU while Apple Accelerate handles host BLAS kernels. `scripts/build_ios_xcframework.sh` precompiles `default.metallib` and `ggml-tensor.metallib` into `tally_llm_native.framework`, avoiding runtime Metal shader compilation stalls on device.
- **KV cache & memory-mapped execution**: Default runtime configuration enables Flash Attention, `Q8_0` KV cache quantization (`n_ctx = 2048`, `n_batch = 512`, `n_ubatch = 256`), `use_mmap = true`, and Apple Silicon P-core thread tuning via `sysctlbyname("hw.perflevel0.physicalcpu", ...)`.
- **KV prefix pinning & parallel `warmUp`**: The deterministic per-ledger `systemPrefix` is pinned in the KV cache across consecutive transactions in the same ledger. Background `warmUp` pre-populates the prefix when entering record flows—and runs in parallel while the user captures or runs OCR on a receipt—so interactive inference only prefills the short user suffix.
- **Bounded-memory receipt OCR pipeline**: `TallyOcrChannelHandler.swift` downsamples camera and gallery images to `<= 1600 px` on the longest edge using `ImageIO` thumbnailing (falling back to iOS 15+ `UIImage.preparingThumbnail(of:)`). `OneShotCameraMediaBox` releases the full-resolution camera `UIImage` inside an `autoreleasepool` before Vision OCR starts, preventing simultaneous camera bitmap + Metal model spikes.
- **Jetsam protection & lifecycle guardrails**:
  - **450 MiB pre-load memory guard**: Native engine creation queries OS available memory first and returns `INSUFFICIENT_MEMORY` if available headroom is below `450 MiB`.
  - **Background execution & cancellation**: When backgrounded, `TallyLifecycleController` cancels active inference immediately, opens a token-keyed `UIApplication.beginBackgroundTask`, and schedules automatic model unload after **15 seconds** (plus **90-second** foreground idle unload and immediate unload on `didHaveMemoryPressure`). If iOS expires the background task early, the Swift expiration handler invokes synchronous native `tally_signal_global_cancel()` immediately so the worker exits cleanly before suspension.
  - **Increased Memory Limit entitlement**: `ios/Runner/Runner.entitlements` declares `com.apple.developer.kernel.increased-memory-limit = true` to raise the iOS Jetsam ceiling on eligible devices.

### Release & TestFlight Prerequisite (Apple Developer Portal)

> [!IMPORTANT]
> The App Store provisioning profile stored in `IOS_PROVISIONING_PROFILE_BASE64` **must** include the **Increased Memory Limit** (`com.apple.developer.kernel.increased-memory-limit = true`) capability for App ID `com.zhangaccounting.app` in Apple Developer Portal.
>
> - **Release & TestFlight builds (`UPLOAD=true`, i.e. `v*` tags and `workflow_dispatch`)**: CI fails closed if the provisioning profile does not grant boolean `true` for `com.apple.developer.kernel.increased-memory-limit`.
> - **Non-release CI builds (`push` to branches)**: If the profile has not yet been regenerated with the capability, CI emits a warning and temporarily strips the key from `ios/Runner/Runner.entitlements` so archive verification can still complete.

## Android Packaging & Compliance Notes

- **NDK 28.2 & `arm64-v8a` baseline**: `packages/tally_llm/android/build.gradle` compiles `libtally_llm.so` with NDK 28.2 for `arm64-v8a` using `GGML_NATIVE=OFF` and `-DGGML_CPU_ARM_ARCH=armv8-a` for broad ARMv8.0+ SoC compatibility (32-bit `armeabi-v7a` is intentionally omitted and degrades gracefully in Dart).
- **Fail-closed 16 KB page-size compliance**: Native libraries link with `-Wl,-z,max-page-size=16384`, `-Wl,-z,common-page-size=16384`, and `-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON`. On every build, CI runs `packages/tally_llm/scripts/check_android_16kb.py` across **all** packaged 64-bit ABIs (`arm64-v8a`, `x86_64`) in both the APK and AAB to enforce 16 KB ELF `LOAD` segment alignment and `GNU_RELRO` tail-page safety, followed by `zipalign -c -P 16 -v 4` on the APK.
- **Bundled offline ML Kit OCR & Play Console Data Safety**: `com.google.mlkit:text-recognition-chinese:16.0.1` and `com.google.mlkit:text-recognition-japanese:16.0.1` bundle offline CJK + Latin OCR models directly in the app (~15 MB AAB delta; total release AAB **81 MiB**). Receipt images and recognized text never leave the device. When updating Google Play Console's Data Safety form, note that while `zhang-app` itself transmits zero receipt or OCR data, Google ML Kit SDKs publish standard Play Data Safety guidance regarding optional SDK operational diagnostics/telemetry—review Google's ML Kit Play Data Safety documentation during store submissions.

## Measured Evaluation & Benchmark Summary

All numbers below were measured on the real `Tally-1 0.6B Q4_K_M` GGUF artifact (`284,642,208` bytes, SHA-256 verified) running through `NativeTallyBackend` and `libtally_llm.so` (`llama.cpp b13718`, `n_ctx = 2048`, `kvCacheQ8 = true`, `flashAttn = true`, `useMmap = true`) on a Linux `x86_64` AVX2 4-vCPU environment.

### 1. 100-Item Stratified `OpenLedger-Bench v1` Blind Evaluation (`seed=20261227`)

| Metric | Result | Notes |
|---|---|---|
| JSON validity | **100 / 100 (100.0%)** | 0 crashes, 0 UTF-8 errors |
| Gates 1–4 combined validity | **100 / 100 (100.0%)** | Each of Gates 1–4: 100/100 |
| Invalid (non-open) accounts | **0 / 215 postings (0.00%)** | 0/100 samples |
| Top-1 accuracy (overall) | **81.0%** (81/100) | Reference `llama-server`: 86.0% |
| Top-1 accuracy (matched `source_account`, N = 94) | **84.0%** (79/94) | Reference `llama-server`: 85.1% (80/94) |
| Safe draft mapping | **100 / 100** | 75 Simple / 25 Advanced |

*Known non-blocking follow-up*: 4 of the 6 Top-1 differences versus the `llama-server` reference stem from `resolveTallySourceAccount` substring heuristics overriding the funding account on currency-leaf names (e.g., matching a currency word in SMS text to a cash account) or internal-transfer target cards. Refining currency-leaf weighting in `resolveTallySourceAccount` is tracked as a follow-up improvement.

Breakdown by language and channel:

| Slice | Bucket | N | Gates 1–4 Valid | Top-1 | Invalid Accounts |
|---|---|---:|---:|---:|---:|
| Language | `zh` | 31 | 31/31 (100%) | 26/31 (83.9%) | 0 |
| Language | `ja` | 36 | 36/36 (100%) | 31/36 (86.1%) | 0 |
| Language | `en` | 33 | 33/33 (100%) | 24/33 (72.7%) | 0 |
| Channel | `freeform` | 32 | 32/32 (100%) | 29/32 (90.6%) | 0 |
| Channel | `receipt_ocr` | 20 | 20/20 (100%) | 18/20 (90.0%) | 0 |
| Channel | `email_sms` | 23 | 23/23 (100%) | 17/23 (73.9%) | 0 |
| Channel | `bank_feed` | 25 | 25/25 (100%) | 17/25 (68.0%) | 0 |

### 2. 20-Item Dirty Receipt OCR Stress Subset (`zh` / `ja` / `en`)

Evaluated through `normalizeReceiptOcrText` and `channel: receipt_ocr` (`zh: 6`, `ja: 7`, `en: 7`):

- **JSON validity**: **20 / 20 (100.0%)**
- **Invalid (non-open) accounts**: **0 / 47 postings (0.00%)**
- **Gates 1–4**: G1 / G3 / G4 **20/20**, G2 **19/20 (95.0%)** — the single Gate 2 rejection caught an unanchored arithmetic split (`UNANCHORED_AMOUNT`) and safely downgraded the entry to an Advanced draft with review warnings.
- **Top-1 accuracy**: **15 / 20 (75.0%)**, matching the reference `dirty_ocr_371` baseline (**15/20, 75.0%**).
- **Additional real receipt samples** (1 SROIE, 1 Invoice, 1 CORD): **3 / 3** passed JSON and all 4 gates (`0/6` invalid accounts, `3/3` safe Simple draft mappings).

### 3. 30-Consecutive-Run Stability & KV Prefix Cache Benchmark

Measured on a 50-account ledger on Linux `x86_64` AVX2 (4 vCPU):

| Metric | Measured Value |
|---|---|
| `warmUp` hit behavior | `cacheHit: false -> true` (`1290.6 ms -> 0.0 ms`) |
| KV prefix cache hit rate | **30 / 30** (`696` cached prefix tokens) |
| Wall-clock TTFT (cold → warm median) | **`1374.3 ms -> 152.7 ms`** (**`9.00×`** median speedup; mean `174.7 ms`, `7.87×`) |
| Median decode throughput | **`44.90 tok/s`** (`44.16–46.12 tok/s`) |
| `VmRSS` drift across 30 runs | **`+1.97 MiB`** (`823.45 -> 825.42 MiB`, peak `VmHWM 842.96 MiB`) |
| Mid-stream `cancel()` latency | **`331.7 ms`** (clean abort & immediate recovery on next run) |
| Cross-ledger `clearKvCache()` | **0** stale-ledger account leaks on switch to an independent 12-account ledger |
| Post-`unload()` / `dispose()` memory | `VmRSS` **`214.05 MiB`**, `tally_active_engine_count = 0` |

### 4. Automated Regression Suites

- **Golden contract snapshots**: **20 / 20** byte-aligned (`21/21` checks in `test/features/tally/tally_golden_snapshot_test.dart`)
- **Flutter & Dart tests**: **813 / 813** (`795` app tests + `18` `packages/tally_llm` tests)
- **Android Java helper tests**: **19 / 19** (`TallyFileCopyHelperTest` + `TallyOcrHelperTest`)
- **Python build, entitlement, & 16 KB ELF checker tests**: **10 / 10** (`packages/tally_llm/scripts/test_scripts.py`)

## Physical Device Verification Checklist

Because the benchmark suite above runs on Linux `x86_64` CPU runners, final mobile performance and hardware-specific checks should be verified on physical devices before shipping a release:

### iPhone (Apple Silicon / Metal)
- [ ] **Hot TTFT**: `< 200 ms` on repeated entries within the same ledger (Metal GPU + pinned KV prefix).
- [ ] **End-to-end latency**: `< 2.0 s` for typical freeform and receipt entries.
- [ ] **Peak memory footprint**: `< 750 MiB` (`phys_footprint` in Xcode Instruments / Allocations) during generation and receipt OCR.
- [ ] **Background unload**: `< 220 MiB` memory footprint 20 seconds after switching the app to background (verifying the 15 s unload timer + `beginBackgroundTask`).
- [ ] **Offline receipt OCR**: Camera capture and photo library import accurately extract and prefill `zh`, `ja`, and `en` receipts with Airplane Mode enabled.
- [ ] **TestFlight entitlement**: Signed archive includes `com.apple.developer.kernel.increased-memory-limit = true` when built with the updated App Store provisioning profile.

### Android (`arm64-v8a`)
- [ ] **End-to-end latency**: `< 3.5 s` on mid-range `arm64-v8a` hardware.
- [ ] **16 KB page-size device boot & inference**: Clean launch, model load, and inference on a 16 KB page-size Android device or emulator.
- [ ] **Offline receipt OCR**: Camera and gallery OCR succeed for `zh`, `ja`, and `en` receipts with Airplane Mode enabled.
- [ ] **32-bit fallback**: `armeabi-v7a` devices keep manual transaction entry functional with no crash on startup or record screens.
