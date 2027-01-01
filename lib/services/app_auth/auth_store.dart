import 'dart:convert';

import '../server_config.dart';
import 'models.dart';
import 'native_keys.dart';

import 'native_storage.dart';

export 'native_storage.dart'
    show AuthStorage, AuthStoreException, AuthStoreFailure;

/// Durable state for a selected installation. Before enrollment the request
/// alias can be reserved with no installation ID and generation zero. Access
/// grants are short-lived and are held separately in memory by the caller.
class InstallationState {
  const InstallationState({
    required this.requestKeyAlias,
    required this.provider,
    this.installId,
    this.generation = 0,
    this.requestId,
    this.approvalId,
    this.appleKeyAlias,
    this.appleKeyId,
    this.pendingOperation,
    this.proposedRequestKeyAlias,
    this.recoveryOperation,
    this.journal = const {},
  });

  final String requestKeyAlias;
  final AuthProvider provider;
  final String? installId;
  final int generation;
  final String? requestId;
  final String? approvalId;
  final String? appleKeyAlias;
  final String? appleKeyId;
  final AuthOperation? pendingOperation;

  /// Keep the current key and original operation until the grant commits.
  /// A lost rotation reply is recovered with the proposed key.
  final String? proposedRequestKeyAlias;
  final AuthOperation? recoveryOperation;

  /// The coordinator's secure, per-environment exchange checkpoint.
  /// Stored with the aliases and operation in the same compare-and-swap.
  final Map<String, Object> journal;

  InstallationState checkpoint({
    required Map<String, Object> journal,
    AuthOperation? operation,
    AuthOperation? recovery,
    String? proposed,
    AppleKeyInfo? apple,
  }) =>
      InstallationState(
        requestKeyAlias: requestKeyAlias,
        provider: provider,
        generation: generation,
        installId: installId,
        requestId: requestId,
        approvalId: approvalId,
        appleKeyAlias: operation == null && _tentativeApple
            ? null
            : apple?.alias ?? appleKeyAlias,
        appleKeyId: operation == null && _tentativeApple
            ? null
            : apple?.keyId ?? appleKeyId,
        pendingOperation: operation,
        recoveryOperation: recovery,
        proposedRequestKeyAlias: proposed,
        journal: Map.unmodifiable(journal),
      );

  // Native verification needs this A before a signed upgrade. It becomes
  // confirmed only if the coordinator commits a verified installation.
  bool get _tentativeApple =>
      pendingOperation?.toJson()['apple_attestation'] == 'initial';

  Map<String, Object> _toJson() => {
        if (journal.isNotEmpty) 'journal': jsonEncode(journal),
        'request_key_alias': requestKeyAlias,
        'provider': provider.wire,
        'generation': generation,
        if (installId case final value?) 'install_id': value,
        if (requestId case final value?) 'request_id': value,
        if (approvalId case final value?) 'approval_id': value,
        if (appleKeyAlias case final value?) 'apple_key_alias': value,
        if (appleKeyId case final value?) 'apple_key_id': value,
        if (pendingOperation case final value?)
          'pending_operation': value.toJson(),
        if (proposedRequestKeyAlias case final value?)
          'proposed_request_key_alias': value,
        if (recoveryOperation case final value?)
          'recovery_operation': value.toJson(),
      };

  factory InstallationState._fromJson(Map<String, Object?> json) {
    if (json.keys.any((key) => !const {
          'request_key_alias',
          'provider',
          'generation',
          'install_id',
          'request_id',
          'approval_id',
          'apple_key_alias',
          'apple_key_id',
          'pending_operation',
          'proposed_request_key_alias',
          'recovery_operation',
          'journal',
        }.contains(key))) {
      throw const FormatException('Unknown installation state');
    }
    return InstallationState(
      journal: json.containsKey('journal')
          ? Map.unmodifiable(
              authJsonObject(json['journal'] as String).cast<String, Object>())
          : const {},
      requestKeyAlias: json['request_key_alias'] as String,
      provider: AuthProvider.values.firstWhere(
          (provider) => provider.wire == json['provider'],
          orElse: () =>
              throw const FormatException('Unknown installation provider')),
      generation: json['generation'] as int,
      installId: json['install_id'] as String?,
      requestId: json['request_id'] as String?,
      approvalId: json['approval_id'] as String?,
      appleKeyAlias: json['apple_key_alias'] as String?,
      appleKeyId: json['apple_key_id'] as String?,
      proposedRequestKeyAlias: json['proposed_request_key_alias'] as String?,
      recoveryOperation: json['recovery_operation'] == null
          ? null
          : AuthOperation.fromJson(
              (json['recovery_operation'] as Map).cast<String, Object?>()),
      pendingOperation: json['pending_operation'] == null
          ? null
          : AuthOperation.fromJson(
              (json['pending_operation'] as Map).cast<String, Object?>()),
    );
  }

  void _checkJournal(ServerEnvironment server) {
    if (journal.isEmpty) return;
    for (final field in journal.entries) {
      final valid = switch (field.key) {
        'due' ||
        'retry' ||
        'attempts' ||
        // Unconfirmed profile hints from an earlier checkpoint are read
        // for compatibility but cannot decide ownership.
        'ownerId' ||
        'applicantId' ||
        'confirmedOwnerId' ||
        'confirmedApplicantId' ||
        'staleDenial' ||
        'recoveryOnly' ||
        'refused' ||
        'retryUpgrade' ||
        'codeUntil' =>
          field.value is int && (field.value as int) >= 0,
        'generationFailed' => field.value == 1 || field.value == 'shortage',
        'hold' => AuthStatus.values.any((status) => status.name == field.value),
        'portalFallback' => field.value is String &&
            RegExp(r'^(device_unsupported|android_key_failed|android_keys\.16\.2\.(green|yellow|orange|red|unknown)\.(0|1|unknown)|personal_build|check\.[A-Za-z0-9_-]{43})$')
                .hasMatch(field.value as String),
        'method' =>
          AuthProvider.values.any((provider) => provider.wire == field.value),
        'reserveApple' => field.value is String &&
            NativeKeyAlias.parse(field.value as String).server == server &&
            NativeKeyAlias.parse(field.value as String).kind ==
                NativeKeyKind.apple,
        'account' ||
        'build' ||
        'holdBuild' ||
        'session' ||
        'applicant' ||
        'pendingSession' ||
        'signedBuild' ||
        'proposal' ||
        'retainedRotation' ||
        'challenge' ||
        'envelope' ||
        'code' ||
        'pair' =>
          field.value is String,
        _ => false,
      };
      if (!valid) throw const FormatException('Invalid exchange checkpoint');
    }
    final pending = pendingOperation;
    final challenge = journal['challenge'] as String?;
    final envelope = journal['envelope'] as String?;
    if (journal['proposal'] case final String id) {
      authDecodeBase64Url(id, length: 16);
    }
    if (challenge == null) {
      if (envelope != null) throw const FormatException('Missing challenge');
      return;
    }
    final saved = AuthChallenge.fromJson(authJsonObject(challenge));
    if (pending == null ||
        saved.audience != server.audience ||
        saved.provider.wire != journal['method'] ||
        saved.installIdOrEmpty != (installId ?? '') ||
        saved.generation < generation) {
      throw const FormatException('Mismatched saved challenge');
    }
    saved.challengeBytes(pending);
    if (envelope == null) return;
    final body = authJsonObject(envelope);
    final fields = {...saved.toJson()}
      ..remove('generation')
      ..remove('expires_at');
    if (journal['attempts'] == null ||
        fields.entries.any((entry) => body[entry.key] != entry.value) ||
        jsonEncode(body['operation']) != jsonEncode(pending.toJson())) {
      throw const FormatException('Mismatched saved exchange');
    }
  }

  void _check(ServerEnvironment server) {
    _checkJournal(server);
    final request = NativeKeyAlias.parse(requestKeyAlias);
    final original = pendingOperation;
    if (proposedRequestKeyAlias case final value?) {
      final proposed = NativeKeyAlias.parse(value);
      if (proposed.server != server ||
          proposed.kind != NativeKeyKind.request ||
          value == requestKeyAlias ||
          installId == null ||
          original?.purpose != AuthPurpose.rotate) {
        throw const FormatException('Invalid proposed request key');
      }
    }
    if (recoveryOperation case final recovery?) {
      if (original == null ||
          original.purpose == AuthPurpose.recover ||
          recovery.purpose != AuthPurpose.recover ||
          recovery.environment != server.name ||
          recovery.platform != original.platform ||
          recovery.id == original.id ||
          recovery.toJson()['original_op_id'] != original.id ||
          original.purpose == AuthPurpose.rotate &&
              proposedRequestKeyAlias == null) {
        throw const FormatException('Invalid recovery checkpoint');
      }
    }
    final apple =
        appleKeyAlias == null ? null : NativeKeyAlias.parse(appleKeyAlias!);
    if (request.server != server ||
        request.kind != NativeKeyKind.request ||
        (apple != null &&
            (apple.server != server || apple.kind != NativeKeyKind.apple)) ||
        (apple == null) != (appleKeyId == null) ||
        appleKeyId == '' ||
        (installId == null ? generation != 0 : generation < 1) ||
        generation > 9007199254740991 ||
        (pendingOperation != null &&
            pendingOperation!.environment != server.name)) {
      throw const FormatException(
          'Installation state does not match its audience');
    }
    for (final id in [installId, requestId, approvalId]) {
      if (id != null) authDecodeBase64Url(id, length: 16);
    }
  }
}

/// A handle is pinned to an audience. Open reads secure storage even when it
/// is empty, and never allocates keys, IDs or an initial record.
class AuthStore {
  AuthStore._(this.server, this._storage, this._state, this._storedValue);

  static const _version = 1;
  static final _pendingWrites = <ServerEnvironment, Future<void>>{};
  final ServerEnvironment server;
  final AuthStorage _storage;
  InstallationState? _state;
  String? _storedValue;
  bool _open = true;
  Future<void> _writes = Future.value();

  String get audience => server.audience;
  bool get isOpen => _open;

  InstallationState? get state {
    _checkOpen();
    return _state;
  }

  static Future<AuthStore> open(String audience, {AuthStorage? storage}) async {
    final server = ServerEnvironment.fromAudience(audience);
    final backend = storage ?? const NativeAuthStorage();
    final raw = await _access(
        () => backend.read(server).timeout(const Duration(seconds: 5)));
    try {
      InstallationState? state;
      if (raw != null) {
        final decoded = authJsonObject(raw);
        if (decoded.length != 4 ||
            decoded['version'] != _version ||
            decoded['environment'] != server.name ||
            decoded['audience'] != audience ||
            !decoded.containsKey('installation')) {
          throw const FormatException('Invalid installation storage header');
        }
        final record = decoded['installation'];
        if (record != null) {
          state = InstallationState._fromJson(
              (record as Map).cast<String, Object?>());
          state._check(server);
        }
      }
      return AuthStore._(server, backend, state, raw);
    } on FormatException {
      throw const AuthStoreException(AuthStoreFailure.invalid);
    } on TypeError {
      throw const AuthStoreException(AuthStoreFailure.invalid);
    }
  }

  /// Persist one revision of the complete record. Failure invalidates the
  /// handle when the result might have reached storage. Reopen to reconcile.
  /// Pass [basedOn] when staging work from an existing snapshot. Recheck
  /// inside the queue, after any earlier write on this same handle.
  Future<void> replace(InstallationState? next, {InstallationState? basedOn}) {
    final write =
        (_pendingWrites[server] ?? Future<void>.value()).then((_) async {
      _checkOpen();
      if (basedOn != null && !identical(_state, basedOn)) {
        throw const AuthStoreException(AuthStoreFailure.invalid);
      }
      next?._check(server);
      final value = jsonEncode({
        'version': _version,
        'environment': server.name,
        'audience': audience,
        'installation': next?._toJson(),
      });
      try {
        await _access(() =>
            _storage.replace(server, expected: _storedValue, record: value));
        _checkOpen();
        _state = next;
        _storedValue = value;
      } catch (_) {
        _invalidate();
        rethrow;
      }
    });
    final settled =
        write.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    _writes = settled;
    _pendingWrites[server] = settled;
    return write.whenComplete(() {
      if (identical(_pendingWrites[server], settled)) {
        _pendingWrites.remove(server);
      }
    });
  }

  /// Clear memory immediately, then wait for an already-started write.
  Future<void> close() {
    _invalidate();
    return _writes;
  }

  void _invalidate() {
    _open = false;
    _state = null;
    _storedValue = null;
  }

  void _checkOpen() {
    if (!_open) throw const AuthStoreException(AuthStoreFailure.closed);
  }

  static Future<T> _access<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on AuthStoreException {
      rethrow;
    } catch (_) {
      throw const AuthStoreException(AuthStoreFailure.unavailable);
    }
  }
}
