import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'profile_providers.dart';
import 'server_profile.dart';

/// Non-reusable, synchronously revocable token identifying a single ledger
/// session opened by `LedgerSessionHost`.
///
/// When the active `ServerProfile` changes (or the host is disposed),
/// `LedgerSessionHost` synchronously calls [revoke] before scheduling the old
/// `ProviderContainer`'s post-frame disposal. Entry editors capture this token
/// when constructed or pushed and verify [isActive] across every async gap
/// (inference, `preview`, `create`/`update`, and post-save updates).
class LedgerSessionToken {
  LedgerSessionToken({this.profile}) : id = ++_nextId;

  static int _nextId = 0;

  /// Monotonically increasing session identifier (never reused).
  final int id;

  /// The server profile this session was opened against.
  final ServerProfile? profile;

  bool _active = true;

  /// Whether this session is still the active ledger session.
  bool get isActive => _active;

  /// Synchronously marks this session inactive. Idempotent.
  void revoke() {
    _active = false;
  }
}

/// Thrown when an in-flight write (`preview -> create/update`) is aborted
/// because its originating [LedgerSessionToken] was revoked mid-flight.
class LedgerSessionRevokedException implements Exception {
  const LedgerSessionRevokedException();

  @override
  String toString() => 'LedgerSessionRevokedException';
}

/// Active ledger session token. Overridden per session by `LedgerSessionHost`;
/// outside the host (standalone unit/widget tests), falls back to a
/// container-scoped token that revokes when the container disposes.
final ledgerSessionTokenProvider = Provider<LedgerSessionToken>((ref) {
  final token = LedgerSessionToken(profile: ref.watch(activeProfileProvider));
  ref.onDispose(token.revoke);
  return token;
});
