import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../portal_token_store.dart';
import '../server_config.dart';
import 'models.dart';
import 'native_keys.dart';

enum AuthStoreFailure { unavailable, locked, invalid, closed }

class AuthStoreException implements Exception {
  const AuthStoreException(this.failure);

  final AuthStoreFailure failure;

  @override
  String toString() => 'AuthStoreException(${failure.name})';
}

abstract interface class AuthStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

class _DeviceAuthStorage implements AuthStorage {
  const _DeviceAuthStorage();

  // This Android file already has an exact backup exclusion. The different
  // entry names keep installation state separate from portal credentials.
  static const _storage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
    aOptions: AndroidOptions(
      encryptedSharedPreferences: true,
      sharedPreferencesName: SecureTokenStore.androidPreferencesName,
      resetOnError: false,
    ),
  );

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
}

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

  Map<String, Object> _toJson() => {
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
        }.contains(key))) {
      throw const FormatException('Unknown installation state');
    }
    return InstallationState(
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
      pendingOperation: json['pending_operation'] == null
          ? null
          : AuthOperation.fromJson(
              (json['pending_operation'] as Map).cast<String, Object?>()),
    );
  }

  void _check(ServerEnvironment server) {
    final request = NativeKeyAlias.parse(requestKeyAlias);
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

  static String _key(ServerEnvironment server) =>
      'app_installation_v1_${server.name}';

  static Future<AuthStore> open(String audience, {AuthStorage? storage}) async {
    final server = ServerEnvironment.fromAudience(audience);
    final backend = storage ?? const _DeviceAuthStorage();
    final raw = await _access(
        () => backend.read(_key(server)).timeout(const Duration(seconds: 5)));
    try {
      InstallationState? state;
      if (raw != null) {
        final decoded = (jsonDecode(raw) as Map).cast<String, Object?>();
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
  Future<void> replace(InstallationState? next) {
    final write =
        (_pendingWrites[server] ?? Future<void>.value()).then((_) async {
      _checkOpen();
      next?._check(server);
      final value = jsonEncode({
        'version': _version,
        'environment': server.name,
        'audience': audience,
        'installation': next?._toJson(),
      });
      try {
        if (await _access(() => _storage.read(_key(server))) != _storedValue) {
          throw const AuthStoreException(AuthStoreFailure.invalid);
        }
        _checkOpen();
        await _access(() => _storage.write(_key(server), value));
        if (await _access(() => _storage.read(_key(server))) != value) {
          throw const AuthStoreException(AuthStoreFailure.unavailable);
        }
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
    } on PlatformException catch (error) {
      // errSecInteractionNotAllowed is returned as an iOS keychain status.
      final locked = error.code == 'locked' ||
          error.code == '-25308' ||
          error.details == -25308;
      throw AuthStoreException(
          locked ? AuthStoreFailure.locked : AuthStoreFailure.unavailable);
    } catch (_) {
      throw const AuthStoreException(AuthStoreFailure.unavailable);
    }
  }
}
