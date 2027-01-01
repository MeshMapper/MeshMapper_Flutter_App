import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../utils/build_flavor.dart';
import '../../utils/debug_logger_io.dart';
import '../portal_account_service.dart';
import '../portal_token_store.dart';
import '../server_config.dart';
import 'android_proof.dart';
import 'apple_proof.dart';
import 'auth_store.dart';
import 'enrollment_client.dart';
import 'models.dart';
import 'native_keys.dart';

class RecordingKeyUnavailable implements Exception {
  const RecordingKeyUnavailable();
}

enum StartChoice { retry, offline, online }

/// What the driver was doing when verification was requested.
enum VerificationAction { connect, checkZone, goOnline, upload, recheck }

class Grant {
  Grant._(this.audience, this.keyAlias, this.provider, this.credentials,
      this.expiresAt);

  final String audience;
  final String keyAlias;
  final AuthProvider provider;
  final AuthGrant credentials;
  final DateTime expiresAt;

  String get installId => credentials.installId;
  int get generation => credentials.generation;
  List<AuthScope> get scopes => credentials.scopes;
  String get accessToken => credentials.accessToken;
}

typedef VerificationPrompt = Future<StartChoice?> Function(
    GrantFailure failure);

/// A renewal cannot change the key or owner. When its generation has
/// been superseded only a fresh, explicit authentication may continue.
class _SupersededRenewal extends GrantFailure {
  const _SupersededRenewal(super.status, this.epoch);
  final int epoch;
}

/// Owns exactly one store handle for one selection of a server. It has
/// no authority to start drives, update transmit clocks or drain queues.
class GrantCoordinator extends ChangeNotifier {
  GrantCoordinator({
    required this.store,
    required this.platform,
    required this.portal,
    required this.build,
    this.personalBuild = personalClientBuild,
    EnrollmentClient? client,
    DateTime Function()? now,
    NativeKeys keys = const NativeKeys(),
  })  : _client = client ?? EnrollmentClient(store.server),
        _now = now ?? DateTime.now,
        _keys = keys {
    portal.onUploadSignOut = signOutUpload;
    portal.onUploadCallback = _callback;
    portal.onInitialUpload = _initialUpload;
    portal.onRejectedUpload = _rejectedUpload;
    _restoredConsent = awaitingConsent;
    final ref = _journal['portalFallback'];
    if (platform == AuthPlatform.android &&
        ref is String &&
        ref.startsWith('check.')) {
      unawaited(_restoreDetail(ref));
    }
  }

  (String, VerificationDetail)? _detail;

  VerificationDetail? get verificationDetail {
    if (personalCheckUnsupported) return _event?.detail;
    final cached = _detail;
    if (cached == null ||
        status != AuthStatus.verificationUnsupported ||
        cached.$1 != _journal['portalFallback']) {
      return null;
    }
    return cached.$2;
  }

  Future<void> _restoreDetail(String ref) async {
    final value = await SecureTokenStore().readVerificationDetail(store.server);
    if (!current ||
        ref != _journal['portalFallback'] ||
        value == null ||
        !value.startsWith('$ref:')) {
      return;
    }
    final detail = VerificationDetail.parse(value.substring(ref.length + 1));
    if (detail == null) return;
    _detail = (ref, detail);
    notifyListeners();
  }

  final AuthStore store;
  final AuthPlatform platform;
  final PortalAccountService portal;
  final String build;
  final bool personalBuild;
  final EnrollmentClient _client;
  final NativeKeys _keys;
  final DateTime Function() _now;
  final _revision = ServerConfig.revision.value;
  Future<void> _tail = Future.value();
  Future<Grant>? _renewal;
  (int, String?, int?, AuthProvider?)? _renewing;
  String? _radioSession;
  String? get radioSession => _radioSession;
  Future<void>? _pendingWrite;
  bool _missing = false;
  Grant? _grant;
  int _epoch = 0;
  int get authorityEpoch => _epoch;
  int _busy = 0;
  bool _closed = false;
  GrantFailure? _event;
  AndroidKeyRetry? get androidKeyRetry =>
      _hold == null ? _event?.androidKeyRetry : null;
  int _noticeRevision = 0;

  /// Only a request started after a transient failure can dismiss its notice.
  /// Never change the retry deadline, grant or persisted access decision here.
  void Function()? onMappingRecovery(Grant grant) {
    final notice = _event;
    if (notice == null || !_transient(notice.status) || retryAfter != null) {
      return null;
    }
    final revision = _noticeRevision;
    return () {
      if (revision != _noticeRevision ||
          _event != notice ||
          _hold != null ||
          retryAfter != null ||
          !usable(grant)) {
        return;
      }
      _event = null;
      notifyListeners();
    };
  }

  bool get busy => _busy > 0;
  bool get current =>
      !_closed &&
      store.isOpen &&
      _revision == ServerConfig.revision.value &&
      store.server == ServerConfig.environment &&
      _client.server == store.server;
  InstallationState? get _state => current ? store.state : null;
  Map<String, Object> get _journal => _state?.journal ?? const {};
  int get _seconds => _now().millisecondsSinceEpoch ~/ 1000;
  AuthProvider get _verified =>
      platform == AuthPlatform.ios ? AuthProvider.apple : AuthProvider.android;
  bool get personal => _state?.provider == AuthProvider.portal;
  bool get awaitingConsent =>
      _journal['pair'] != null &&
      _journal['code'] == null &&
      _journal['envelope'] == null;
  String? get accountName => _journal['confirmedOwnerId'] == null
      ? null
      : _journal['account'] as String?;

  /// Unknown is not evidence for either operation. Keep both explicit
  /// browser choices available. The server always checks actual ownership.
  bool? get sameAccount {
    if (_sessionMatches) return true;
    final owner = _journal['confirmedOwnerId'];
    final signedIn = portal.uploadAccount;
    return owner == null || signedIn == null ? null : owner == signedIn.id;
  }

  bool get hasApplication =>
      _state?.approvalId != null || _state?.requestId != null;
  bool get enrolled => _state?.installId != null;
  bool get _sessionMatches =>
      portal.uploadSession != null &&
      _journal['session'] == portal.uploadSession;
  bool get _personalExchange => _journal['method'] == AuthProvider.portal.wire;
  bool get needsRecovery =>
      _state?.pendingOperation != null && !awaitingConsent;

  // The v1 marker identifies the attempted upgrade. Its saved refusal
  // determines whether the server needs the owner or the platform again.
  bool get _upgradeHeld => _journal['retryUpgrade'] == 1;

  bool get canManageApplication =>
      personal &&
      hasApplication &&
      _state?.pendingOperation == null &&
      !_upgradeHeld &&
      {null, AuthStatus.approvalPending, AuthStatus.signInRequired}
          .contains(_hold);

  /// A held personal approval can outlive its portal session. An upgrade
  /// can also fail the server's checks on the existing installation and
  /// account. Only the same owner may present that approval again.
  bool get requiresReauthentication =>
      personal &&
      hasApplication &&
      _state?.pendingOperation == null &&
      switch (_hold) {
        AuthStatus.signInRequired ||
        AuthStatus.accountSuspended ||
        AuthStatus.installRevoked =>
          !_upgradeHeld || enrolled && _state!.approvalId != null,
        AuthStatus.updateRequired ||
        AuthStatus.buildBlocked ||
        AuthStatus.proofInvalid =>
          !_upgradeHeld && !_sessionMatches,
        _ => false,
      };

  bool get keyMissing =>
      _missing &&
      !_uncertain &&
      _state?.proposedRequestKeyAlias == null &&
      {null, AuthStatus.signInRequired, AuthStatus.approvalPending}
          .contains(_hold);
  bool get _uncertain =>
      _journal['envelope'] != null || _journal['recoveryOnly'] == 1;

  /// An update or a blocked build is a verdict on the build that was
  /// refused. A different build, such as the update itself, asks again.
  static const _buildHolds = {
    AuthStatus.updateRequired,
    AuthStatus.buildBlocked
  };

  bool _staleHold(Map<String, Object> journal) =>
      _buildHolds.any((status) => status.name == journal['hold']) &&
      journal['holdBuild'] != build;

  /// The journal fields that keep [hold], with the build it applies to.
  Map<String, Object?> _holding(AuthStatus hold) => {
        'hold': hold.name,
        'holdBuild': _buildHolds.contains(hold) ? build : null,
      };

  AuthStatus? get _hold {
    final status = _staleHold(_journal) ? null : _journal['hold'];
    if (personal &&
        hasApplication &&
        !_sessionMatches &&
        (status == null || status == AuthStatus.approvalPending.name)) {
      return AuthStatus.signInRequired;
    }
    return status == null ? null : AuthStatus.values.byName(status as String);
  }

  AuthStatus? get status => _hold ?? _event?.status;

  // An optional upgrade can fail without revoking the existing approval.
  bool get personalCheckUnsupported =>
      personal &&
      enrolled &&
      _state?.approvalId != null &&
      _hold == null &&
      _event?.status == AuthStatus.verificationUnsupported;

  /// The server refused a proof and dated its reply more than the proof
  /// window away from this phone's clock, which explains the refusal. Known
  /// only until the next change of authority or restart, and never for any
  /// other refusal.
  bool get clockOff =>
      _clockOffAt == _epoch && status == AuthStatus.proofInvalid;
  int? _clockOffAt;
  Duration? get retryAfter {
    final until = _journal['retry'] as int?;
    final remaining = until == null ? 0 : until - _now().millisecondsSinceEpoch;
    return remaining > 0 ? Duration(milliseconds: remaining) : null;
  }

  bool get canConsent => current && !busy && _canApply;
  bool get _canApply =>
      _state?.pendingOperation == null &&
      (_hold == AuthStatus.verificationUnsupported ||
          _hold == AuthStatus.deviceUnsupported ||
          _hold == AuthStatus.androidKeyFailed &&
              platform == AuthPlatform.android &&
              !enrolled &&
              !personal &&
              !hasApplication ||
          _hold == AuthStatus.consentWithdrawn ||
          personal &&
              !hasApplication &&
              (_hold == null || _hold == AuthStatus.signInRequired) ||
          personalBuild && _state == null);

  bool owns(Grant grant) =>
      current &&
      identical(_grant, grant) &&
      grant.audience == store.audience &&
      grant.keyAlias == _state?.requestKeyAlias &&
      grant.generation == _state?.generation &&
      (grant.provider != AuthProvider.portal || _sessionMatches);

  bool sameOwner(Grant grant) =>
      current &&
      grant.installId == _state?.installId &&
      grant.provider == _state?.provider &&
      grant.credentials.approvalId == _state?.approvalId &&
      (!personal || _sessionMatches);

  bool usable(Grant grant) => owns(grant) && _now().isBefore(grant.expiresAt);

  // A saved install ID survives restarts and remote revocations. Only a
  // recent grant is evidence of a successful check in this app session.
  bool get hasMappingGrant {
    final grant = _grant;
    return grant != null &&
        usable(grant) &&
        grant.scopes.contains(AuthScope.mapping);
  }

  /// The enrolled installation with its method, approval and key generation,
  /// as every grant of it carries them. Null while nothing is enrolled or
  /// this coordinator is not the current one: unknown, never "changed".
  ({
    String audience,
    String installId,
    AuthProvider provider,
    String? approvalId,
    int generation
  })? get enrollment {
    final state = _state;
    final id = state?.installId;
    if (state == null || id == null) return null;
    return (
      audience: store.audience,
      installId: id,
      provider: state.provider,
      approvalId: state.approvalId,
      generation: state.generation,
    );
  }

  void _check(int epoch) {
    if (!current || epoch != _epoch) throw unavailable;
  }

  DateTime _clock(int epoch) {
    _check(epoch);
    return _now();
  }

  /// Serialize complete transactions, including native work and acknowledgement.
  Future<T> _exclusive<T>(Future<T> Function(int) action) {
    final epoch = _epoch;
    _busy++;
    final work = _tail.then((_) async {
      _check(epoch);
      try {
        final result = await action(epoch);
        _check(epoch);
        return result;
      } on RecordingKeyUnavailable {
        rethrow;
      } on NativeKeyException catch (failure) {
        _check(epoch);
        debugLog('[AUTH] native key failure=${failure.failure.name}');
        _missing = failure.failure == NativeKeyFailure.missing;
        final problem = platform == AuthPlatform.android &&
                failure.failure == NativeKeyFailure.unavailable
            ? GrantFailure(AuthStatus.verificationUnavailable,
                androidKeyRetry: failure.retry ?? AndroidKeyRetry.later)
            : unavailable;
        _event = problem;
        throw problem;
      } on GrantFailure catch (failure) {
        // A synchronous refusal invalidates this epoch before persisting its
        // hold. Preserve the typed refusal for the initiating UI.
        debugLog('[AUTH] verification status=${failure.status.name}');
        if (current && epoch == _epoch) {
          _event = failure;
        }
        rethrow;
      } catch (error) {
        // Never stringify an exception. It can include raw verification data.
        final reason = switch (error) {
          FormatException() => 'invalid response or stored data',
          AuthStoreException() => 'storage failure=${error.failure.name}',
          _ => 'unexpected verification failure',
        };
        debugLog('[AUTH] $reason');
        if (current && _epoch == epoch) _event = unavailable;
        throw unavailable;
      }
    }).whenComplete(() {
      _busy--;
      if (!_closed) notifyListeners();
    });
    _tail = work.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return work;
  }

  Future<void> _save(int epoch, InstallationState? next) async {
    _check(epoch);
    final write = _pendingWrite = store.replace(next, basedOn: store.state);
    try {
      await write;
    } finally {
      if (identical(write, _pendingWrite)) _pendingWrite = null;
    }
    _check(epoch);
  }

  Future<void> _patch(int epoch, Map<String, Object?> edits,
      {AuthOperation? recovery,
      bool clearRecovery = false,
      AppleKeyInfo? apple}) async {
    _check(epoch);
    final state = store.state!;
    final journal = {...state.journal};
    edits.forEach((key, value) {
      if (value == null) {
        journal.remove(key);
      } else {
        journal[key] = value;
      }
    });
    await _save(
        epoch,
        state.checkpoint(
            journal: journal,
            operation: state.pendingOperation,
            proposed: state.proposedRequestKeyAlias,
            recovery:
                clearRecovery ? null : recovery ?? state.recoveryOperation,
            apple: apple));
  }

  Map<String, Object> _confirmed(InstallationState state) {
    final stale = _staleHold(state.journal);
    return {
      for (final key in [
        'session',
        'account',
        'confirmedOwnerId',
        'portalFallback',
        'retryUpgrade',
        'hold',
        'holdBuild',
        'due',
        'build',
        'retry'
      ])
        if (state.journal.containsKey(key) &&
            !(stale && (key == 'hold' || key == 'holdBuild')))
          key: state.journal[key]!,
    };
  }

  void _backoff() {
    if (retryAfter case final delay?) {
      debugLog('[AUTH] local backoff ${delay.inSeconds}s remaining');
      throw GrantFailure(AuthStatus.rateLimited, retryAfter: delay);
    }
  }

  int get nowSeconds => _seconds;

  /// Bind under the current installation without replacing a renewal,
  /// rotation or consent checkpoint. The native peer validates the pending
  /// operation and the original recording key before signing E.
  Future<Map<String, dynamic>> bindRecording(Grant grant, String alias,
          String id, String digest, String thumbprint) =>
      _exclusive((epoch) async {
        _backoff();
        final state = _state;
        if (state == null ||
            !usable(grant) ||
            state.pendingOperation != null ||
            !grant.scopes.contains(AuthScope.mapping)) {
          throw unavailable;
        }
        final op = _operation(AuthPurpose.firstBinding, {
          'recording_id': id,
          'manifest_hash': digest,
          'recording_key_thumbprint': thumbprint,
        });
        await _save(
            epoch, state.checkpoint(journal: state.journal, operation: op));
        Duration? delay;
        try {
          final challenge = await _client.challenge(op, state.provider,
              state.installId, state.generation, () => _clock(epoch));
          _check(epoch);
          if (challenge.generation != state.generation) throw unavailable;
          final key =
              await _keys.readRequestKey(store.audience, state.requestKeyAlias);
          _check(epoch);
          final Uint8List signature;
          try {
            signature = await _keys.sign(
                alias, challenge.evidenceBytes(op, key.jwk),
                purpose: SignaturePurpose.firstBinding);
          } on NativeKeyException catch (e) {
            if (e.failure == NativeKeyFailure.missing ||
                e.failure == NativeKeyFailure.denied) {
              throw const RecordingKeyUnavailable();
            }
            throw unavailable;
          }
          _check(epoch);
          if (!usable(grant) || challenge.expiresAt <= _seconds) {
            throw unavailable;
          }
          return <String, dynamic>{
            'challenge': challenge.toJson(),
            'operation': op.toJson(),
            'request_key_thumbprint': key.jwk.thumbprint,
            'signature': authBase64Url(signature),
          };
        } on GrantFailure catch (failure) {
          // Persist the server's delay with the restored state below, so a
          // retry or restart cannot request another challenge early.
          if (_transient(failure.status)) delay = failure.retryAfter;
          rethrow;
        } finally {
          if (current && _epoch == epoch && _state?.pendingOperation == op) {
            await _save(epoch, state);
            if (delay != null) {
              final until = _now().add(delay).millisecondsSinceEpoch;
              await _patch(
                  epoch, {'retry': max(until, _journal['retry'] as int? ?? 0)});
            }
          }
        }
      });

  Future<Grant> requireGrant(AuthScope scope) => _refresh(scope, manual: false);

  Future<Grant> _refresh(AuthScope scope,
      {required bool manual, bool fresh = false}) async {
    if (scope == AuthScope.regionRead) throw invalidProof;
    _backoff();
    if (!current) throw unavailable;
    final held = _hold;
    if (!manual && held != null) {
      debugLog('[AUTH] local hold=${held.name}');
      throw GrantFailure(held);
    }
    Grant? cached() {
      if (fresh) return null;
      final active = _grant;
      return active != null && usable(active) && active.scopes.contains(scope)
          ? active
          : null;
    }

    final existing = cached();
    if (existing != null && !needsRecovery) return existing;
    final identity =
        (_epoch, _state?.installId, _state?.generation, _state?.provider);
    if (_renewing != identity || _renewal == null) {
      _renewing = identity;
      final pending = _exclusive((epoch) async {
        final active = cached();
        if (active != null && !needsRecovery) return active;
        return _require(epoch, manual: manual);
      });
      _renewal = pending.whenComplete(() {
        if (_renewing == identity) _renewal = null;
      });
    }
    final Grant grant;
    try {
      grant = await _renewal!;
    } on _SupersededRenewal catch (failure) {
      if (!manual || personal || !current || _epoch != failure.epoch) rethrow;
      // The user already requested fresh proof. Join the new authority's
      // flight instead of requiring a second tap for the same decision.
      return _refresh(scope, manual: true, fresh: fresh);
    }
    if (!usable(grant) || !grant.scopes.contains(scope)) throw invalidProof;
    return grant;
  }

  /// Only an explicit action and a second native lookup may retire an
  /// irrecoverably lost key. A locked device and a lost response do not qualify.
  Future<void> startFreshInstallation() => _exclusive((epoch) async {
        _backoff();
        if (!keyMissing) throw invalidProof;
        try {
          await _keys.readRequestKey(store.audience, _state!.requestKeyAlias);
          _missing = false;
          throw unavailable;
        } on NativeKeyException catch (failure) {
          if (failure.failure != NativeKeyFailure.missing) rethrow;
        }
        await _save(epoch, null);
        _grant = null;
        _event = null;
        _missing = false;
      });

  /// Explicit retry after review or restoration. It never resumes a drive.
  Future<Grant> verifyAgain({bool rotate = false, bool fresh = false}) => rotate
      ? _exclusive((epoch) => _require(epoch, manual: true, rotate: true))
      : _refresh(AuthScope.mapping, manual: true, fresh: fresh);

  Future<StartChoice?> authorizeStart({
    required VerificationPrompt prompt,
    required bool Function() current,
    Duration timeout = const Duration(seconds: 20),
    bool allowOffline = true,
  }) async {
    var manual = false;
    while (current() && this.current) {
      try {
        debugLog(
            '[AUTH] ${store.server.name} start verification manual=$manual');
        final grant =
            await (manual ? verifyAgain() : requireGrant(AuthScope.mapping))
                .timeout(timeout, onTimeout: () {
          debugLog('[AUTH] start timeout after ${timeout.inMilliseconds}ms');
          throw unavailable;
        });
        if (!grant.scopes.contains(AuthScope.mapping)) throw invalidProof;
        if (!current() || !usable(grant)) return null;
        debugLog('[AUTH] access granted');
        return StartChoice.online;
      } on GrantFailure catch (failure) {
        if (!current() || _closed) return null;
        debugLog('[AUTH] start paused=${failure.status.name}');
        final choice = await prompt(failure);
        debugLog('[AUTH] start choice=${choice?.name ?? 'none'}');
        if (!current() || _closed) return null;
        if (choice == StartChoice.offline && allowOffline) return choice;
        if (choice != StartChoice.retry || retryAfter != null) return null;
        manual = true;
      }
    }
    return null;
  }

  String _id() {
    final rng = Random.secure();
    return authBase64Url(List.generate(16, (_) => rng.nextInt(256)));
  }

  AuthOperation _operation(AuthPurpose purpose,
          [Map<String, Object> inputs = const {}]) =>
      AuthOperation.fromJson({
        'environment': store.server.name,
        'platform': platform.name,
        'action': purpose.action,
        'op_id': _id(),
        ...inputs
      });

  String _alias([NativeKeyKind kind = NativeKeyKind.request]) =>
      NativeKeyAlias.reserve(store.audience, kind);

  Future<Grant> _require(int epoch,
      {bool manual = false, bool rotate = false}) async {
    _backoff();
    if (awaitingConsent) throw const GrantFailure(AuthStatus.signInRequired);
    final held = _hold;
    if (manual && _upgradeHeld) rotate = true;
    if (held != null) {
      // Recovery resolves an already-authorized operation. It cannot
      // substitute for a new browser decision or an administrator review.
      final interactive = held == AuthStatus.signInRequired ||
          held == AuthStatus.consentWithdrawn ||
          personal && held == AuthStatus.installRevoked;
      if (!manual ||
          interactive && !needsRecovery ||
          held == AuthStatus.approvalDeclined ||
          held == AuthStatus.accountSuspended && !needsRecovery) {
        throw GrantFailure(held);
      }
    }
    if (_state?.pendingOperation != null) {
      if (manual && _journal['staleDenial'] == 1) {
        return _reverifyAndroid(epoch);
      }
      final pending = _state!.pendingOperation!;
      final unsentEnrollment = pending.purpose == AuthPurpose.enroll &&
          _method == AuthProvider.android &&
          !enrolled &&
          !_uncertain;
      final expiry = unsentEnrollment ? _original?.expiresAt : null;
      if (expiry != null && expiry <= _seconds) {
        // No envelope left the phone. Fall through to reserve a fresh
        // operation and alias now, without spending a retry on stale proof.
        debugLog('[AUTH] replacing expired unsent Android enrollment');
      } else if (pending.purpose == AuthPurpose.firstBinding) {
        // No admission can have started until this signing checkpoint
        // cleared. Any dispatched statement lives with the recording.
        await _save(epoch, _state!.checkpoint(journal: _journal));
      } else {
        return _run(epoch);
      }
    }
    if (personal && (!_sessionMatches || !hasApplication) && !rotate ||
        _state == null && personalBuild) {
      throw const GrantFailure(AuthStatus.signInRequired);
    }
    final state = _state;
    if (state == null || !enrolled && !personal) {
      final op = _operation(AuthPurpose.enroll);
      await _save(
          epoch,
          InstallationState(
              requestKeyAlias: _alias(),
              provider: _verified,
              pendingOperation: op,
              journal: {
                'method': _verified.wire,
                'signedBuild': build,
                if (_journal['generationFailed'] case final failure?)
                  'generationFailed': failure,
                if (_verified == AuthProvider.apple)
                  'reserveApple': _alias(NativeKeyKind.apple),
              }));
    } else {
      final due = state.journal['due'] as int?;
      final refreshAndroid = state.provider == AuthProvider.android &&
          AndroidProof.needsRotation(
              now: _now(),
              evidenceDue: due == null
                  ? null
                  : DateTime.fromMillisecondsSinceEpoch(due * 1000),
              updated: build != state.journal['build']);
      final pending = state.requestId != null;
      final replace = rotate || refreshAndroid;
      if (replace && (!enrolled || pending)) throw invalidProof;
      final provider = replace ? _verified : state.provider;
      final key = replace
          ? await _keys.readRequestKey(store.audience, state.requestKeyAlias)
          : null;
      _check(epoch);
      final op = replace
          ? _operation(AuthPurpose.rotate, {
              'old_key_thumbprint': key!.jwk.thumbprint,
              if (provider == AuthProvider.apple && state.appleKeyId == null)
                'apple_attestation': 'initial',
            })
          : pending
              ? _operation(
                  AuthPurpose.collect, {'request_id': state.requestId!})
              : _operation(AuthPurpose.renew,
                  {if (personal) 'approval_id': state.approvalId!});
      await _save(
          epoch,
          state.checkpoint(
              operation: op,
              proposed: replace ? _alias() : null,
              journal: {
                ..._confirmed(state),
                'method': provider.wire,
                'signedBuild': build,
                if (provider == AuthProvider.apple && state.appleKeyId == null)
                  'reserveApple': _alias(NativeKeyKind.apple),
              }));
    }
    return _run(epoch);
  }

  /// Preserve the diagnostic through the browser visit. It does not affect eligibility.
  InstallationState _personalBase(String alias) {
    final fallback = switch (_hold) {
      AuthStatus.deviceUnsupported => 'device_unsupported',
      AuthStatus.androidKeyFailed =>
        _journal['portalFallback'] ?? 'android_key_failed',
      _ when _state == null && personalBuild => 'personal_build',
      _ => _journal['portalFallback'],
    };
    return InstallationState(
        requestKeyAlias: alias,
        provider: AuthProvider.portal,
        journal: {if (fallback != null) 'portalFallback': fallback});
  }

  bool get canCombineSignIn =>
      current &&
      _canApply &&
      !_missing &&
      !_uncertain &&
      !enrolled &&
      !hasApplication &&
      !personal;

  // Reopening the browser after a cancellation can reuse the unsubmitted
  // plain key. An intervening automatic verification changes the source alias.
  ({String? source, String alias})? _preparedUpload;

  late bool _restoredConsent;
  bool? _uploadReturn;

  // Only a validated browser return can request a result page. A running
  // app already has one on its navigation stack.
  bool get hasUploadReturn => current && !busy && _uploadReturn != null;

  bool? takeUploadReturn() {
    if (!hasUploadReturn) return null;
    final fromConnect = _uploadReturn;
    _uploadReturn = null;
    return fromConnect;
  }

  Future<void> beginUploadSignIn({bool fromConnect = false}) =>
      _exclusive((epoch) async {
        _backoff();
        if (!canCombineSignIn || portal.isSignedIn) throw invalidProof;
        final source = _state?.requestKeyAlias;
        final prepared = _preparedUpload;
        final alias = prepared != null && prepared.source == source
            ? prepared.alias
            : _alias();
        final key =
            await _keys.createRequestKey(store.audience, null, alias: alias);
        _check(epoch);
        if (portal.isSignedIn) throw invalidProof;
        _preparedUpload = (source: source, alias: alias);
        final upload = PendingUpload(
            PendingPkce.upload(_now(), fromConnect: fromConnect),
            alias, key.jwk.thumbprint, source);
        if (!await portal.beginSignIn(upload: upload)) throw unavailable;
      });

  void _rejectedUpload(PendingUpload upload) {
    // An invalid code can also mean the proposed key is already registered.
    // Never retry that key or replace an enrolled key. The driver must start
    // a fresh browser request.
    if (_preparedUpload?.alias == upload.alias) _preparedUpload = null;
  }

  Future<void> _initialUpload(
          PendingUpload upload, String consent, String proposal, String code) =>
      _exclusive((epoch) async {
        // A different verification may have completed while the browser
        // was open. Leave its result and any pending operation untouched.
        if (!canCombineSignIn || _state?.requestKeyAlias != upload.sourceAlias) {
          return;
        }
        _backoff();
        final session = portal.uploadSession;
        if (session == null || !upload.pair.acceptsUpload(upload.pair.state, _now())) {
          throw invalidProof;
        }
        final key = await _keys.readRequestKey(store.audience, upload.alias);
        _check(epoch);
        if (key.jwk.thumbprint != upload.thumbprint ||
            portal.uploadSession != session) {
          throw invalidProof;
        }
        final restored = _preparedUpload == null;
        _preparedUpload = null;
        final base = _personalBase(upload.alias);
        final op =
            _operation(AuthPurpose.portalConsent, {'consent_id': consent});
        await _saveConsent(epoch, base, op, upload.pair, session, proposal,
            code: code);
        if (restored) _uploadReturn = upload.pair.fromConnect;
        _grant = null;
        notifyListeners();
        await _run(epoch);
      });

  Future<void> _saveConsent(int epoch, InstallationState base, AuthOperation op,
      PendingPkce pair, String session, String? proposal,
      {String? proposed, String? code}) async {
    await _save(
        epoch,
        base.checkpoint(operation: op, proposed: proposed, journal: {
          ..._confirmed(base),
          'method': AuthProvider.portal.wire,
          'pair': jsonEncode(pair.toJson()),
          'pendingSession': session,
          if (code != null) ...{'code': code, 'codeUntil': _seconds + 300},
          if (portal.uploadAccount case final account?) ...{
            'applicant': account.username,
            'confirmedApplicantId': account.id,
          },
          if (proposal != null) 'proposal': proposal,
        }));
  }

  /// Only a user action can open a consent request. The management bearer
  /// and authorization code travel to different endpoints.
  Future<void> beginConsent(AuthPurpose purpose,
          {bool confirmedReplacement = false, bool fromConnect = false}) =>
      _exclusive((epoch) async {
        _backoff();
        final session = portal.uploadSession;
        if (session == null) {
          throw const GrantFailure(AuthStatus.signInRequired);
        }
        final state = _state;
        final initial = purpose == AuthPurpose.portalConsent;
        final rotating = purpose == AuthPurpose.rotate;
        final returning = purpose == AuthPurpose.portalReauth;
        final canManage = canManageApplication;
        final allowed = switch (purpose) {
          AuthPurpose.portalConsent => _canApply,
          AuthPurpose.portalReauth =>
            (canManage || requiresReauthentication) && sameAccount != false,
          AuthPurpose.portalReplace => canManage && confirmedReplacement,
          AuthPurpose.rotate =>
            canManage && state?.approvalId != null && sameAccount != false,
          _ => false,
        };
        if (_uncertain || state?.pendingOperation != null || !allowed) {
          throw invalidProof;
        }
        final fresh = initial && !enrolled && !personal;
        final base = fresh ? _personalBase(_alias()) : state!;
        if (fresh) await _save(epoch, base);
        final proposed = rotating ? _alias() : null;
        final alias = proposed ?? base.requestKeyAlias;
        final key = (fresh ||
                rotating ||
                initial && !enrolled && !hasApplication)
            ? await _keys.createRequestKey(store.audience, null, alias: alias)
            : await _keys.readRequestKey(store.audience, alias);
        _check(epoch);
        final previous = rotating
            ? await _keys.readRequestKey(store.audience, base.requestKeyAlias)
            : null;
        _check(epoch);
        final references = <String, String>{
          if (!initial)
            (returning && base.installId == null
                ? 'request_id'
                : 'approval_id'): (base.approvalId ?? base.requestId)!,
        };
        final pair = PendingPkce.upload(_now(), fromConnect: fromConnect);
        if (portal.uploadSession != session) throw unavailable;
        final started = await portal.startUploadConsent({
          'purpose': purpose.wire,
          'install_id_or_empty': base.installId ?? '',
          'thumbprint': key.jwk.thumbprint,
          ...references,
        }, pair).onError<GrantFailure>((failure, stack) async {
          if (_transient(failure.status)) {
            await _remember(epoch, failure);
          }
          throw failure;
        });
        _check(epoch);
        if (portal.uploadSession != session) throw unavailable;
        final op = _operation(purpose, {
          ...references,
          'consent_id': started.consentId,
          if (previous != null) 'old_key_thumbprint': previous.jwk.thumbprint,
        });
        await _saveConsent(epoch, base, op, pair, session, started.proposal,
            proposed: proposed);
        _restoredConsent = false;
        if (!await portal.openUploadConsent(pair.state)) {
          await _cancel(epoch);
          throw unavailable;
        }
      });

  Future<void> cancelConsent() => _exclusive(_cancel);

  Future<void> _cancel(int epoch) async {
    if (!awaitingConsent) return;
    final state = _state!;
    await _save(epoch, state.checkpoint(journal: _confirmed(state)));
  }

  Future<bool> _callback(String nonce, String? code) async {
    if (!awaitingConsent) return false;
    return _exclusive((epoch) async {
      if (!awaitingConsent) return false;
      final pair = PendingPkce.fromJson(jsonDecode(_journal['pair'] as String));
      if (pair == null || pair.state != nonce) return false;
      if (code == null ||
          !pair.acceptsUpload(nonce, _now()) ||
          portal.uploadSession != _journal['pendingSession']) {
        await _cancel(epoch);
        return true;
      }
      _grant = null;
      await _patch(epoch, {'code': code, 'codeUntil': _seconds + 300});
      if (_restoredConsent) _uploadReturn = pair.fromConnect;
      await _run(epoch);
      return true;
    });
  }

  Future<void> signOutUpload() async {
    _uploadReturn = null;
    if (!personal && !_personalExchange) return;
    _epoch++;
    _grant = null;
    _event = const GrantFailure(AuthStatus.signInRequired);
    if (!_closed) notifyListeners();
    // Do not wait for a network exchange to invalidate a local sign-in.
    // If it committed, recovery must resolve that operation before reauth.
    final epoch = _epoch;
    try {
      await _pendingWrite;
      _check(epoch);
      if (_personalExchange && !_uncertain) {
        final base = _state!;
        await _save(epoch, base.checkpoint(journal: _confirmed(base)));
      }
      if (personal && (hasApplication || _uncertain) || _personalExchange) {
        final previous = _staleHold(_journal) ? null : _journal['hold'];
        await _patch(epoch, {
          if (previous == null || previous == AuthStatus.approvalPending.name)
            ..._holding(AuthStatus.signInRequired),
          'session': null,
        });
      }
    } catch (_) {
      // A failed compare-and-swap invalidates the store. Reopening also
      // requires a matching portal session before any personal renewal.
    }
    if (!_closed) notifyListeners();
  }

  /// Pass the exact grant used by the request. A late 401 must not
  /// invalidate the successor shared by a concurrent sender.
  ///
  /// [clockOff] says the refused request showed the phone's clock outside
  /// the proof window. It changes what the driver is told, never the hold.
  Future<void> handleStatus(AuthStatus status,
      {Grant? forGrant,
      Duration? retryAfter,
      String? sessionId,
      bool clockOff = false}) async {
    if (!current || forGrant != null && !owns(forGrant)) return;
    if (status == AuthStatus.grantExpired) {
      _grant = null;
      return;
    }
    if (status == AuthStatus.radioRevoked) {
      if (sessionId == null) return;
      final previous = _event;
      _radioSession = sessionId;
      _event = GrantFailure(status);
      notifyListeners();
      _radioSession = null;
      if (_event?.status == status) _event = previous;
      return;
    }
    if (status == AuthStatus.sessionExpired ||
        status == AuthStatus.sessionRevoked ||
        status == AuthStatus.operationConflict) {
      return;
    }
    if (!personal &&
        {
          AuthStatus.signInRequired,
          AuthStatus.consentWithdrawn,
          AuthStatus.accountSuspended,
          AuthStatus.approvalDeclined
        }.contains(status)) {
      return;
    }
    if (status == AuthStatus.verificationUnsupported) {
      status = AuthStatus.proofInvalid;
    }
    final failure = GrantFailure(status, retryAfter: retryAfter);
    if (_transient(status)) {
      _noticeRevision++;
      _event = failure;
      notifyListeners();
    } else {
      _clockOffAt =
          clockOff && status == AuthStatus.proofInvalid ? _epoch + 1 : null;
      _invalidate(status);
    }
    await _exclusive((epoch) => _remember(epoch, failure));
  }

  int _invalidate(AuthStatus status) {
    _epoch++;
    _grant = null;
    _event = GrantFailure(status);
    notifyListeners();
    return _epoch;
  }

  bool _transient(AuthStatus status) =>
      status == AuthStatus.rateLimited ||
      status == AuthStatus.verificationUnavailable;

  Future<void> _remember(int epoch, GrantFailure failure) async {
    _check(epoch);
    if (_state == null) return;
    if (_transient(failure.status)) {
      if (failure.retryAfter case final delay?) {
        final until = _now().add(delay).millisecondsSinceEpoch;
        await _patch(
            epoch, {'retry': max(until, _journal['retry'] as int? ?? 0)});
      }
      return;
    }
    // A refused upgrade already invalidated its grant. A later mapping
    // status cannot turn a platform refusal into a browser sign-in.
    if (_upgradeHeld) return;
    _grant = null;
    await _patch(epoch, _holding(failure.status));
  }

  @override
  void dispose() {
    _closed = true;
    _epoch++;
    _grant = null;
    if (portal.onUploadSignOut == signOutUpload) portal.onUploadSignOut = null;
    if (portal.onUploadCallback == _callback) portal.onUploadCallback = null;
    if (portal.onInitialUpload == _initialUpload) portal.onInitialUpload = null;
    if (portal.onRejectedUpload == _rejectedUpload) portal.onRejectedUpload = null;
    _client.close();
    super.dispose();
  }

  AuthProvider get _method => AuthProvider.values
      .firstWhere((value) => value.wire == _journal['method']);
  AuthChallenge? get _original => _journal['challenge'] == null
      ? null
      : AuthChallenge.fromJson(authJsonObject(_journal['challenge'] as String));

  Future<Grant> _run(int epoch) async {
    _check(epoch);
    final state = _state!;
    final method = _method;
    final op = state.pendingOperation!;
    final optional = personal && method != AuthProvider.portal;
    final recovering = _uncertain;
    debugLog('[AUTH] ${method.wire} ${op.purpose.wire} recovery=$recovering');
    final (AuthGrant, AuthChallenge, DateTime) issued;
    try {
      issued =
          recovering ? await _recover(epoch, op) : await _prepare(epoch, op);
    } on _SupersededRenewal {
      rethrow;
    } on GrantFailure catch (failure) {
      if (current && _epoch != epoch && _event?.status == failure.status) {
        rethrow;
      }
      _check(epoch);
      if (_transient(failure.status)) {
        if (optional && !_uncertain) await _discardExpired(epoch);
        await _remember(epoch, failure);
      } else if (failure.status == AuthStatus.approvalPending) {
        if (method != AuthProvider.portal || failure.requestId != _reference) {
          throw invalidProof;
        }
        await _commitPersonal(epoch,
            approval: null, request: failure.requestId);
      } else if (failure.status == AuthStatus.signInRequired &&
          method == AuthProvider.portal &&
          _state!.recoveryOperation != null &&
          _reference != null) {
        // The server found this committed operation, but the token or
        // password changed. The proposal is only a reference for reauth.
        await _commitPersonal(epoch,
            approval: enrolled ? _reference : null,
            request: enrolled ? null : _reference,
            reauth: true);
      } else {
        final unsupported =
            failure.status == AuthStatus.verificationUnsupported;
        final allowed = !unsupported ||
            method != AuthProvider.portal &&
                (op.purpose == AuthPurpose.enroll ||
                    op.purpose == AuthPurpose.rotate);
        final hold = allowed ? failure.status : AuthStatus.proofInvalid;
        final browserAttempt = method == AuthProvider.portal &&
            op.toJson().containsKey('consent_id');
        final journal = _confirmed(state);
        if (recovering && !unsupported) {
          // A review or update can prevent lookup of a committed operation.
          // Keep the original aliases and ownership until lookup succeeds.
          final nextEpoch = _invalidate(hold);
          await _patch(nextEpoch, _holding(hold));
        } else if (optional && unsupported) {
          // A trusted unsupported decision leaves the existing approval intact.
          journal.remove('retryUpgrade');
          journal.remove('hold');
          await _save(epoch, state.checkpoint(journal: journal));
        } else if (browserAttempt &&
            (failure.status == AuthStatus.proofInvalid ||
                failure.status == AuthStatus.signInRequired &&
                    op.purpose == AuthPurpose.portalConsent)) {
          // PHP rejects expired codes and a wrong browser owner with 403.
          // Keep the confirmed owner and original eligibility, never the
          // tentative account or an installation-wide proof failure.
          await _save(epoch, state.checkpoint(journal: journal));
        } else if (!unsupported && _journal['retainedRotation'] != null) {
          // A fresh authenticated unsupported decision settles K1 and
          // supersedes the original denial. Only unresolved failures need
          // the older proposal and its native recovery witness.
          final nextEpoch = _invalidate(hold);
          await _restoreRotation(nextEpoch, hold: hold);
        } else {
          if (hold == AuthStatus.verificationUnsupported &&
              method == AuthProvider.android && _original != null) {
            final ref = authDigest(
                utf8.encode('portal-fallback:${_original!.challengeId}'));
            journal['portalFallback'] = 'check.$ref';
            final detail = failure.detail;
            _detail = detail == null ? null : ('check.$ref', detail);
            if (detail != null) {
              unawaited(SecureTokenStore().writeVerificationDetail(
                  store.server, 'check.$ref:${detail.code}'));
            }
          }
          final nextEpoch = _invalidate(hold);
          await _save(
              nextEpoch,
              state.checkpoint(journal: {
                ...journal,
                'hold': hold.name,
                if (_buildHolds.contains(hold)) 'holdBuild': build,
                if (optional) 'retryUpgrade': 1
              }));
        }
        if (!allowed) throw invalidProof;
      }
      rethrow;
    } on NativeKeyException catch (failure) {
      _check(epoch);
      final initial = op.purpose == AuthPurpose.enroll &&
          method != AuthProvider.portal &&
          !recovering &&
          !_uncertain &&
          !enrolled &&
          !hasApplication;
      if (initial && method == AuthProvider.android && _hold == null) {
        // Count only actual Android provider failures creating a challenged
        // key. Never infer missing hardware or send a device_unsupported hint.
        // Keep retryable key shortages separate from permanent failures.
        // The original provider marker is 1 in existing checkpoints.
        final report = failure.shortageReport;
        if (failure.generationFailed || report != null) {
          final Object kind = report == null ? 1 : 'shortage';
          if (_journal['generationFailed'] == kind) {
            final pending = _state!;
            await _save(epoch, pending.checkpoint(journal: {
              ..._confirmed(pending),
              'hold': AuthStatus.androidKeyFailed.name,
              if (report != null) 'portalFallback': report,
            }));
            debugLog('[AUTH] repeated Android key generation failure');
            throw const GrantFailure(AuthStatus.androidKeyFailed);
          }
          await _patch(epoch, {'generationFailed': kind});
          debugLog('[AUTH] first Android key generation failure');
          throw const GrantFailure(AuthStatus.verificationUnavailable,
              androidKeyRetry: AndroidKeyRetry.firstFailure);
        } else if (_journal['generationFailed'] != null) {
          await _patch(epoch, {'generationFailed': null});
        }
      }
      if (initial && failure.failure == NativeKeyFailure.unsupported) {
        // The platform says this device or build cannot attest at all. That
        // is a fact, not a failed proof: nothing was sent and nothing was
        // refused. Drop the enrollment and keep the outcome, so the driver
        // can ask for an account approval. The server decides that request.
        // Every other native answer stays a failed attempt below.
        final pending = _state!;
        await _save(
            epoch,
            pending.checkpoint(journal: {
              ..._confirmed(pending),
              'hold': AuthStatus.deviceUnsupported.name,
            }));
        throw const GrantFailure(AuthStatus.deviceUnsupported);
      }
      if (optional && !_uncertain) await _discardExpired(epoch);
      rethrow;
    } catch (_) {
      _check(epoch);
      // Before the first send an optional upgrade has made no server
      // changes. An unavailable local verifier must not trap the prior K.
      if (optional && !_uncertain) await _discardExpired(epoch);
      rethrow;
    }
    // Local acceptance can retain a committed reference while rejecting a
    // grant for the previous sign-in. Never roll that decision back.
    _check(epoch);
    return _accept(epoch, issued.$1, issued.$2, issued.$3);
  }

  String? get _reference =>
      (_journal['proposal'] ?? _state?.requestId ?? _state?.approvalId)
          as String?;

  Future<void> _commitPersonal(int epoch,
      {String? approval,
      String? request,
      bool reauth = false,
      AuthGrant? grant}) async {
    final state = _state!;
    final session = state.journal['pendingSession'] ?? state.journal['session'];
    final changesOwner =
        state.pendingOperation?.purpose == AuthPurpose.portalReplace ||
            state.pendingOperation?.purpose == AuthPurpose.portalConsent;
    final profile =
        session == portal.uploadSession ? portal.uploadAccount : null;
    final applicant = state.journal['confirmedApplicantId'];
    final owner = profile?.id ??
        applicant ??
        (changesOwner ? null : state.journal['confirmedOwnerId']);
    final account = profile?.username ??
        (applicant != null
            ? state.journal['applicant']
            : changesOwner
                ? null
                : accountName);
    final signedOut =
        reauth || session == null || portal.uploadSession != session;
    await _save(
        epoch,
        InstallationState(
          requestKeyAlias:
              state.proposedRequestKeyAlias ?? state.requestKeyAlias,
          provider: AuthProvider.portal,
          installId: grant?.installId ?? state.installId,
          generation: grant?.generation ?? state.generation,
          approvalId: approval,
          requestId: request,
          appleKeyAlias: state.appleKeyAlias,
          appleKeyId: state.appleKeyId,
          journal: {
            if (account != null) 'account': account,
            if (owner != null) 'confirmedOwnerId': owner,
            if (!signedOut) 'session': session,
            if (signedOut)
              'hold': AuthStatus.signInRequired.name
            else if (request != null)
              'hold': AuthStatus.approvalPending.name,
          },
        ));
    _grant = null;
    if (signedOut && !reauth) {
      throw const GrantFailure(AuthStatus.signInRequired);
    }
  }

  Future<Grant> _accept(int epoch, AuthGrant issued, AuthChallenge challenge,
      DateTime started) async {
    final state = _state!;
    final method = _method;
    final op = state.pendingOperation!;
    final advances = {
      AuthPurpose.portalConsent,
      AuthPurpose.portalReplace,
      AuthPurpose.rotate
    }.contains(op.purpose);
    final original = _original!;
    final expected = original.generation + (advances ? 1 : 0);
    if (state.installId != null &&
            (issued.installId != state.installId ||
                issued.generation != expected) ||
        op.purpose == AuthPurpose.enroll && issued.generation != 1 ||
        issued.approvalId !=
            (method == AuthProvider.portal ? _reference : null) ||
        method == AuthProvider.portal && issued.approvalId == null ||
        (issued.evidenceDueAt != null) != (method == AuthProvider.android) ||
        issued.scopes.any((s) => !challenge.requestedScopes.contains(s))) {
      throw unavailable;
    }
    final alias = state.proposedRequestKeyAlias ?? state.requestKeyAlias;
    if (method == AuthProvider.portal) {
      await _commitPersonal(epoch, approval: issued.approvalId, grant: issued);
    } else {
      await _save(
          epoch,
          InstallationState(
              requestKeyAlias: alias,
              provider: method,
              generation: issued.generation,
              installId: issued.installId,
              appleKeyAlias: state.appleKeyAlias,
              appleKeyId: state.appleKeyId,
              journal: {
                if (issued.evidenceDueAt != null) 'due': issued.evidenceDueAt!,
                'build': state.journal['signedBuild']!
              }));
    }
    final deadline = started.add(Duration(seconds: issued.expiresIn));
    final due = issued.evidenceDueAt;
    final expiry = due == null
        ? deadline
        : DateTime.fromMillisecondsSinceEpoch(
            min(deadline.millisecondsSinceEpoch, due * 1000));
    _check(epoch);
    if (!_now().isBefore(expiry) ||
        method == AuthProvider.android &&
            state.journal['signedBuild'] != build) {
      throw unavailable;
    }
    _event = null;
    _clockOffAt = null;
    _missing = false;
    return _grant = Grant._(store.audience, alias, method, issued, expiry);
  }

  Future<AuthChallenge> _challenge(int epoch, AuthOperation op) async {
    _check(epoch);
    final state = _state!;
    final c = await _client.challenge(
        op, _method, state.installId, state.generation, () => _clock(epoch));
    _check(epoch);
    return c;
  }

  Future<(AuthGrant, AuthChallenge, DateTime)> _prepare(
      int epoch, AuthOperation op) async {
    final state = _state!;
    final method = _method;
    if (_journal['codeUntil'] case final int expiry) {
      if (_seconds >= expiry ||
          _journal['pendingSession'] != portal.uploadSession) {
        throw const GrantFailure(AuthStatus.signInRequired);
      }
    }
    final saved = _original;
    if (saved != null && saved.expiresAt <= _seconds) {
      // Nothing was sent. The old attestation may only sign its original C.
      await _discardExpired(epoch);
      throw unavailable;
    }
    if (method == AuthProvider.apple &&
        (op.purpose == AuthPurpose.enroll ||
            op.purpose == AuthPurpose.rotate) &&
        saved == null) {
      await _keys.createRequestKey(store.audience, null,
          alias: state.proposedRequestKeyAlias ?? state.requestKeyAlias);
      _check(epoch);
      if (state.appleKeyId == null) {
        final apple = await _keys.createAppleKey(store.audience,
            alias: state.journal['reserveApple'] as String);
        await _patch(epoch, {'reserveApple': null}, apple: apple);
      }
    }
    final challenge = saved ?? await _challenge(epoch, op);
    if (saved == null) {
      await _patch(epoch, {'challenge': jsonEncode(challenge.toJson())});
    }
    final envelope = await _envelope(epoch, challenge, op);
    await _patch(epoch,
        {'envelope': envelope, 'attempts': 1, 'code': null, 'pair': null});
    return _send(epoch, challenge, envelope);
  }

  Future<void> _discardExpired(int epoch) async {
    if (_journal['retainedRotation'] != null) {
      await _restoreRotation(epoch);
      return;
    }
    final state = _state!;
    await _save(epoch, state.checkpoint(journal: _confirmed(state)));
  }

  Future<(AuthGrant, AuthChallenge, DateTime)> _send(
      int epoch, AuthChallenge c, String envelope) async {
    _check(epoch);
    final distribution = c.provider == AuthProvider.apple
        ? await _keys.appleDistribution()
        : null;
    _check(epoch);
    final started = _now();
    if (c.expiresAt <= _seconds) throw unavailable;
    final response = await _client.exchange(c.purpose, envelope,
        explain: c.provider == AuthProvider.android,
        appleDistribution: distribution,
        portalFallback: _journal['portalFallback'] as String?);
    _check(epoch);
    return (response, c, started);
  }

  /// The server may no longer be able to reproduce a previously signed
  /// unsupported decision after the trust snapshot changes. The observed
  /// generation advance invalidates the old challenge. After backoff a
  /// user can explicitly present new evidence under K1.
  /// Keep the old operation and K2 until a signed result confirms the owner.
  Future<Grant> _reverifyAndroid(int epoch) async {
    final state = _state!;
    if (state.provider != AuthProvider.android ||
        state.pendingOperation?.purpose != AuthPurpose.rotate ||
        state.proposedRequestKeyAlias == null) {
      throw invalidProof;
    }
    final old =
        await _keys.readRequestKey(store.audience, state.requestKeyAlias);
    final op = _operation(
        AuthPurpose.rotate, {'old_key_thumbprint': old.jwk.thumbprint});
    final retained = jsonEncode({
      'operation': state.pendingOperation!.toJson(),
      'alias': state.proposedRequestKeyAlias,
      'challenge': _journal['challenge'],
      'build': _journal['signedBuild']
    });
    await _save(
        epoch,
        state.checkpoint(operation: op, proposed: _alias(), journal: {
          ..._confirmed(state),
          'method': AuthProvider.android.wire,
          'signedBuild': build,
          'retainedRotation': retained
        }));
    return _run(epoch);
  }

  Future<void> _restoreRotation(int epoch, {AuthStatus? hold}) async {
    final retained = authJsonObject(_journal['retainedRotation'] as String);
    final op = AuthOperation.fromJson(
        (retained['operation'] as Map).cast<String, Object?>());
    await _save(
        epoch,
        _state!.checkpoint(
            operation: op,
            proposed: retained['alias'] as String,
            journal: {
              ..._confirmed(_state!),
              'challenge': retained['challenge']!,
              'method': AuthProvider.android.wire,
              'signedBuild': retained['build']!,
              'attempts': 5,
              'recoveryOnly': 1,
              if (hold != null) 'hold': hold.name,
              if (_buildHolds.contains(hold)) 'holdBuild': build
            }));
  }

  Future<(AuthGrant, AuthChallenge, DateTime)> _recover(
      int epoch, AuthOperation original,
      {bool replayRefused = false}) async {
    final saved = _original!;
    final expiredBeforeLookup = _seconds >= saved.expiresAt;
    var advanced = false;
    final old = original.toJson();
    final prior = old['approval_id'] ?? old['request_id'];
    Future<(AuthGrant, AuthChallenge, DateTime)> attempt(
        {bool denialOnly = false}) async {
      final op = _operation(AuthPurpose.recover, {
        'original_op_id': original.id,
        if (prior != null) 'prior_approval_id': prior,
      });
      await _patch(epoch, {}, recovery: op);
      final AuthChallenge c;
      try {
        c = await _challenge(epoch, op);
      } on GrantFailure catch (failure) {
        // A refused challenge is not a negative authenticated lookup.
        if (failure.status == AuthStatus.proofInvalid) throw unavailable;
        rethrow;
      }
      if (original.purpose == AuthPurpose.renew &&
          c.generation > saved.generation) {
        // Revoke and restore advance the generation without changing K.
        // A renewal has no proposed key or owner to reconcile. Discard
        // only that envelope and never adopt a challenge's generation.
        final state = _state!;
        final pause = _hold ??
            (personal
                ? AuthStatus.signInRequired
                : AuthStatus.verificationUnavailable);
        final next = _invalidate(pause);
        final journal = _confirmed(state)..['hold'] = pause.name;
        // Even an unchanged login needs a new browser decision. Do not
        // lose the approval or an earlier server restriction on return.
        if (personal) journal.remove('session');
        await _save(next, state.checkpoint(journal: journal));
        throw _SupersededRenewal(pause, next);
      }
      final changes = {
        AuthPurpose.rotate,
        AuthPurpose.portalConsent,
        AuthPurpose.portalReplace
      }.contains(original.purpose);
      if (c.generation != saved.generation &&
          !(changes &&
              saved.generation > 0 &&
              c.generation == saved.generation + 1)) {
        // A generation outside this operation's possible outcomes cannot
        // certify failure. Do not discard either key or replay stale consent.
        throw unavailable;
      }
      if (c.generation > saved.generation) advanced = true;
      final envelope = await _envelope(epoch, c, op, denialOnly: denialOnly);
      try {
        final result = await _send(epoch, c, envelope);
        if (denialOnly) throw unavailable;
        return result;
      } on GrantFailure catch (failure) {
        if (denialOnly &&
            failure.status == AuthStatus.verificationUnavailable &&
            c.generation == saved.generation + 1) {
          await _patch(epoch, {'staleDenial': 1});
        }
        rethrow;
      }
    }

    try {
      return await attempt();
    } on GrantFailure catch (failure) {
      if (failure.status != AuthStatus.proofInvalid) rethrow;
    }
    if (saved.provider == AuthProvider.android &&
        original.purpose == AuthPurpose.rotate &&
        _state!.provider == AuthProvider.android) {
      try {
        await attempt(denialOnly: true);
      } on GrantFailure catch (failure) {
        if (failure.status != AuthStatus.proofInvalid) rethrow;
      }
    }
    // A changed generation cannot prove which key or account now owns
    // this installation. Never drop the proposal on negative probes alone.
    if (advanced) throw unavailable;
    final attempts = _journal['attempts'] as int;
    final sameLogin = !_personalExchange ||
        portal.uploadSession != null &&
            portal.uploadSession ==
                (_journal['pendingSession'] ?? _journal['session']);
    if ((replayRefused || _journal['refused'] == 1) &&
        _seconds < saved.expiresAt) {
      throw unavailable;
    }
    if (sameLogin &&
        _seconds < saved.expiresAt &&
        attempts < 5 &&
        (_journal['codeUntil'] == null ||
            _seconds < (_journal['codeUntil'] as int))) {
      // A refusal of this exact replay is not evidence of a committed
      // replacement. Only a successful lookup can resolve the proposal.
      await _patch(epoch, {'attempts': attempts + 1}, clearRecovery: true);
      try {
        return await _send(epoch, saved, _journal['envelope'] as String);
      } on GrantFailure catch (failure) {
        if (failure.status != AuthStatus.proofInvalid &&
            failure.status != AuthStatus.operationConflict) {
          rethrow;
        }
        // The first send may have committed between the negative lookup
        // and the exact retry. A consumed challenge cannot settle ownership.
        await _patch(epoch, {'refused': 1});
        return _recover(epoch, original, replayRefused: true);
      }
    }
    // The earlier request may still commit after a probe, even if the
    // driver signed out, the code expired or the envelope retry cap was hit.
    if (!expiredBeforeLookup) throw unavailable;
    if (personal && !_personalExchange) {
      final next = _invalidate(AuthStatus.proofInvalid);
      final state = _state!;
      await _save(
          next,
          state.checkpoint(journal: {
            ..._confirmed(state),
            'hold': AuthStatus.proofInvalid.name,
            'retryUpgrade': 1,
          }));
      throw invalidProof;
    }
    await _discardExpired(epoch);
    throw unavailable;
  }

  Future<String> _envelope(int epoch, AuthChallenge c, AuthOperation op,
      {bool denialOnly = false}) async {
    _check(epoch);
    final state = _state!;
    final method = _method;
    final fields = <String, Object>{
      ..._client.fields(op, method, state.installId),
      'challenge_id': c.challengeId,
      'nonce': c.nonce,
    };
    if (method == AuthProvider.android) {
      fields.addAll(await AndroidProof(keys: _keys).prepare(
          store: store,
          challenge: c,
          now: () => _clock(epoch),
          recoverUnsupported: denialOnly));
    } else {
      final key = await _keys.readRequestKey(store.audience,
          state.proposedRequestKeyAlias ?? state.requestKeyAlias);
      _check(epoch);
      fields['jwk'] = key.jwk.toJson();
      if (method == AuthProvider.apple) {
        final previous = op.purpose == AuthPurpose.rotate
            ? await _keys.readRequestKey(store.audience, state.requestKeyAlias)
            : null;
        fields.addAll(await AppleProof(keys: _keys).prepare(
            challenge: c,
            operation: op,
            key: key,
            apple: AppleKeyInfo(state.appleKeyAlias!, state.appleKeyId!),
            previous: previous,
            now: () => _clock(epoch)));
      } else {
        final bytes = c.evidenceBytes(op, key.jwk);
        fields['signature'] = authBase64Url(await _keys.sign(key.alias, bytes,
            purpose: SignaturePurpose.enrollment));
        _check(epoch);
        if (op.purpose == AuthPurpose.rotate) {
          fields['old_signature'] = authBase64Url(await _keys.sign(
              state.requestKeyAlias, bytes,
              purpose: SignaturePurpose.rotationPrevious));
        }
        if (op.purpose != AuthPurpose.recover &&
            state.journal['code'] != null) {
          final pair = PendingPkce.fromJson(
              jsonDecode(state.journal['pair'] as String))!;
          fields['consent_code'] = state.journal['code']!;
          fields['code_verifier'] = pair.verifier;
        }
      }
    }
    _check(epoch);
    return jsonEncode(fields);
  }
}
