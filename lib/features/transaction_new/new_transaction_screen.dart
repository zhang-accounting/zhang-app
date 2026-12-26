import 'dart:async';
import 'dart:math';

import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:tally_llm/tally_llm.dart';

import '../../core/category_icons.dart';
import '../../core/theme/app_colors.dart';
import '../../core/utils/dates.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/error_view.dart';
import '../../data/models/account.dart';
import '../../data/models/commodity.dart';
import '../../data/models/json_utils.dart';
import '../../data/models/transaction_preview.dart';
import '../../data/models/transaction_request.dart';
import '../../data/profiles/ledger_session_token.dart';
import '../../data/profiles/profile_providers.dart';
import '../../data/profiles/server_profile.dart';
import '../../data/repositories/journal_repository.dart';
import '../../data/repositories/ledger_data_providers.dart';
import '../../data/repositories/ledger_revision.dart';
import '../../l10n/l10n.dart';
import '../../router.dart';
import '../account_picker/account_picker_data.dart';
import '../account_picker/account_picker_sheet.dart';
import '../tally/tally_backend.dart';
import '../tally/tally_form_mapper.dart';
import '../tally/tally_model_manager.dart';
import '../tally/tally_models.dart';
import '../tally/tally_native_backend.dart';
import '../tally/tally_pipeline.dart';
import '../tally/tally_prompt.dart';
import '../tally/tally_receipt_ocr.dart';
import '../tally/tally_retrieval.dart';
import '../tally/tally_runtime_providers.dart';
import '../tally/tally_settings_section.dart';
import '../tally/tally_smart_fill_bar.dart';
import '../tally/tally_validator.dart';
import 'advanced_draft.dart';
import 'advanced_entry_screen.dart';
import 'amount_expression.dart';
import 'category_tree.dart';
import 'create_intent.dart';
import 'entry_form.dart';
import 'entry_mode.dart';
import 'payee_autofill.dart';
import 'record_prefs.dart';
import 'transaction_builder.dart';
import 'transaction_edit.dart';
import 'transaction_history.dart';
import 'widgets/amount_keypad.dart';
import 'widgets/category_grid.dart';
import 'widgets/edit_dialogs.dart';
import 'widgets/save_error_banner.dart';
import 'widgets/saved_snack_bar.dart';
import 'widgets/suggestion_chips.dart';
import 'widgets/tags_sheet.dart';

/// `/transactions/new` – "记一笔" (docs/design-research.md S03): mode
/// segments, category grid + sub-category chips (or transfer accounts),
/// date / funding / tags chips, payee + narration with completion, and the
/// calculator keypad. Opened full-screen from the shell's centre FAB;
/// `?mode=income|transfer` preselects a mode. The "Advanced" segment opens
/// the multi-posting editor with what was entered so far.
///
/// With [prefill] it edits (`PUT`) or copies a two-posting transaction
/// (S08): fields the form does not show are kept ([overlaySimpleEntry]);
/// an edit keeps its mode. Pops with [EntrySaved] once saved.
class NewTransactionScreen extends ConsumerStatefulWidget {
  const NewTransactionScreen({
    super.key,
    this.initialMode = EntryMode.expense,
    this.prefill,
    this.sessionToken,
  });

  final EntryMode initialMode;
  final EntryPrefill? prefill;
  final LedgerSessionToken? sessionToken;

  @override
  ConsumerState<NewTransactionScreen> createState() => _NewTransactionScreenState();
}

/// Everything derived from the form + server data in one build.
class _Resolved {
  const _Resolved({
    required this.draft,
    required this.issues,
    required this.tree,
    required this.openAccounts,
    required this.commodity,
    required this.precision,
    required this.commodities,
    required this.index,
  });

  final EntryDraft draft;
  final List<EntryIssue> issues;
  final CategoryTree? tree;
  final Map<String, Account> openAccounts;
  final String? commodity;
  final int precision;
  final Map<String, Commodity> commodities;
  final SuggestionIndex index;

  bool isOpen(String account) => openAccounts.containsKey(account);

  String label(String account) => accountLabel(account, alias: openAccounts[account]?.alias);

  String format(Decimal value, [String? code]) {
    final c = code ?? commodity;
    if (c == null) return formatDecimal(value, precision: precision);
    return commodities[c]?.format(value) ?? formatMoney(value, c, precision: precision);
  }
}

class _NewTransactionScreenState extends ConsumerState<NewTransactionScreen> {
  late EntryForm _form = switch (widget.prefill) {
    final p? => EntryForm.prefilled(p.fit, date: p.datetime, tags: p.tags),
    null => EntryForm(mode: widget.initialMode),
  };
  late final _payee = TextEditingController(text: widget.prefill?.payee);
  late final _narration = TextEditingController(text: widget.prefill?.narration);

  /// Prefilled category account still to place in the grid once loaded.
  late String? _placeCategory = widget.prefill?.fit.category;

  /// Kept fields of an edit / copy ([EntryPrefill.base]); dropped after a
  /// copy was saved with "save and add another".
  late CreateTransactionRequest? _base = widget.prefill?.base;

  /// A prefilled form was changed (asks before discarding).
  bool _touched = false;

  /// The save under way, with the `Idempotency-Key` of all its attempts
  /// (a new one after "save and add another").
  CreateIntent _intent = CreateIntent();

  /// The ledger session this screen was opened against. Revoked synchronously
  /// by `LedgerSessionHost` on profile switch so drafts can never be parsed,
  /// previewed, or submitted to another ledger. When [widget.prefill] carries
  /// edit/copy data without a source token, bind an immediately revoked token
  /// so unauthenticated cross-session data can never render or submit.
  late final LedgerSessionToken _boundSessionToken = widget.prefill != null
      ? (widget.prefill!.sessionToken ?? (LedgerSessionToken()..revoke()))
      : (widget.sessionToken ?? ref.read(ledgerSessionTokenProvider));
  late final ServerProfile? _boundProfile =
      _boundSessionToken.profile ?? ref.read(activeProfileProvider);
  bool _sessionInvalidated = false;
  bool _closingForSessionChange = false;

  /// Synchronous mutual exclusion between manual/auto navigation to
  /// `AdvancedEntryScreen` and saving so `CreateIntent` is never consumed
  /// twice and two editors can never stack.
  bool _openingAdvanced = false;

  /// Monotonic draft revision incremented on every manual edit, smart-fill
  /// prefill, undo, or reset. Save / Save & add another buttons bind to the
  /// exact revision rendered on screen so a late prefill between press and
  /// release can never submit a mixed draft.
  int _draftRevision = 0;

  final _payeeFocus = FocusNode();
  final _narrationFocus = FocusNode();
  bool _submitting = false;

  /// The requote question is open.
  bool _asking = false;
  Object? _error;
  int _savedCount = 0;
  PayeeAutofill? _hint;
  bool _allowPop = false;
  _Resolved? _resolved;

  (List<Account>, AccountType)? _treeKey;
  CategoryTree? _treeCache;

  // On-device Tally smart fill & offline receipt OCR state.
  final _smartFillController = TextEditingController();
  final _smartFillFocus = FocusNode();
  TallyChannel _typedSmartFillChannel = TallyChannel.freeform;
  TallyChannel _activeInferenceChannel = TallyChannel.freeform;
  bool _scanningReceipt = false;
  bool _inferring = false;
  bool _receivedTokens = false;
  int _activeWarmUpCount = 0;
  final Map<String, Future<void>> _inFlightWarmUps = <String, Future<void>>{};
  int _parseRunId = 0;
  String? _lastWarmedPrefixHash;
  ({String rawText, TallyChannel channel})? _failedRetryPayload;
  TallyInferenceBackend? _activeBackend;
  TallyReceiptOcrBridge? _activeOcrBridge;
  TallySmartFillErrorKind? _smartFillError;
  _TallyUndoSnapshot? _undoSnapshot;
  Set<TallyFilledField> _highlightedFields = <TallyFilledField>{};
  int _prefillChangedCount = 0;
  TallySentinelNotice? _sentinelNotice;
  bool _hasNumericAnchorWarning = false;

  bool get _smartFillBusy => _scanningReceipt || _inferring;

  @override
  void initState() {
    super.initState();
    _payeeFocus.addListener(_onFocusChange);
    _narrationFocus.addListener(_onFocusChange);
  }

  void _onFocusChange() => setState(() {});

  @override
  void dispose() {
    _invalidateInFlightSmartFill(resetUiState: false);
    _smartFillController.dispose();
    _smartFillFocus.dispose();
    _payee.dispose();
    _narration.dispose();
    _payeeFocus.dispose();
    _narrationFocus.dispose();
    super.dispose();
  }

  bool get _isBoundSession =>
      !_sessionInvalidated &&
      _boundSessionToken.isActive &&
      ref.read(ledgerSessionTokenProvider) == _boundSessionToken &&
      ref.read(activeProfileProvider) == _boundProfile;

  void _invalidateInFlightSmartFill({bool resetUiState = true}) {
    _parseRunId++;
    final hadOcr = _scanningReceipt;
    final hadActive = _activeWarmUpCount > 0 || _inferring;
    if (resetUiState) {
      _scanningReceipt = false;
      _inferring = false;
      _receivedTokens = false;
    }
    if (hadOcr) {
      final ocrBridge = _activeOcrBridge;
      if (ocrBridge != null) {
        unawaited(ocrBridge.cancelActiveScan().catchError((Object _) {}));
      }
    }
    if (hadActive) {
      final backend = _activeBackend;
      if (backend != null) {
        unawaited(backend.cancel().catchError((Object _) {}));
      }
    }
  }

  /// Advances [_draftRevision] on manual user edits / undo / suggestions and
  /// cancels any in-flight smart-fill OCR or parse so a late completion can
  /// never silently overwrite manual input.
  void _markDraftMutated() {
    _draftRevision++;
    if (_smartFillBusy) {
      _invalidateInFlightSmartFill(resetUiState: true);
    }
  }

  void _handleLedgerSessionChanged() {
    if (_sessionInvalidated) return;
    _sessionInvalidated = true;
    _allowPop = true;
    _draftRevision++;
    _invalidateInFlightSmartFill(resetUiState: true);
    _form = EntryForm(mode: widget.initialMode);
    _base = null;
    _placeCategory = null;
    _payee.clear();
    _narration.clear();
    _smartFillController.clear();
    _typedSmartFillChannel = TallyChannel.freeform;
    _activeInferenceChannel = TallyChannel.freeform;
    _failedRetryPayload = null;
    _smartFillError = null;
    _hint = null;
    _error = null;
    _touched = false;
    _undoSnapshot = null;
    _highlightedFields.clear();
    _prefillChangedCount = 0;
    _sentinelNotice = null;
    _hasNumericAnchorWarning = false;
    _intent = CreateIntent();
  }

  void _scheduleSessionCloseIfCurrent() {
    if (!_sessionInvalidated || _closingForSessionChange) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    _closingForSessionChange = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _close();
    });
  }

  bool _isCircuitBreakerError(
    TallyInferenceBackend backend, {
    TallyErrorCode? code,
  }) {
    if (backend is NativeTallyBackend && backend.isCircuitBroken) {
      return true;
    }
    return switch (code) {
      TallyErrorCode.unsupportedPlatform ||
      TallyErrorCode.contextInit ||
      TallyErrorCode.internal ||
      TallyErrorCode.circuitBroken => true,
      _ => false,
    };
  }

  CategoryTree? _treeFor(List<Account>? accounts, AccountType? root) {
    if (accounts == null || root == null) return null;
    final key = _treeKey;
    if (key != null && identical(key.$1, accounts) && key.$2 == root) return _treeCache;
    _treeKey = (accounts, root);
    return _treeCache = CategoryTree.fromAccounts(accounts, root);
  }

  /// The value unless the latest fetch failed: after a profile switch a
  /// failing provider still carries the *previous ledger's* value, which
  /// must never feed account names or the currency into a new entry.
  static T? _fresh<T>(AsyncValue<T> value) => value.hasError ? null : value.value;

  _Resolved _resolve() {
    final accounts = _fresh(ref.watch(pickerAccountsProvider));
    final options = _fresh(ref.watch(ledgerOptionsProvider));
    final commodities = ref.watch(commoditiesProvider).value ?? const <String, Commodity>{};
    final index = ref.watch(suggestionIndexProvider);
    final recordPrefs = ref.watch(recordPrefsProvider);
    final open = {
      for (final a in accounts ?? const <Account>[])
        if (a.isOpen) a.name: a,
    };
    bool isOpen(String account) => open.containsKey(account);
    final tree = _treeFor(accounts, _form.mode.categoryRoot);
    final place = _placeCategory;
    if (place != null && tree != null) {
      _form = _form.withCategoryAccount(place, tree);
      _placeCategory = null;
    }
    final commodity = _form.commodity ?? options?.operatingCurrency;
    final precision = commodities[commodity]?.precision ?? options?.defaultCommodityPrecision ?? 2;
    final mode = _form.mode;
    final funding = resolveFunding(
      _form,
      isOpen: isOpen,
      index: index,
      openAccounts: open.keys.toList(),
      remembered: recordPrefs?.lastFunding,
      commodity: commodity,
    );
    final from = mode == EntryMode.transfer
        ? resolveTransferFrom(_form, isOpen: isOpen, index: index, commodity: commodity)
        : null;
    final to = mode == EntryMode.transfer && _form.to != null && isOpen(_form.to!) ? _form.to : null;
    final amount = _form.amount.value;
    // Re-checked on every build, so also after a currency switch. An
    // unchanged prefilled amount keeps the decimals the ledger has.
    final fit = widget.prefill?.fit;
    final maxDecimals = fit != null && amount == fit.amount && commodity == fit.commodity
        ? max(precision, fit.amount.scale)
        : precision;
    final draft = EntryDraft(
      mode: mode,
      amount: amount,
      commodity: commodity,
      datetime: _form.date ?? _now(),
      precision: precision,
      maxDecimals: maxDecimals,
      categoryChosen: _form.category != null,
      categoryAccount: _form.categoryAccount,
      funding: funding,
      from: from,
      to: to,
      payee: _payee.text,
      narration: _narration.text,
      tags: _form.tags,
    );
    return _Resolved(
      draft: draft,
      issues: validateEntry(draft),
      tree: tree,
      openAccounts: open,
      commodity: commodity,
      precision: precision,
      commodities: commodities,
      index: index,
    );
  }

  // ---------------------------------------------------------------- actions

  bool get _editing => widget.prefill?.isEdit ?? false;

  void _update(EntryForm next, {Iterable<TallyFilledField> clearedHighlights = const []}) {
    if (identical(next, _form)) return;
    setState(() {
      _form = next;
      _error = null;
      _touched = true;
      _markDraftMutated();
      for (final field in clearedHighlights) {
        _highlightedFields.remove(field);
      }
      if (clearedHighlights.contains(TallyFilledField.amount)) {
        _hasNumericAnchorWarning = false;
      }
      if (clearedHighlights.contains(TallyFilledField.category) && next.category != null) {
        if (_sentinelNotice?.kind == TallySentinelKind.uncertain ||
            _sentinelNotice?.kind == TallySentinelKind.proposeNew ||
            _sentinelNotice?.kind == TallySentinelKind.invalidAccountStripped) {
          _sentinelNotice = null;
        }
      }
    });
  }

  void _key(AmountExpression next) {
    if (identical(next, _form.amount)) {
      HapticFeedback.vibrate();
      return;
    }
    _update(
      _form.withAmount(next),
      clearedHighlights: const [TallyFilledField.amount],
    );
  }

  void _scheduleSilentWarmUp(_Resolved r, TallyModelState modelState) {
    if (_editing ||
        !_isBoundSession ||
        !modelState.isActiveForInference ||
        _smartFillBusy) {
      return;
    }
    if (r.openAccounts.isEmpty || r.openAccounts.length > tallyMaxInlineAccounts) {
      return;
    }
    final contexts = [
      for (final acc in r.openAccounts.values)
        TallyAccountContext.fromAccount(acc),
    ];
    final systemPrompt = buildTallySystemPromptFromContexts(
      contexts,
      defaultCurrency: r.commodity,
    );
    final systemPrefix = formatTallyChatMlSystemPrefix(systemPrompt);
    final prefixHash = tallySha256Hex(systemPrefix);
    if (prefixHash == _lastWarmedPrefixHash) return;
    _lastWarmedPrefixHash = prefixHash;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_runSilentWarmUp(systemPrefix, prefixHash));
    });
  }

  Future<void> _runSilentWarmUp(String systemPrefix, String prefixHash) {
    if (!mounted || !_isBoundSession || _inferring) {
      return Future<void>.value();
    }
    final existing = _inFlightWarmUps[prefixHash];
    if (existing != null) {
      return existing;
    }
    final backend = ref.read(tallyInferenceBackendProvider);
    _activeBackend = backend;
    if (!backend.capabilities.supportsKvPrefixCache) {
      return Future<void>.value();
    }
    _activeWarmUpCount++;
    late final Future<void> task;
    task = () async {
      try {
        await backend.warmUp(systemPrefix, prefixHash: prefixHash);
      } on TallyNativeException catch (e) {
        if (mounted && _isCircuitBreakerError(backend, code: e.code)) {
          unawaited(ref.read(tallyRuntimeProvider).syncCircuitBreakerState());
        }
      } catch (_) {
        if (mounted && _isCircuitBreakerError(backend)) {
          unawaited(ref.read(tallyRuntimeProvider).syncCircuitBreakerState());
        }
        // Background warm-up is strictly best-effort and never interrupts manual entry.
      } finally {
        if (identical(_inFlightWarmUps[prefixHash], task)) {
          _inFlightWarmUps.remove(prefixHash);
        }
        _activeWarmUpCount = max(0, _activeWarmUpCount - 1);
      }
    }();
    _inFlightWarmUps[prefixHash] = task;
    return task;
  }

  void _triggerParallelWarmUpForReceipt(_Resolved r) {
    if (_editing || !_isBoundSession || _inferring) {
      return;
    }
    if (r.openAccounts.isEmpty ||
        r.openAccounts.length > tallyMaxInlineAccounts) {
      return;
    }
    final contexts = [
      for (final acc in r.openAccounts.values)
        TallyAccountContext.fromAccount(acc),
    ];
    final systemPrompt = buildTallySystemPromptFromContexts(
      contexts,
      defaultCurrency: r.commodity,
    );
    final systemPrefix = formatTallyChatMlSystemPrefix(systemPrompt);
    final prefixHash = tallySha256Hex(systemPrefix);
    _lastWarmedPrefixHash = prefixHash;
    unawaited(_runSilentWarmUp(systemPrefix, prefixHash));
  }

  Future<void> _onPasteSmartFill() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(context.l10n.tallySmartFillClipboardEmpty)),
        );
      return;
    }
    _smartFillController.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    setState(() {
      _failedRetryPayload = null;
      _typedSmartFillChannel = detectTallyChannel(text);
      _smartFillError = null;
    });
  }

  void _onSmartFillChanged(String text) {
    setState(() {
      _failedRetryPayload = null;
      _typedSmartFillChannel = detectTallyChannel(text);
      _smartFillError = null;
    });
  }

  Future<void> _onOpenReceiptScanSheet() async {
    if (!_isBoundSession || _smartFillBusy || _submitting || _openingAdvanced) {
      return;
    }
    final r = _resolved;
    if (r == null || r.openAccounts.isEmpty) return;

    FocusScope.of(context).unfocus();
    final source = await showTallyReceiptScanSheet(context);
    if (!mounted || source == null || !_isBoundSession) return;
    await _startReceiptScan(source);
  }

  Future<void> _startReceiptScan(TallyReceiptScanSource source) async {
    if (!_isBoundSession || _smartFillBusy || _submitting || _openingAdvanced) {
      return;
    }
    final r = _resolved;
    final accounts = _fresh(ref.read(pickerAccountsProvider));
    if (r == null || accounts == null || r.openAccounts.isEmpty) {
      return;
    }

    FocusScope.of(context).unfocus();
    final runId = ++_parseRunId;
    final expectedIntent = _intent;
    final expectedIntentKey = expectedIntent.key;
    final expectedProfile = _boundProfile;
    final expectedDraftRevision = _draftRevision;
    final ocrBridge = ref.read(tallyReceiptOcrBridgeProvider);
    _activeOcrBridge = ocrBridge;

    bool isScanStillCurrent() {
      if (!mounted ||
          _parseRunId != runId ||
          _submitting ||
          _openingAdvanced ||
          _draftRevision != expectedDraftRevision) {
        return false;
      }
      if (!_isBoundSession ||
          ref.read(activeProfileProvider) != expectedProfile) {
        return false;
      }
      if (!identical(_intent, expectedIntent) ||
          _intent.key != expectedIntentKey) {
        return false;
      }
      return ModalRoute.of(context)?.isCurrent ?? true;
    }

    setState(() {
      _scanningReceipt = true;
      _inferring = false;
      _receivedTokens = false;
      _smartFillError = null;
      _activeInferenceChannel = TallyChannel.receiptOcr;
    });

    try {
      // Overlap ledger KV-prefix warm-up on Metal/CPU with photo capture & OCR.
      _triggerParallelWarmUpForReceipt(r);

      final TallyOcrResult ocrResult;
      try {
        ocrResult = switch (source) {
          TallyReceiptScanSource.camera => await ocrBridge.scanFromCamera(),
          TallyReceiptScanSource.gallery => await ocrBridge.scanFromGallery(),
        };
      } on TallyOcrException catch (e) {
        if (!isScanStillCurrent()) return;
        final kind = switch (e.code) {
          TallyOcrErrorCode.cameraUnavailable =>
            TallySmartFillErrorKind.ocrCameraUnavailable,
          TallyOcrErrorCode.permissionDenied =>
            TallySmartFillErrorKind.ocrPermissionDenied,
          _ => TallySmartFillErrorKind.ocrFailed,
        };
        setState(() {
          _scanningReceipt = false;
          _smartFillError = kind;
        });
        return;
      } catch (_) {
        if (!isScanStillCurrent()) return;
        setState(() {
          _scanningReceipt = false;
          _smartFillError = TallySmartFillErrorKind.ocrFailed;
        });
        return;
      }

      if (!isScanStillCurrent()) return;

      if (ocrResult.isCancelled) {
        setState(() {
          _scanningReceipt = false;
        });
        return;
      }

      if (ocrResult.isNoText) {
        setState(() {
          _scanningReceipt = false;
          _smartFillError = TallySmartFillErrorKind.ocrNoText;
        });
        return;
      }

      final normalized = normalizeReceiptOcrText(ocrResult.text);
      if (normalized.isEmpty) {
        setState(() {
          _scanningReceipt = false;
          _smartFillError = TallySmartFillErrorKind.ocrNoText;
        });
        return;
      }

      await _runSmartFillInference(
        rawText: normalized,
        channel: TallyChannel.receiptOcr,
        existingRunId: runId,
        existingIntent: expectedIntent,
        existingDraftRevision: expectedDraftRevision,
      );
    } finally {
      // Always clear scanning progress for this exact run on any early exit
      // (e.g. modal dialog covering the route, accounts refresh failure, or
      // all accounts closed) without disturbing a newer scan run.
      if (mounted && _parseRunId == runId && _scanningReceipt) {
        setState(() {
          _scanningReceipt = false;
        });
      }
    }
  }

  Future<void> _onRetrySmartFill() async {
    final err = _smartFillError;
    if (err == TallySmartFillErrorKind.ocrNoText ||
        err == TallySmartFillErrorKind.ocrFailed) {
      await _onOpenReceiptScanSheet();
      return;
    }
    final retryPayload = _failedRetryPayload;
    if (retryPayload != null) {
      await _runSmartFillInference(
        rawText: retryPayload.rawText,
        channel: retryPayload.channel,
      );
      return;
    }
    await _onParseSmartFill();
  }

  Future<void> _onParseSmartFill() async {
    final rawText = _smartFillController.text.trim();
    if (rawText.isEmpty) return;
    await _runSmartFillInference(
      rawText: rawText,
      channel: _typedSmartFillChannel,
    );
  }

  Future<void> _runSmartFillInference({
    required String rawText,
    required TallyChannel channel,
    int? existingRunId,
    CreateIntent? existingIntent,
    int? existingDraftRevision,
  }) async {
    if (!_isBoundSession) return;
    final r = _resolved;
    final accounts = _fresh(ref.read(pickerAccountsProvider));
    if (rawText.isEmpty ||
        _inferring ||
        (existingRunId == null && _scanningReceipt) ||
        _submitting ||
        _openingAdvanced ||
        r == null ||
        accounts == null ||
        r.openAccounts.isEmpty) {
      return;
    }

    FocusScope.of(context).unfocus();
    final runId = existingRunId ?? ++_parseRunId;
    final expectedIntent = existingIntent ?? _intent;
    final expectedIntentKey = expectedIntent.key;
    final expectedProfile = _boundProfile;
    final expectedDraftRevision = existingDraftRevision ?? _draftRevision;
    final backend = ref.read(tallyInferenceBackendProvider);
    _activeBackend = backend;
    final history =
        ref.read(transactionHistoryProvider).value ?? const <HistoryEntry>[];
    final activeCurrencies = r.commodities.keys.isNotEmpty
        ? r.commodities.keys.toList()
        : null;
    final fallbackFunding = r.index.rankedAccounts(
      const {AccountType.assets, AccountType.liabilities},
    );

    setState(() {
      _scanningReceipt = false;
      _inferring = true;
      _receivedTokens = false;
      _smartFillError = null;
      _failedRetryPayload = null;
      _activeInferenceChannel = channel;
    });

    bool isParseStillCurrent() {
      if (!mounted ||
          _parseRunId != runId ||
          _submitting ||
          _openingAdvanced ||
          _draftRevision != expectedDraftRevision) {
        return false;
      }
      if (!_isBoundSession ||
          ref.read(activeProfileProvider) != expectedProfile) {
        return false;
      }
      if (!identical(_intent, expectedIntent) ||
          _intent.key != expectedIntentKey) {
        return false;
      }
      return ModalRoute.of(context)?.isCurrent ?? true;
    }

    try {
      final outcome = await runTallyContractPipeline(
        backend: backend,
        rawText: rawText,
        accounts: accounts,
        today: _now(),
        intent: expectedIntent,
        channel: channel,
        defaultCurrency: r.commodity,
        defaultFundingAccount: r.draft.funding,
        fallbackFundingAccounts: fallbackFunding,
        history: history,
        activeCurrencies: activeCurrencies,
        previousForm: _form,
        previousPayee: _payee.text,
        previousNarration: _narration.text,
        onToken: (_) {
          if (isParseStillCurrent() && !_receivedTokens) {
            setState(() => _receivedTokens = true);
          }
        },
      );

      if (!mounted) return;
      if (!isParseStillCurrent()) {
        return;
      }

      if (outcome.isCancelled) {
        return;
      }

      // Re-validate and re-map against the LATEST open accounts so any account
      // closed while inference was in flight (e.g. via SSE reload) is never
      // written to the simple form or silently substituted with a default.
      // When Riverpod is actively refreshing `pickerAccountsProvider`, `.value`
      // still holds the previous list, so await the in-flight refresh and
      // re-verify all session/concurrency guards afterwards.
      final ir = outcome.validation.ir;
      List<Account>? latestAccounts;
      if (ir != null) {
        final accountsAsync = ref.read(pickerAccountsProvider);
        if (accountsAsync.isLoading || accountsAsync.isRefreshing) {
          try {
            latestAccounts = await ref.read(pickerAccountsProvider.future);
          } catch (_) {
            latestAccounts = null;
          }
          if (!mounted ||
              !_isBoundSession ||
              !isParseStillCurrent() ||
              _submitting ||
              _openingAdvanced) {
            return;
          }
        } else {
          latestAccounts = _fresh(accountsAsync);
        }
      }
      final TallyFormMappingResult? mapping;
      if (ir == null || latestAccounts == null) {
        mapping = null;
      } else {
        final latestOpenNames = [
          for (final a in latestAccounts)
            if (a.isOpen) a.name,
        ];
        final freshValidation = parseAndValidateTallyOutput(
          outcome.response.rawOutput,
          openAccounts: latestOpenNames,
          sourceText: rawText,
          allowSentinels: true,
        );
        mapping = mapTallyIrToDraft(
          ir,
          accounts: latestAccounts,
          today: _now(),
          intent: expectedIntent,
          previousForm: _form,
          previousPayee: _payee.text,
          previousNarration: _narration.text,
          validationReport: freshValidation,
        );
      }

      if (mapping == null) {
        setState(() {
          _inferring = false;
          _receivedTokens = false;
          _failedRetryPayload = (rawText: rawText, channel: channel);
          _smartFillError = TallySmartFillErrorKind.generic;
        });
        return;
      }

      if (mapping case final TallySimpleFormMapping simple) {
        final snapshot = _TallyUndoSnapshot(
          form: _form,
          payee: _payee.text,
          narration: _narration.text,
          hint: _hint,
          touched: _touched,
          highlightedFields: Set<TallyFilledField>.of(_highlightedFields),
          prefillChangedCount: _prefillChangedCount,
          sentinelNotice: _sentinelNotice,
          hasNumericAnchorWarning: _hasNumericAnchorWarning,
        );
        _payee.value = TextEditingValue(
          text: simple.payee,
          selection: TextSelection.collapsed(offset: simple.payee.length),
        );
        _narration.value = TextEditingValue(
          text: simple.narration,
          selection: TextSelection.collapsed(offset: simple.narration.length),
        );
        setState(() {
          _draftRevision++;
          _inferring = false;
          _receivedTokens = false;
          _smartFillError = null;
          _form = simple.form;
          _hint = null;
          _error = null;
          _touched = true;
          _undoSnapshot = snapshot;
          _highlightedFields = Set<TallyFilledField>.of(simple.changedFields);
          _prefillChangedCount = simple.changedFields.length;
          _sentinelNotice = simple.sentinelNotice;
          _hasNumericAnchorWarning = simple.warnings.isNotEmpty;
        });
        return;
      }

      if (mapping case final TallyAdvancedDraftMapping advanced) {
        if (_submitting || _asking || _openingAdvanced) return;
        _openingAdvanced = true;
        setState(() {
          _inferring = false;
          _receivedTokens = false;
          _smartFillError = null;
        });
        try {
          final saved = await pushAdvancedEntry(
            context,
            advanced.toAdvancedEntryArgs(sessionToken: _boundSessionToken),
          );
          if (!mounted) return;
          if (!_isBoundSession) {
            _close();
            return;
          }
          if (saved == null) return;
          setState(() => _allowPop = true);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _close(saved);
          });
        } finally {
          _openingAdvanced = false;
        }
      }
    } on TallyNativeException catch (e) {
      if (!mounted || _parseRunId != runId) return;
      if (e.code == TallyErrorCode.cancelled) {
        return;
      }
      final circuitTripped = _isCircuitBreakerError(backend, code: e.code);
      if (circuitTripped) {
        unawaited(ref.read(tallyRuntimeProvider).syncCircuitBreakerState());
      }
      if (!isParseStillCurrent()) return;
      final kind = circuitTripped
          ? TallySmartFillErrorKind.unavailable
          : e.code == TallyErrorCode.insufficientMemory
          ? TallySmartFillErrorKind.insufficientMemory
          : TallySmartFillErrorKind.generic;
      setState(() {
        _inferring = false;
        _receivedTokens = false;
        _failedRetryPayload = circuitTripped
            ? null
            : (rawText: rawText, channel: channel);
        _smartFillError = kind;
      });
    } catch (_) {
      if (!mounted || _parseRunId != runId) return;
      final circuitTripped = _isCircuitBreakerError(backend);
      if (circuitTripped) {
        unawaited(ref.read(tallyRuntimeProvider).syncCircuitBreakerState());
      }
      if (!isParseStillCurrent()) return;
      setState(() {
        _inferring = false;
        _receivedTokens = false;
        _failedRetryPayload = circuitTripped
            ? null
            : (rawText: rawText, channel: channel);
        _smartFillError = circuitTripped
            ? TallySmartFillErrorKind.unavailable
            : TallySmartFillErrorKind.generic;
      });
    } finally {
      if (mounted && _parseRunId == runId && _inferring) {
        setState(() {
          _inferring = false;
          _receivedTokens = false;
        });
      }
    }
  }

  void _onCancelSmartFill() {
    setState(() => _invalidateInFlightSmartFill(resetUiState: true));
  }

  void _onUndoPrefill() {
    final snapshot = _undoSnapshot;
    if (snapshot == null) return;
    _payee.value = TextEditingValue(
      text: snapshot.payee,
      selection: TextSelection.collapsed(offset: snapshot.payee.length),
    );
    _narration.value = TextEditingValue(
      text: snapshot.narration,
      selection: TextSelection.collapsed(offset: snapshot.narration.length),
    );
    setState(() {
      _markDraftMutated();
      _form = snapshot.form;
      _hint = snapshot.hint;
      _touched = snapshot.touched;
      _error = null;
      _undoSnapshot = null;
      _highlightedFields = Set<TallyFilledField>.of(snapshot.highlightedFields);
      _prefillChangedCount = snapshot.prefillChangedCount;
      _sentinelNotice = snapshot.sentinelNotice;
      _hasNumericAnchorWarning = snapshot.hasNumericAnchorWarning;
    });
  }

  Future<void> _onChooseSentinelAccount(_Resolved r) async {
    final root = _form.mode.categoryRoot ?? AccountType.expenses;
    final picked = await showAccountPicker(
      context,
      types: {root},
      title: context.l10n.addChooseAccount,
      selected: _form.categoryAccount,
      suggested: r.index.rankedAccounts({root}),
      initialQuery: _sentinelNotice?.suggestedSearchQuery,
    );
    if (picked == null || !mounted || !_isBoundSession) return;
    final tree = r.tree;
    if (tree == null) return;
    setState(() {
      _markDraftMutated();
      _form = _form.withCategoryAccount(picked, tree);
      _sentinelNotice = null;
      _highlightedFields.removeAll(const {
        TallyFilledField.category,
        TallyFilledField.subcategory,
      });
      _touched = true;
    });
  }

  Future<void> _openOnboardingSheet(TallyModelState modelState) async {
    final action = await showTallyOnboardingSheet(
      context,
      spec: modelState.spec,
    );
    if (!mounted || action == null || !_isBoundSession) return;
    switch (action) {
      case TallyOnboardingSheetAction.openSettings:
        final router = GoRouter.maybeOf(context);
        if (router != null) {
          await router.push(AppRoutes.tallyModelSettings);
        } else {
          await Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => const TallyModelSettingsScreen(),
            ),
          );
        }
        if (mounted && !_isBoundSession) {
          _close();
        }
      case TallyOnboardingSheetAction.dismissForever:
        await ref
            .read(tallyModelManagerProvider.notifier)
            .setDismissedOnboardingBanner(true);
    }
  }

  void _onSave(int boundRevision, _Resolved boundResolved) {
    if (boundRevision != _draftRevision || !identical(boundResolved, _resolved)) {
      return;
    }
    if (_form.amount.hasOperator) {
      _update(_form.withAmount(_form.amount.evaluate()));
      return;
    }
    _submit(
      again: false,
      boundRevision: boundRevision,
      boundResolved: boundResolved,
    );
  }

  void _onSaveAndAnother(int boundRevision, _Resolved boundResolved) {
    if (boundRevision != _draftRevision || !identical(boundResolved, _resolved)) {
      return;
    }
    var submitRevision = boundRevision;
    _Resolved? submitResolved = boundResolved;
    if (_form.amount.hasOperator) {
      _update(_form.withAmount(_form.amount.evaluate()));
      submitRevision = _draftRevision;
      submitResolved = _resolved = _resolve();
    }
    _submit(
      again: true,
      boundRevision: submitRevision,
      boundResolved: submitResolved,
    );
  }

  /// [acceptWarnings]: the user chose "Save anyway" for preview warnings
  /// (blocking problems still stop the save).
  Future<void> _submit({
    required bool again,
    bool acceptWarnings = false,
    int? boundRevision,
    _Resolved? boundResolved,
  }) async {
    if (!_isBoundSession || _submitting || _asking || _openingAdvanced) return;
    if (boundRevision != null && boundRevision != _draftRevision) return;
    final r = boundResolved ?? _resolved;
    if (r == null) return;
    // Synchronously invalidate and cancel any in-flight smart-fill OCR/parse so
    // a late completion can never reuse a consumed idempotency key or overwrite
    // the next entry after "Save & add another".
    if (_smartFillBusy) {
      setState(() => _invalidateInFlightSmartFill(resetUiState: true));
    } else {
      _invalidateInFlightSmartFill(resetUiState: false);
    }
    final draft = EntryDraft(
      mode: r.draft.mode,
      amount: r.draft.amount,
      commodity: r.draft.commodity,
      // A retry of an entry dated "now" keeps the time of the attempt the
      // server may have written (CreateIntent.sentAt).
      datetime: _form.date ?? _intent.sentAt ?? _now(),
      precision: r.precision,
      maxDecimals: r.draft.maxDecimals,
      categoryChosen: r.draft.categoryChosen,
      categoryAccount: r.draft.categoryAccount,
      funding: r.draft.funding,
      from: r.draft.from,
      to: r.draft.to,
      payee: r.draft.payee,
      narration: r.draft.narration,
      tags: r.draft.tags,
    );
    if (validateEntry(draft).isNotEmpty) return;
    final built = buildTransactionRequest(draft);
    final base = _base;
    final request = base == null ? built : overlaySimpleEntry(base, built);
    final target = widget.prefill?.target;
    final editId = target?.id;
    // Read everything needed after the request now: `ref` must not be used
    // once the screen is gone (e.g. closed while saving).
    final repository = ref.read(journalRepositoryProvider);
    final revision = ref.read(ledgerRevisionProvider);
    final history = ref.read(transactionHistoryProvider.notifier);
    final recordPrefs = ref.read(recordPrefsProvider);
    final pickerPrefs = ref.read(accountPickerPrefsProvider);
    final category = _form.category;
    final intent = _intent;
    final sessionToken = _boundSessionToken;
    FocusScope.of(context).unfocus();
    if (target != null && !acceptWarnings) {
      // The form keeps the edited postings in their order.
      final requoted = requotedMetas(target, request, const [0, 1]);
      if (requoted.isNotEmpty) {
        _asking = true; // the dialog is modal; this also stops a queued second tap
        final go = await confirmRequotedMetas(context, target, requoted);
        _asking = false;
        if (!go || !mounted || !_isBoundSession) return;
      }
    }
    if (!_isBoundSession) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    final CreateResult? created;
    try {
      // Validate first: an unbalanced entry or an unknown / closed account
      // would still be written (and only show up as a ledger error). Other
      // ledger errors / notices (e.g. an undeclared commodity) only warn.
      created = await saveEntry(
        repository,
        request,
        target: target,
        intent: intent,
        sessionToken: sessionToken,
        acceptWarnings: acceptWarnings,
        again: again,
      );
    } on LedgerSessionRevokedException {
      if (!mounted) return;
      setState(() => _submitting = false);
      return;
    } catch (e) {
      if (!mounted || !_isBoundSession) return;
      HapticFeedback.heavyImpact();
      setState(() {
        _submitting = false;
        _error = e;
      });
      return;
    }
    if (!mounted || !_isBoundSession) return;
    HapticFeedback.mediumImpact();
    if (editId == null) {
      history.addLocal(HistoryEntry.fromRequest(request));
      await _rememberAfterSave(draft, category, recordPrefs, pickerPrefs);
    }
    if (!mounted || !_isBoundSession) return;
    final l10n = context.l10n;
    final saved = EntrySaved(revision: revision, request: request, hint: EntrySaved.hintFor(request));
    final sign = switch (draft.mode) {
      EntryMode.expense => '−',
      EntryMode.income => '+',
      EntryMode.transfer => '',
    };
    final title = _entryTitle(r, draft);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        savedSnackBar(
          context,
          editId != null
              ? l10n.editSavedSnack
              : created?.mayDiffer ?? false
              ? l10n.addSavedEarlierSnack
              : l10n.addSavedSnack('$sign${r.format(draft.amount!)}', title),
          // "View" once the screen has closed (not with "save and add another").
          written: again ? null : created?.written,
          hint: saved.hint,
        ),
      );
    if (again && editId == null) {
      setState(() {
        _draftRevision++;
        _form = _form.afterSaveAndAnother();
        _payee.clear();
        _narration.clear();
        _hint = null;
        _submitting = false;
        _savedCount++;
        _intent = CreateIntent(); // the next entry is another save
        _base = null; // the next entry is a plain new one
        _touched = false;
        _smartFillController.clear();
        _typedSmartFillChannel = TallyChannel.freeform;
        _activeInferenceChannel = TallyChannel.freeform;
        _failedRetryPayload = null;
        _smartFillError = null;
        _undoSnapshot = null;
        _highlightedFields.clear();
        _prefillChangedCount = 0;
        _sentinelNotice = null;
        _hasNumericAnchorWarning = false;
      });
      return;
    }
    setState(() {
      _submitting = false;
      _allowPop = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _close(saved);
    });
  }

  String _entryTitle(_Resolved r, EntryDraft draft) {
    final payee = draft.payee.trim();
    if (payee.isNotEmpty) return payee;
    if (draft.mode == EntryMode.transfer) return '${r.label(draft.from!)} → ${r.label(draft.to!)}';
    final category = r.tree?.byName(_form.category ?? '');
    final sub = category?.children.where((c) => c.name == draft.categoryAccount).firstOrNull;
    return sub?.label ?? category?.label ?? draft.categoryAccount ?? '';
  }

  static Future<void> _rememberAfterSave(
    EntryDraft draft,
    String? category,
    RecordPrefs? recordPrefs,
    AccountPickerPrefs? picker,
  ) async {
    try {
      if (draft.mode == EntryMode.transfer) {
        await picker?.pushRecent(draft.to!);
        await picker?.pushRecent(draft.from!);
        return;
      }
      await recordPrefs?.rememberFunding({?category, draft.categoryAccount!}, draft.funding!);
      await picker?.pushRecent(draft.funding!);
    } catch (_) {
      // Local memory is best effort; the transaction is already saved.
    }
  }

  void _close([EntrySaved? saved]) {
    final navigator = Navigator.of(context);
    if (navigator.canPop()) {
      navigator.pop(saved);
    } else {
      GoRouter.maybeOf(context)?.go(AppRoutes.home);
    }
  }

  bool get _hasInput => widget.prefill != null
      ? _touched
      : _form.hasInput || _payee.text.trim().isNotEmpty || _narration.text.trim().isNotEmpty;

  /// The multi-posting editor with what was entered so far (S06: no input
  /// is lost). Closes this screen too once it saved.
  Future<void> _openAdvanced(_Resolved r, {required int expectedRevision}) async {
    if (expectedRevision != _draftRevision) return;
    if (!_isBoundSession || _submitting || _asking || _openingAdvanced) return;
    _openingAdvanced = true;
    // Synchronously cancel any in-flight smart-fill OCR/parse so a late
    // multi-leg result cannot stack a second AdvancedEntryScreen on top of this one.
    if (_smartFillBusy) {
      setState(() => _invalidateInFlightSmartFill(resetUiState: true));
    } else {
      _invalidateInFlightSmartFill(resetUiState: false);
    }
    FocusScope.of(context).unfocus();
    try {
      final args = AdvancedEntryArgs(
        draft: _carryOver(r),
        target: widget.prefill?.target,
        intent: _intent,
        sessionToken: _boundSessionToken,
        tallyNotice: _sentinelNotice,
        hasNumericAnchorWarning: _hasNumericAnchorWarning,
      );
      final saved = await pushAdvancedEntry(context, args);
      if (!mounted) return;
      if (!_isBoundSession) {
        _close();
        return;
      }
      if (saved == null) return;
      setState(() => _allowPop = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _close(saved);
      });
    } finally {
      _openingAdvanced = false;
    }
  }

  AdvancedDraft _carryOver(_Resolved r) {
    final draft = EntryDraft(
      mode: r.draft.mode,
      amount: _form.amount.value,
      commodity: r.draft.commodity,
      datetime: _form.date ?? _now(),
      precision: r.precision,
      categoryChosen: r.draft.categoryChosen,
      categoryAccount: r.draft.categoryAccount,
      funding: r.draft.funding,
      from: r.draft.from,
      to: r.draft.to,
      payee: _payee.text,
      narration: _narration.text,
      tags: _form.tags,
    );
    final keepDate = _form.date != null;
    final base = _base;
    if (validateEntry(draft).isEmpty) {
      final built = buildTransactionRequest(draft);
      return AdvancedDraft.fromRequest(base == null ? built : overlaySimpleEntry(base, built), keepDate: keepDate);
    }
    if (base != null) {
      final kept = base.copyWith(payee: _payee.text.trim(), narration: _narration.text.trim(), tags: _form.tags);
      return AdvancedDraft.fromRequest(kept, keepDate: false).copyWith(datetime: _form.date);
    }
    // Partial entry: the accounts chosen so far, money source first.
    final amount = draft.amount;
    final (String? source, String? target) = switch (draft.mode) {
      EntryMode.expense => (draft.funding, draft.categoryAccount),
      EntryMode.income => (draft.categoryAccount, draft.funding),
      EntryMode.transfer => (draft.from, draft.to),
    };
    String number(Decimal value) => decimalToJson(value, minScale: r.precision);
    return AdvancedDraft(
      datetime: _form.date,
      payee: _payee.text.trim(),
      narration: _narration.text.trim(),
      tags: [for (final t in _form.tags) ?normalizeTag(t)],
      postings: [
        PostingDraft(
          key: 0,
          account: source,
          amount: amount == null || amount == Decimal.zero ? '' : number(-amount),
          commodity: draft.commodity,
        ),
        PostingDraft(
          key: 1,
          account: target,
          amount: amount == null || amount == Decimal.zero ? '' : number(amount),
          commodity: draft.commodity,
        ),
      ],
    );
  }

  Future<void> _confirmDiscard() async {
    final l10n = context.l10n;
    final discard = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.addDiscardTitle),
        content: Text(l10n.addDiscardMessage),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(l10n.addKeepEditing)),
          FilledButton(
            key: const Key('add.discard'),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.addDiscard),
          ),
        ],
      ),
    );
    if (discard != true || !mounted) return;
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _close();
    });
  }

  void _applyPayee(String payee, _Resolved r) {
    _payee.value = TextEditingValue(text: payee, selection: TextSelection.collapsed(offset: payee.length));
    FocusScope.of(context).unfocus();
    final entry = r.index.lastForPayee(payee);
    if (entry == null) {
      setState(() {
        _markDraftMutated();
        _hint = null;
        _touched = true;
        _highlightedFields.remove(TallyFilledField.payee);
      });
      return;
    }
    final fill = autofillFromEntry(entry, _form.mode);
    final filledNarration = _narration.text.trim().isEmpty && fill.narration != null;
    if (filledNarration) _narration.text = fill.narration!;
    final prevForm = _form;
    final nextForm = _form.withAutofill(fill, tree: r.tree, isOpen: r.isOpen);
    setState(() {
      _markDraftMutated();
      _form = nextForm;
      _hint = fill.amount == null ? null : fill;
      _error = null;
      _touched = true;
      _highlightedFields.remove(TallyFilledField.payee);
      if (filledNarration) _highlightedFields.remove(TallyFilledField.narration);
      if (nextForm.category != prevForm.category) {
        _highlightedFields.remove(TallyFilledField.category);
      }
      if (nextForm.subcategory != prevForm.subcategory) {
        _highlightedFields.remove(TallyFilledField.subcategory);
      }
      if (nextForm.funding != prevForm.funding) {
        _highlightedFields.remove(TallyFilledField.funding);
      }
      if (nextForm.from != prevForm.from) {
        _highlightedFields.remove(TallyFilledField.from);
      }
      if (nextForm.to != prevForm.to) {
        _highlightedFields.remove(TallyFilledField.to);
      }
    });
  }

  Future<void> _pickFunding(_Resolved r) async {
    final l10n = context.l10n;
    final types = _form.mode.fundingTypes;
    final picked = await showAccountPicker(
      context,
      types: types,
      title: _form.mode == EntryMode.income ? l10n.addFundingIncome : l10n.addFundingExpense,
      selected: r.draft.funding,
      suggested: r.index.rankedAccounts(types),
    );
    if (picked != null && mounted) {
      _update(
        _form.withFunding(picked),
        clearedHighlights: const [TallyFilledField.funding],
      );
    }
  }

  Future<void> _pickTransfer(_Resolved r, {required bool from}) async {
    final l10n = context.l10n;
    final types = EntryMode.transfer.fundingTypes;
    final picked = await showAccountPicker(
      context,
      types: types,
      title: from ? l10n.addFrom : l10n.addTo,
      selected: from ? r.draft.from : r.draft.to,
      suggested: r.index.rankedAccounts(types),
    );
    if (picked == null || !mounted) return;
    _update(
      from ? _form.withFrom(picked) : _form.withTo(picked),
      clearedHighlights: [from ? TallyFilledField.from : TallyFilledField.to],
    );
  }

  /// "Now" by the ledger's clock: entries are written in the ledger's
  /// wall-clock time.
  DateTime _now() => ref.read(ledgerClockProvider)();

  Future<void> _pickDate() async {
    final now = _now();
    final current = _form.date ?? now;
    final day = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: DateTime(1970),
      lastDate: DateTime(now.year + 5, 12, 31),
    );
    if (day == null || !mounted) return;
    final fallback = _form.date != null
        ? TimeOfDay.fromDateTime(_form.date!)
        : ZhangDates.isSameDay(day, now)
        ? TimeOfDay.fromDateTime(now)
        // Not today: noon avoids landing on another day in the ledger timezone.
        : const TimeOfDay(hour: 12, minute: 0);
    final time = await showTimePicker(context: context, initialTime: fallback);
    if (!mounted) return;
    final t = time ?? fallback;
    _update(
      _form.withDate(DateTime(day.year, day.month, day.day, t.hour, t.minute)),
      clearedHighlights: const [TallyFilledField.date],
    );
  }

  Future<void> _pickTags(_Resolved r) async {
    final tags = await showTagsSheet(context, selected: _form.tags, known: r.index.tags);
    if (tags != null && mounted) {
      _update(_form.withTags(tags), clearedHighlights: const [TallyFilledField.tags]);
    }
  }

  // ------------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final currentToken = ref.watch(ledgerSessionTokenProvider);
    final currentProfile = ref.watch(activeProfileProvider);
    if (!_boundSessionToken.isActive ||
        currentToken != _boundSessionToken ||
        currentProfile != _boundProfile) {
      _handleLedgerSessionChanged();
      _scheduleSessionCloseIfCurrent();
      return const PopScope(canPop: true, child: Scaffold());
    }
    if (_sessionInvalidated) {
      _scheduleSessionCloseIfCurrent();
      return const PopScope(canPop: true, child: Scaffold());
    }
    ref.watch(ledgerClockProvider); // "today" follows the ledger's clock
    final tallyModel = ref.watch(tallyModelManagerProvider);
    final ocrBridge = ref.watch(tallyReceiptOcrBridgeProvider);
    final r = _resolved = _resolve();
    final boundRevision = _draftRevision;
    _scheduleSilentWarmUp(r, tallyModel);
    final showSmartFillBar = !_editing && tallyModel.isActiveForInference;
    final showReceiptScan = showSmartFillBar && ocrBridge.isSupported;
    final showOnboardingAction =
        !_editing &&
        tallyModel.stage == TallyModelStage.notDownloaded &&
        !tallyModel.preferences.dismissedOnboardingBanner;
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    return PopScope(
      // Never while saving: the result would be lost (and the screen gone).
      canPop: !_submitting && (_allowPop || !_hasInput),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_submitting) _confirmDiscard();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            key: const Key('add.close'),
            tooltip: l10n.addClose,
            icon: const Icon(Icons.close),
            onPressed: _submitting ? null : () => Navigator.of(context).maybePop(),
          ),
          title: Text(_editing ? l10n.editTransactionTitle : l10n.newTransactionTitle),
          actions: [
            if (showOnboardingAction)
              IconButton(
                key: const Key('tally.onboarding.action'),
                tooltip: l10n.tallyOnboardingActionTooltip,
                icon: const Icon(Icons.auto_awesome_outlined),
                onPressed: _submitting ? null : () => _openOnboardingSheet(tallyModel),
              ),
            if (_savedCount > 0)
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Chip(
                  key: const Key('add.savedCount'),
                  visualDensity: VisualDensity.compact,
                  avatar: const Icon(Icons.check, size: 16),
                  label: Text(l10n.addSavedCount(_savedCount)),
                ),
              ),
          ],
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(52),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: SizedBox(
                width: double.infinity,
                // `null` = "Advanced": opens the multi-posting editor.
                child: SegmentedButton<EntryMode?>(
                  showSelectedIcon: false,
                  // Four labels on one line, also on narrow phones.
                  style: const ButtonStyle(padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 6))),
                  segments: [
                    for (final (mode, label) in [
                      (EntryMode.expense, l10n.addModeExpense),
                      (EntryMode.income, l10n.addModeIncome),
                      (EntryMode.transfer, l10n.addModeTransfer),
                    ])
                      ButtonSegment(
                        value: mode,
                        // An edit keeps its mode (its postings keep their roles).
                        enabled: !_editing || mode == _form.mode,
                        label: Text(label, key: Key('add.mode.${mode.name}'), softWrap: false, overflow: TextOverflow.fade),
                      ),
                    ButtonSegment(
                      value: null,
                      label: Text(
                        l10n.addModeAdvanced,
                        key: const Key('add.mode.advanced'),
                        softWrap: false,
                        overflow: TextOverflow.fade,
                      ),
                    ),
                  ],
                  selected: <EntryMode?>{_form.mode},
                  onSelectionChanged: _submitting
                      ? null
                      : (s) {
                          final mode = s.single;
                          if (mode == null) {
                            _openAdvanced(r, expectedRevision: boundRevision);
                            return;
                          }
                          setState(() {
                            _markDraftMutated();
                            _form = _form.withMode(mode);
                            _hint = null;
                            _error = null;
                            _touched = true;
                            _highlightedFields.removeAll(const {
                              TallyFilledField.mode,
                              TallyFilledField.category,
                              TallyFilledField.subcategory,
                            });
                          });
                        },
                ),
              ),
            ),
          ),
        ),
        body: AbsorbPointer(
          absorbing: _submitting,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final formList = ListView(
                keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.only(top: 8, bottom: 16),
                children: [
                  if (showSmartFillBar)
                    TallySmartFillBar(
                      controller: _smartFillController,
                      focusNode: _smartFillFocus,
                      isInferring: _inferring,
                      isScanningReceipt: _scanningReceipt,
                      isReceiptChannel:
                          _activeInferenceChannel == TallyChannel.receiptOcr,
                      receivedStreamingTokens: _receivedTokens,
                      accountsReady: r.openAccounts.isNotEmpty,
                      smsChannelDetected:
                          _typedSmartFillChannel == TallyChannel.emailSms,
                      errorKind: _smartFillError,
                      onPaste: _onPasteSmartFill,
                      onSubmit: _onParseSmartFill,
                      onCancel: _onCancelSmartFill,
                      onRetry: _onRetrySmartFill,
                      onDismissError: () => setState(() {
                        _smartFillError = null;
                        _failedRetryPayload = null;
                      }),
                      onChanged: _onSmartFillChanged,
                      onScanReceipt: showReceiptScan
                          ? _onOpenReceiptScanSheet
                          : null,
                      onPickFromGallery: showReceiptScan
                          ? () => _startReceiptScan(
                              TallyReceiptScanSource.gallery,
                            )
                          : null,
                    ),
                  if (_undoSnapshot != null && _prefillChangedCount > 0)
                    TallyPrefillSummaryBanner(
                      changedCount: _prefillChangedCount,
                      onUndo: _onUndoPrefill,
                    ),
                  if (_sentinelNotice != null || _hasNumericAnchorWarning)
                    TallySentinelBanner(
                      notice: _sentinelNotice,
                      hasNumericAnchorWarning: _hasNumericAnchorWarning,
                      onChooseAccount: _form.mode != EntryMode.transfer && r.tree != null
                          ? () => _onChooseSentinelAccount(r)
                          : null,
                    ),
                  if (_form.mode == EntryMode.transfer) _transferSection(r) else _categorySection(r),
                  const SizedBox(height: 12),
                  ..._textFields(r),
                ],
              );

              final isCompactLandscape =
                  !keyboardVisible && constraints.maxWidth >= 600 && constraints.maxHeight < 480;
              if (isCompactLandscape) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(flex: 5, child: formList),
                    const VerticalDivider(width: 1),
                    Expanded(
                      flex: 5,
                      child: SingleChildScrollView(
                        child: _bottomPanel(r),
                      ),
                    ),
                  ],
                );
              }

              return Column(
                children: [
                  Expanded(child: formList),
                  if (!keyboardVisible) _bottomPanel(r),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _categorySection(_Resolved r) {
    final l10n = context.l10n;
    final accounts = ref.watch(pickerAccountsProvider);
    final tree = r.tree;
    if (tree == null) {
      if (accounts.hasError && !accounts.isLoading) {
        return SizedBox(
          height: 220,
          child: ErrorView(error: accounts.error!, onRetry: () => ref.invalidate(pickerAccountsProvider)),
        );
      }
      return const SizedBox(height: 172, child: Center(child: CircularProgressIndicator()));
    }
    if (tree.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Text(l10n.addNoCategories(tree.root.wire), textAlign: TextAlign.center),
      );
    }
    final highlighted =
        _highlightedFields.contains(TallyFilledField.category) ||
        _highlightedFields.contains(TallyFilledField.subcategory);
    final scheme = Theme.of(context).colorScheme;
    final grid = CategoryGrid(
      tree: tree,
      selected: _form.category,
      selectedSub: _form.subcategory,
      onSelect: (node) {
        FocusScope.of(context).unfocus();
        HapticFeedback.selectionClick();
        _update(
          _form.withCategory(node),
          clearedHighlights: const [
            TallyFilledField.category,
            TallyFilledField.subcategory,
          ],
        );
      },
      onSelectSub: (name) {
        HapticFeedback.selectionClick();
        _update(
          _form.withSubcategory(name),
          clearedHighlights: const [TallyFilledField.subcategory],
        );
      },
    );
    if (!highlighted) return grid;
    return AnimatedContainer(
      key: const Key('tally.highlight.category'),
      duration: const Duration(milliseconds: 200),
      margin: const EdgeInsets.symmetric(horizontal: 8),
      padding: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer.withValues(alpha: 0.28),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.secondary.withValues(alpha: 0.45)),
      ),
      child: grid,
    );
  }

  Widget _transferSection(_Resolved r) {
    final l10n = context.l10n;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        children: [
          _TransferAccountCard(
            key: const Key('add.from'),
            caption: l10n.addFrom,
            account: r.draft.from,
            resolved: r,
            highlighted: _highlightedFields.contains(TallyFilledField.from),
            onTap: () => _pickTransfer(r, from: true),
          ),
          IconButton.filledTonal(
            key: const Key('add.swap'),
            tooltip: l10n.addSwap,
            icon: const Icon(Icons.swap_vert),
            onPressed: () => _update(
              _form.swapTransfer(from: r.draft.from, to: r.draft.to),
              clearedHighlights: const [
                TallyFilledField.from,
                TallyFilledField.to,
              ],
            ),
          ),
          _TransferAccountCard(
            key: const Key('add.to'),
            caption: l10n.addTo,
            account: r.draft.to,
            resolved: r,
            highlighted: _highlightedFields.contains(TallyFilledField.to),
            onTap: () => _pickTransfer(r, from: false),
          ),
        ],
      ),
    );
  }

  List<Widget> _textFields(_Resolved r) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    final payeeSuggestions = filterSuggestions(r.index.payees, _payee.text);
    final showPayee = _payeeFocus.hasFocus || _payee.text.trim().isEmpty;
    final narrationSuggestions = filterSuggestions(r.index.narrationsFor(_payee.text), _narration.text);
    final payeeHighlighted = _highlightedFields.contains(TallyFilledField.payee);
    final narrationHighlighted = _highlightedFields.contains(TallyFilledField.narration);
    InputDecoration decoration(String label, IconData icon, {required bool highlighted}) {
      final border = OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: highlighted
            ? BorderSide(color: scheme.secondary.withValues(alpha: 0.6))
            : BorderSide.none,
      );
      return InputDecoration(
        isDense: true,
        filled: true,
        fillColor: highlighted ? scheme.secondaryContainer.withValues(alpha: 0.4) : null,
        labelText: label,
        prefixIcon: Icon(icon),
        border: border,
        enabledBorder: border,
      );
    }
    return [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: TextField(
          key: const Key('add.payee'),
          controller: _payee,
          focusNode: _payeeFocus,
          textInputAction: TextInputAction.next,
          onChanged: (_) => setState(() {
            _markDraftMutated();
            _error = null;
            _touched = true;
            _highlightedFields.remove(TallyFilledField.payee);
          }),
          onSubmitted: (_) => _narrationFocus.requestFocus(),
          decoration: decoration(
            l10n.addPayee,
            Icons.storefront_outlined,
            highlighted: payeeHighlighted,
          ),
        ),
      ),
      if (showPayee && payeeSuggestions.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: SuggestionChipsRow(
            items: payeeSuggestions,
            keyPrefix: 'add.payeeSuggestion.',
            icon: Icons.history,
            onSelected: (p) => _applyPayee(p, r),
          ),
        ),
      const SizedBox(height: 8),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: TextField(
          key: const Key('add.narration'),
          controller: _narration,
          focusNode: _narrationFocus,
          textInputAction: TextInputAction.done,
          onChanged: (_) => setState(() {
            _markDraftMutated();
            _touched = true;
            _highlightedFields.remove(TallyFilledField.narration);
          }),
          decoration: decoration(
            l10n.addNarration,
            Icons.notes,
            highlighted: narrationHighlighted,
          ),
        ),
      ),
      if (_narrationFocus.hasFocus && narrationSuggestions.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: SuggestionChipsRow(
            items: narrationSuggestions,
            keyPrefix: 'add.narrationSuggestion.',
            onSelected: (n) {
              _narration.value = TextEditingValue(text: n, selection: TextSelection.collapsed(offset: n.length));
              FocusScope.of(context).unfocus();
              setState(() {
                _markDraftMutated();
                _touched = true;
                _highlightedFields.remove(TallyFilledField.narration);
              });
            },
          ),
        ),
    ];
  }

  String _dateLabel() {
    final l10n = context.l10n;
    final date = _form.date;
    if (date == null) return l10n.addToday;
    final locale = Localizations.localeOf(context).toString();
    final now = _now();
    final time = ZhangDates.formatTime(date, locale);
    if (ZhangDates.isSameDay(date, now)) return '${l10n.addToday} $time';
    final day = date.year == now.year ? DateFormat.MMMd(locale).format(date) : ZhangDates.formatDate(date, locale);
    return '$day $time';
  }

  String _issueText(EntryIssue issue, _Resolved r) {
    final l10n = context.l10n;
    return switch (issue) {
      EntryIssue.categoryMissing => l10n.addHintCategory,
      EntryIssue.subcategoryMissing => l10n.addHintSubcategory,
      EntryIssue.fundingMissing => l10n.addHintFunding,
      EntryIssue.fromMissing => l10n.addHintFrom,
      EntryIssue.toMissing => l10n.addHintTo,
      EntryIssue.sameAccount => l10n.addHintSameAccount,
      EntryIssue.amountMissing => l10n.addHintAmount,
      EntryIssue.amountNotPositive => l10n.addHintAmountPositive,
      EntryIssue.amountTooPrecise => l10n.addHintAmountDecimals(r.commodity ?? '', r.precision),
      EntryIssue.commodityMissing => l10n.addHintCommodity,
    };
  }

  Widget _bottomPanel(_Resolved r) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final notToday = _form.date != null && !ZhangDates.isSameDay(_form.date!, _now());
    final funding = r.draft.funding;
    final valid = r.issues.isEmpty;
    final boundRevision = _draftRevision;
    return Material(
      color: scheme.surfaceContainerLow,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_error case final error?)
              SaveErrorBanner(
                error: error,
                editing: _editing,
                onClose: () => setState(() => _error = null),
                onSaveAnyway: error is TransactionNeedsConfirmation
                    ? () => _submit(
                        again: error.again,
                        acceptWarnings: true,
                        boundRevision: boundRevision,
                        boundResolved: r,
                      )
                    : null,
              ),
            SizedBox(
              height: 48,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                children: [
                  ActionChip(
                    key: const Key('add.date'),
                    avatar: const Icon(Icons.event, size: 18),
                    label: Text(_dateLabel()),
                    tooltip: l10n.addDate,
                    backgroundColor: notToday
                        ? scheme.tertiaryContainer
                        : _highlightedFields.contains(TallyFilledField.date)
                        ? scheme.secondaryContainer
                        : null,
                    onPressed: _pickDate,
                  ),
                  const SizedBox(width: 8),
                  if (_form.mode != EntryMode.transfer) ...[
                    ActionChip(
                      key: const Key('add.funding'),
                      avatar: Icon(funding == null ? Icons.account_balance_wallet_outlined : categoryIcon(funding), size: 18),
                      label: Text(
                        '${_form.mode == EntryMode.income ? l10n.addFundingIncome : l10n.addFundingExpense}: '
                        '${funding == null ? l10n.addChooseAccount : r.label(funding)}',
                      ),
                      tooltip: funding,
                      backgroundColor: _highlightedFields.contains(TallyFilledField.funding)
                          ? scheme.secondaryContainer
                          : null,
                      onPressed: () => _pickFunding(r),
                    ),
                    const SizedBox(width: 8),
                  ],
                  ActionChip(
                    key: const Key('add.tags'),
                    avatar: const Icon(Icons.tag, size: 18),
                    label: Text(_form.tags.isEmpty ? l10n.addTags : _form.tags.map((t) => '#$t').join(' ')),
                    backgroundColor: _highlightedFields.contains(TallyFilledField.tags)
                        ? scheme.secondaryContainer
                        : null,
                    onPressed: () => _pickTags(r),
                  ),
                ],
              ),
            ),
            _amountRow(r),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: SizedBox(
                height: 18,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: valid
                      ? null
                      : Text(
                          _issueText(r.issues.first, r),
                          key: const Key('add.hint'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: r.issues.first == EntryIssue.amountTooPrecise ? scheme.error : scheme.onSurfaceVariant,
                          ),
                        ),
                ),
              ),
            ),
            AmountKeypad(
              showEquals: _form.amount.hasOperator,
              submitting: _submitting,
              onDigit: (d) => _key(_form.amount.inputDigit(d, precision: r.precision)),
              onDot: () => _key(_form.amount.inputDot(precision: r.precision)),
              onOperator: (op) => _key(_form.amount.inputOperator(op)),
              onBackspace: () => _key(_form.amount.backspace()),
              onClear: () => _update(
                _form.withAmount(AmountExpression.empty),
                clearedHighlights: const [TallyFilledField.amount],
              ),
              onSave: _form.amount.hasOperator || valid
                  ? () => _onSave(boundRevision, r)
                  : null,
              onSaveAndAnother: valid && !_editing
                  ? () => _onSaveAndAnother(boundRevision, r)
                  : null,
            ),
          ],
        ),
      ),
    );
  }

  Widget _amountRow(_Resolved r) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = context.zhangColors;
    final expr = _form.amount;
    final color = switch (_form.mode) {
      EntryMode.expense => colors.expense,
      EntryMode.income => colors.income,
      EntryMode.transfer => scheme.onSurface,
    };
    final commodity = r.commodity;
    final c = commodity == null ? null : r.commodities[commodity];
    final String amountText;
    if (expr.isEmpty) {
      amountText = _typed('0', c, commodity);
    } else if (expr.hasOperator) {
      amountText = r.format(expr.value!);
    } else {
      amountText = _typed(expr.tokens.single, c, commodity);
    }
    final codes = r.commodities.keys.toList()
      ..sort((a, b) => a == commodity ? -1 : (b == commodity ? 1 : a.compareTo(b)));
    final hint = _hint;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 16, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (codes.length > 1)
            PopupMenuButton<String>(
              key: const Key('add.commodity'),
              tooltip: context.l10n.addCommodity,
              initialValue: commodity,
              onSelected: (code) => _update(
                _form.withCommodity(code),
                clearedHighlights: const [TallyFilledField.commodity],
              ),
              itemBuilder: (context) => [
                for (final code in codes) PopupMenuItem(key: Key('add.commodity.$code'), value: code, child: Text(code)),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [Text(commodity ?? '…', style: theme.textTheme.titleSmall), const Icon(Icons.arrow_drop_down)],
                ),
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Text(commodity ?? '…', style: theme.textTheme.titleSmall),
            ),
          if (hint != null && expr.isEmpty && _hintFits(hint, r))
            ActionChip(
              key: const Key('add.lastAmount'),
              visualDensity: VisualDensity.compact,
              label: Text(context.l10n.addLastAmount(r.format(hint.amount!, hint.commodity))),
              onPressed: () {
                var next = _form.withAmount(AmountExpression.number(hint.amount!));
                final code = hint.commodity;
                final changedCommodity = code != null && code != commodity && r.commodities.containsKey(code);
                if (changedCommodity) next = next.withCommodity(code);
                _update(
                  next,
                  clearedHighlights: [
                    TallyFilledField.amount,
                    if (changedCommodity) TallyFilledField.commodity,
                  ],
                );
              },
            ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  height: 18,
                  child: Text(
                    expr.hasOperator ? expr.display : '',
                    key: const Key('add.expression'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                Semantics(
                  liveRegion: true,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    padding: _highlightedFields.contains(TallyFilledField.amount) ||
                            _highlightedFields.contains(TallyFilledField.commodity)
                        ? const EdgeInsets.symmetric(horizontal: 8, vertical: 2)
                        : EdgeInsets.zero,
                    decoration: _highlightedFields.contains(TallyFilledField.amount) ||
                            _highlightedFields.contains(TallyFilledField.commodity)
                        ? BoxDecoration(
                            color: scheme.secondaryContainer.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(10),
                          )
                        : null,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_hasNumericAnchorWarning)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: Icon(
                              Icons.info_outline_rounded,
                              key: const Key('tally.amount.warningIcon'),
                              size: 18,
                              color: scheme.tertiary,
                            ),
                          ),
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerRight,
                            child: Text(
                              amountText,
                              key: const Key('add.amount'),
                              maxLines: 1,
                              style: theme.textTheme.headlineLarge?.copyWith(
                                color: expr.isEmpty ? scheme.outline : color,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// The number being typed, grouped but not padded (`12.` stays `12.`).
  /// The "last amount" chip only offers an amount the currency it fills in
  /// allows: a history amount with more decimals would show an error for
  /// digits the user never typed.
  static bool _hintFits(PayeeAutofill hint, _Resolved r) {
    final amount = hint.amount;
    if (amount == null) return false;
    final code = hint.commodity;
    final commodity = code == null ? null : r.commodities[code];
    return amount.scale <= (commodity?.precision ?? r.precision);
  }

  static String _typed(String token, Commodity? c, String? code) {
    final negative = token.startsWith('-');
    final unsigned = negative ? token.substring(1) : token;
    final dot = unsigned.indexOf('.');
    final intPart = dot < 0 ? unsigned : unsigned.substring(0, dot);
    final frac = dot < 0 ? '' : unsigned.substring(dot);
    final grouped = formatDecimal(Decimal.parse(intPart.isEmpty ? '0' : intPart), precision: 0);
    final number = '$grouped$frac';
    final sign = negative ? '−' : '';
    final prefix = c?.prefix;
    if (prefix != null && prefix.isNotEmpty) return '$sign$prefix$number';
    final suffix = c?.suffix;
    if (suffix != null && suffix.isNotEmpty) return '$sign$number$suffix';
    return code == null ? '$sign$number' : '$sign$number $code';
  }
}

class _TallyUndoSnapshot {
  const _TallyUndoSnapshot({
    required this.form,
    required this.payee,
    required this.narration,
    required this.hint,
    required this.touched,
    required this.highlightedFields,
    required this.prefillChangedCount,
    required this.sentinelNotice,
    required this.hasNumericAnchorWarning,
  });

  final EntryForm form;
  final String payee;
  final String narration;
  final PayeeAutofill? hint;
  final bool touched;
  final Set<TallyFilledField> highlightedFields;
  final int prefillChangedCount;
  final TallySentinelNotice? sentinelNotice;
  final bool hasNumericAnchorWarning;
}

class _TransferAccountCard extends StatelessWidget {
  const _TransferAccountCard({
    super.key,
    required this.caption,
    required this.account,
    required this.resolved,
    this.highlighted = false,
    required this.onTap,
  });

  final String caption;
  final String? account;
  final _Resolved resolved;
  final bool highlighted;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final a = account;
    final balance = a == null ? null : resolved.openAccounts[a]?.amount.calculated;
    return Card(
      margin: EdgeInsets.zero,
      color: highlighted ? scheme.secondaryContainer.withValues(alpha: 0.45) : null,
      shape: highlighted
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: scheme.secondary.withValues(alpha: 0.55)),
            )
          : null,
      child: ListTile(
        onTap: onTap,
        leading: Icon(a == null ? Icons.account_balance_wallet_outlined : categoryIcon(a), color: scheme.primary),
        title: Text(caption, style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant)),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              a == null ? context.l10n.addChooseAccount : resolved.label(a),
              style: theme.textTheme.titleMedium?.copyWith(color: a == null ? scheme.outline : null),
            ),
            if (a != null) Text(a, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
          ],
        ),
        trailing: balance == null
            ? const Icon(Icons.chevron_right)
            : Text(
                resolved.format(balance.number, balance.commodity),
                style: theme.textTheme.bodyMedium?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
      ),
    );
  }
}
