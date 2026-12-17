import 'package:flutter/services.dart';

import '../server_config.dart';
import 'native_keys.dart';

enum AuthStoreFailure { unavailable, locked, invalid, closed }

class AuthStoreException implements Exception {
  const AuthStoreException(this.failure);

  final AuthStoreFailure failure;

  @override
  String toString() => 'AuthStoreException(${failure.name})';
}

/// Null is a confirmed absence. A successful replacement acknowledges a
/// durable compare-and-replace, including after a process restart.
abstract interface class AuthStorage {
  Future<String?> read(ServerEnvironment server);
  Future<void> replace(ServerEnvironment server,
      {required String? expected, required String record});
}

enum RetiredKeyPresence { absent, blank, nonblank }

abstract interface class ServerKeyStore {
  Future<RetiredKeyPresence> readRetiredDevKey();
  Future<void> deleteRetiredDevKey();
}

/// Installation storage is a separate native contract from portal storage.
/// The native peer owns a fixed namespace and determines true absence.
class NativeAuthStorage implements AuthStorage, ServerKeyStore {
  const NativeAuthStorage({
    MethodChannel channel = const MethodChannel(NativeKeys.channelName),
  }) : _channel = channel;

  final MethodChannel _channel;

  Map<String, Object> _scope(ServerEnvironment server) => {
        'environment': server.name,
        'audience': server.audience,
      };

  @override
  Future<RetiredKeyPresence> readRetiredDevKey() async {
    final reply = await _call('readRetiredDevKey');
    if (_statusOnly(reply, 'absent')) return RetiredKeyPresence.absent;
    final nonblank = reply['nonblank'];
    if (reply.length == 2 && reply['status'] == 'present' && nonblank is bool) {
      return nonblank ? RetiredKeyPresence.nonblank : RetiredKeyPresence.blank;
    }
    throw const AuthStoreException(AuthStoreFailure.unavailable);
  }

  @override
  Future<void> deleteRetiredDevKey() async {
    final reply = await _call('deleteRetiredDevKey');
    if (!_statusOnly(reply, 'committed')) {
      throw const AuthStoreException(AuthStoreFailure.unavailable);
    }
  }

  @override
  Future<String?> read(ServerEnvironment server) async {
    final reply = await _call('readInstallationState', _scope(server));
    if (_statusOnly(reply, 'absent')) return null;
    final record = reply['record'];
    if (reply.length == 2 &&
        reply['status'] == 'present' &&
        record is String &&
        record.isNotEmpty) {
      return record;
    }
    throw const AuthStoreException(AuthStoreFailure.unavailable);
  }

  @override
  Future<void> replace(ServerEnvironment server,
      {required String? expected, required String record}) async {
    final reply = await _call('replaceInstallationState', {
      ..._scope(server),
      'expected_record': expected,
      'record': record,
    });
    if (_statusOnly(reply, 'conflict')) {
      throw const AuthStoreException(AuthStoreFailure.invalid);
    }
    if (!_statusOnly(reply, 'committed')) {
      throw const AuthStoreException(AuthStoreFailure.unavailable);
    }
  }

  bool _statusOnly(Map<Object?, Object?> reply, String status) =>
      reply.length == 1 && reply['status'] == status;

  Future<Map<Object?, Object?>> _call(String method,
      [Map<String, Object?>? arguments]) async {
    try {
      final reply =
          await _channel.invokeMethod<Map<Object?, Object?>>(method, arguments);
      if (reply != null) {
        if (_statusOnly(reply, 'locked')) {
          throw const AuthStoreException(AuthStoreFailure.locked);
        }
        return reply;
      }
    } on PlatformException catch (error) {
      if (error.code == 'locked') {
        throw const AuthStoreException(AuthStoreFailure.locked);
      }
    } on MissingPluginException {
      // An unimplemented peer does not confirm absence.
    } on TypeError {
      // Reject an incompatible or malformed method reply.
    }
    throw const AuthStoreException(AuthStoreFailure.unavailable);
  }
}
