/// Pure-Dart contract core for on-device Tally transaction parsing:
/// models, account/few-shot retrieval, prompt/ChatML formatting, dynamic GBNF
/// compilation, Gates 1–4 validation, lossless form mapping, and backend
/// abstraction.
library;

export 'tally_backend.dart';
export 'tally_form_mapper.dart';
export 'tally_gbnf.dart';
export 'tally_lifecycle_controller.dart';
export 'tally_model_manager.dart';
export 'tally_model_registry.dart';
export 'tally_models.dart';
export 'tally_native_backend.dart';
export 'tally_pipeline.dart';
export 'tally_prompt.dart';
export 'tally_receipt_ocr.dart';
export 'tally_retrieval.dart';
export 'tally_runtime_providers.dart';
export 'tally_settings_section.dart';
export 'tally_smart_fill_bar.dart';
export 'tally_validator.dart';
