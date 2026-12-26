import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:go_router/go_router.dart';

import 'data/profiles/ledger_session_token.dart';
import 'data/profiles/profile_providers.dart';
import 'data/profiles/profile_repository.dart';
import 'data/profiles/server_profile.dart';
import 'features/tally/tally_model_manager.dart';
import 'features/tally/tally_runtime_providers.dart';
import 'router.dart';

export 'data/profiles/ledger_session_token.dart';

/// Runs the app in **ledger sessions**: one [ProviderContainer] per active
/// server profile.
///
/// All provider state lives in the session of the active profile. When the
/// active profile changes (switched, edited, deleted, or the first one added)
/// the host opens a new, empty session and disposes the old one: every
/// provider – those of today and any added later, cached or not – starts
/// from scratch for the new profile, so no screen can show or save the
/// previous ledger's accounts, payees or figures while it loads. Disposing
/// the old session closes its API client (cancelling its requests) and its
/// event stream; nothing is ever sent to the previous server again.
///
/// Inside a session the active profile is fixed ([activeProfileProvider] is
/// overridden), so a switch never makes the old session's providers refetch
/// from the new server either. The new session's client only sends the
/// version probes until `/api/info` has shown a zhang ≥ 0.2 server
/// (`serverGateProvider`, `gatedClient`).
///
/// What outlives a session: the widget tree (the [child] is moved into the
/// new session's scope, so routes, scroll positions and snackbars stay), the
/// [GoRouter] (navigation stack), the profile list ([profilesStoreProvider]:
/// one store shared by all sessions, so a profile change that completes
/// after its session ended still lands) and everything the [overrides]
/// provide (shared preferences, secret store…). Other app-wide state that
/// must survive a switch belongs in shared preferences, not in a provider.
class LedgerSessionHost extends StatefulWidget {
  const LedgerSessionHost({
    super.key,
    required this.initialProfiles,
    this.overrides = const [],
    this.retry,
    required this.child,
  });

  /// Profiles loaded before the first frame ([ProfileRepository.load]).
  final ProfilesState initialProfiles;

  /// Applied to every session. Must not override [profilesStoreProvider],
  /// [activeProfileProvider] or [routerProvider] (the host does).
  final List<Override> overrides;

  /// Retry policy of every session's container.
  final Duration? Function(int retryCount, Object error)? retry;

  /// The app (`ZhangApp`).
  final Widget child;

  @override
  State<LedgerSessionHost> createState() => _LedgerSessionHostState();
}

class _LedgerSessionHostState extends State<LedgerSessionHost> {
  late final _profiles = ValueNotifier<ProfilesState>(widget.initialProfiles)..addListener(_onProfiles);
  late final _hasProfile = ValueNotifier<bool>(widget.initialProfiles.active != null);
  late final GoRouter _router = createAppRouter(_hasProfile);
  final _tallyModelSlot = TallyModelManagerSlot();
  final _tallyRuntimeSlot = TallyRuntimeSlot();

  /// Moves the app's element tree from one session's scope to the next
  /// instead of rebuilding it.
  final _appKey = GlobalKey(debugLabel: 'ledgerSession.app');

  /// An empty container whose scope stays for the host's lifetime, above the
  /// per-session scopes. flutter_riverpod's debug check "no provider is
  /// modified while widgets build" belongs to the first scope mounted; held
  /// by a session scope it would go away with that session.
  final _outer = ProviderContainer();

  late _Session _session = _open(_profiles.value.active);

  _Session _open(ServerProfile? profile) {
    final token = LedgerSessionToken(profile: profile);
    final container = ProviderContainer(
      overrides: [
        ...widget.overrides,
        profilesStoreProvider.overrideWithValue(_profiles),
        activeProfileProvider.overrideWithValue(profile),
        ledgerSessionTokenProvider.overrideWithValue(token),
        routerProvider.overrideWithValue(_router),
        tallyModelManagerSlotProvider.overrideWithValue(_tallyModelSlot),
        tallyRuntimeSlotProvider.overrideWithValue(_tallyRuntimeSlot),
      ],
      retry: widget.retry,
    );
    return _Session(container, profile, token);
  }

  /// Ended sessions not disposed yet.
  final _ended = <ProviderContainer>{};

  void _onProfiles() {
    final active = _profiles.value.active;
    if (active == _session.profile) return;
    // Synchronously revoke the outgoing session token BEFORE opening the new
    // session or awaiting post-frame container disposal so no in-flight
    // preview/create/inference callback can cross ledger boundaries.
    _session.token.revoke();
    final old = _session.container;
    // Immediately evict the previous ledger's pinned KV system-prompt prefix
    // without unloading the 272 MB model weights so accounts never leak across
    // server profiles. If KV eviction fails, fall back to unloading so stale
    // KV state is never reused and no uncaught async error escapes.
    final slotBackend = _tallyRuntimeSlot.current?.backend;
    unawaited(
      _tallyRuntimeSlot.onLedgerProfileChanged().catchError((Object _) async {
        if (slotBackend != null) {
          try {
            await slotBackend.unload();
          } catch (_) {}
        }
      }),
    );
    if (old.exists(tallyInferenceBackendProvider)) {
      final sessionBackend = old.read(tallyInferenceBackendProvider);
      if (!identical(sessionBackend, slotBackend)) {
        unawaited(
          sessionBackend.clearKvCache().catchError((Object _) async {
            try {
              await sessionBackend.unload();
            } catch (_) {}
          }),
        );
      }
    }
    _ended.add(old);
    setState(() => _session = _open(active));
    _hasProfile.value = active != null;
    // The widgets move to the new session while this frame builds; the old
    // one goes once nothing listens to it any more.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_ended.remove(old)) old.dispose();
    });
  }

  @override
  void dispose() {
    _session.token.revoke();
    for (final container in [..._ended, _session.container]) {
      container.dispose();
    }
    _ended.clear();
    _outer.dispose();
    // Dispose runtime before model manager so before-delete hooks unregister
    // cleanly while the manager is still alive.
    _tallyRuntimeSlot.dispose();
    _tallyModelSlot.dispose();
    _profiles.dispose();
    _router.dispose();
    _hasProfile.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _outer,
    child: UncontrolledProviderScope(
      // A new scope per session (it registers with its container); the
      // GlobalKey below re-parents the app into it with its state.
      key: ObjectKey(_session.container),
      container: _session.container,
      child: KeyedSubtree(key: _appKey, child: widget.child),
    ),
  );
}

class _Session {
  _Session(this.container, this.profile, this.token);

  final ProviderContainer container;

  /// The active profile of this session (`null`: onboarding).
  final ServerProfile? profile;

  /// Non-reusable token synchronously revoked when this session ends.
  final LedgerSessionToken token;
}
