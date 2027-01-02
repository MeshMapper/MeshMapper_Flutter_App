import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';

import '../../utils/debug_logger_io.dart';
import '../server_config.dart';
import 'models.dart';

/// `unsupported` is the platform peer's own statement that this device or
/// build has no attestation at all. It is never inferred from an error.
enum NativeKeyFailure { unavailable, unsupported, denied, locked, missing }

class NativeKeyException implements Exception {
  const NativeKeyException(this.failure,
      {this.retry, this.generationFailed = false, this.shortageReport});

  final NativeKeyFailure failure;
  final AndroidKeyRetry? retry;
  final bool generationFailed;
  final String? shortageReport;

  @override
  String toString() => 'NativeKeyException(${failure.name})';
}

enum NativeKeyKind { request, apple, recording }

/// The native peer checks the purpose and key kind independently. The bytes
/// supplied here are the server's exact ES256 input, with no purpose prefix.
enum SignaturePurpose {
  enrollment('enrollment'),
  rotationPrevious('rotation_previous'),
  requestProof('request_proof'),
  recordingOpen('recording_open'),
  recordingFinal('recording_final'),
  firstBinding('first_binding');

  const SignaturePurpose(this.wire);
  final String wire;
}

class KeyInfo {
  KeyInfo(this.alias, this.jwk, {List<Uint8List>? certificateChain})
      : certificateChain = certificateChain == null
            ? null
            : List.unmodifiable(certificateChain.map(
                (bytes) => Uint8List.fromList(bytes).asUnmodifiableView()));

  final String alias;
  final PublicJwk jwk;

  /// Leaf-first DER certificates. Only Android attestation uses this field.
  final List<Uint8List>? certificateChain;
}

class AppleKeyInfo {
  const AppleKeyInfo(this.alias, this.keyId);

  final String alias;
  final String keyId;
}

/// An existing alias is usable only within its original key purpose and
/// environment. New aliases can be reserved before calling the native peer.
class NativeKeyAlias {
  NativeKeyAlias._(this.value, this.server, this.kind);

  static const _namespace = 'net.meshmapper.app.installation.v1';
  static final _pattern = RegExp(
      r'^net\.meshmapper\.app\.installation\.v1\.(live|dev)\.(request|apple|recording)\.([A-Za-z0-9_-]{22})$');

  final String value;
  final ServerEnvironment server;
  final NativeKeyKind kind;

  factory NativeKeyAlias.parse(String value) {
    final parts = _pattern.firstMatch(value);
    if (parts == null) throw const FormatException('Invalid key alias');
    authDecodeBase64Url(parts[3]!, length: 16);
    return NativeKeyAlias._(
      value,
      ServerEnvironment.values.byName(parts[1]!),
      NativeKeyKind.values.byName(parts[2]!),
    );
  }

  static String reserve(String audience, NativeKeyKind kind) {
    final environment = ServerEnvironment.fromAudience(audience).name;
    final random = Random.secure();
    final id = authBase64Url(List.generate(16, (_) => random.nextInt(256)));
    return '$_namespace.$environment.${kind.name}.$id';
  }
}

/// Typed access to generated platform keys. The peer never accepts imports,
/// returns private material, or signs bytes for an unrecognized purpose.
class NativeKeys {
  const NativeKeys({MethodChannel channel = const MethodChannel(channelName)})
      : _channel = channel;

  static const channelName = 'net.meshmapper.app/installation';
  final MethodChannel _channel;

  /// Optional diagnostic only. A missing or slow platform service must not
  /// prevent issuance or trigger a different authentication path.
  Future<String?> appleDistribution() async {
    try {
      final value = await _channel
          .invokeMethod<Object>('appleDistribution')
          .timeout(const Duration(milliseconds: 250));
      return switch (value) {
        'testflight' => 'testflight',
        'app_store' => 'app_store',
        _ => null,
      };
    } on Exception {
      return null;
    }
  }

  Future<KeyInfo> createRequestKey(String audience, Uint8List? challenge,
      {String? alias, Uint8List? challengeContext}) async {
    if ((challenge == null) != (challengeContext == null) ||
        challenge != null &&
            (challenge.length != 32 ||
                authBase64Url(challenge) != authDigest(challengeContext!))) {
      throw const NativeKeyException(NativeKeyFailure.denied);
    }
    return _create('createRequestKey', audience, NativeKeyKind.request, alias,
        extra: {
          if (challenge != null) 'challenge': Uint8List.fromList(challenge),
          if (challengeContext != null)
            'challenge_context': Uint8List.fromList(challengeContext),
        });
  }

  /// Read an existing public request key. Recovery must never generate one.
  Future<KeyInfo> readRequestKey(String audience, String alias) =>
      _create('readRequestKey', audience, NativeKeyKind.request, alias);

  Future<KeyInfo> createRecordingKey(String audience, {String? alias}) =>
      _create('createRecordingKey', audience, NativeKeyKind.recording, alias);

  Future<AppleKeyInfo> createAppleKey(String audience, {String? alias}) async {
    final scoped = _alias(audience, NativeKeyKind.apple, alias);
    final reply =
        await _invoke<Map<Object?, Object?>>('createAppleKey', scoped);
    final id = reply['apple_key_id'];
    if (reply.length != 2 ||
        reply['alias'] != scoped.value ||
        id is! String ||
        id.isEmpty) {
      throw const NativeKeyException(NativeKeyFailure.unavailable);
    }
    return AppleKeyInfo(scoped.value, id);
  }

  Future<KeyInfo> _create(
      String method, String audience, NativeKeyKind kind, String? alias,
      {Map<String, Object> extra = const {}}) async {
    final scoped = _alias(audience, kind, alias);
    final reply = await _invoke<Map<Object?, Object?>>(method, scoped, extra);
    try {
      if (reply['alias'] != scoped.value ||
          reply.keys.any((key) =>
              key != 'alias' && key != 'jwk' && key != 'certificate_chain')) {
        throw const FormatException('Unexpected key reply');
      }
      final jwk =
          PublicJwk.fromJson((reply['jwk'] as Map).cast<String, Object?>());
      final chain = reply['certificate_chain'];
      if (chain != null &&
          (kind != NativeKeyKind.request ||
              chain is! List ||
              chain.isEmpty ||
              chain.any((cert) => cert is! Uint8List || cert.isEmpty))) {
        throw const FormatException('Invalid key evidence');
      }
      return KeyInfo(scoped.value, jwk,
          certificateChain: (chain as List?)?.cast<Uint8List>());
    } on FormatException {
      throw const NativeKeyException(NativeKeyFailure.unavailable);
    } on TypeError {
      throw const NativeKeyException(NativeKeyFailure.unavailable);
    }
  }

  Future<Uint8List> sign(String alias, Uint8List bytes,
      {required SignaturePurpose purpose}) async {
    final scoped = _parse(alias);
    final input = Uint8List.fromList(bytes);
    try {
      _validateSignatureInput(scoped, purpose, input);
    } on FormatException {
      throw const NativeKeyException(NativeKeyFailure.denied);
    } on TypeError {
      throw const NativeKeyException(NativeKeyFailure.denied);
    }
    final signature = await _invoke<Uint8List>(
        'sign', scoped, {'purpose': purpose.wire, 'bytes': input});
    if (signature.length != 64) {
      throw const NativeKeyException(NativeKeyFailure.unavailable);
    }
    return signature;
  }

  Future<Uint8List> appleEvidence(String alias, Uint8List hash, bool initial,
      {String? expectedKeyId}) async {
    final scoped = _parse(alias);
    if (scoped.kind != NativeKeyKind.apple || hash.length != 32) {
      throw const NativeKeyException(NativeKeyFailure.denied);
    }
    final evidence = await _invoke<Uint8List>('appleEvidence', scoped, {
      'hash': Uint8List.fromList(hash),
      'initial': initial,
      if (expectedKeyId != null) 'apple_key_id': expectedKeyId,
    });
    if (evidence.isEmpty) {
      throw const NativeKeyException(NativeKeyFailure.unavailable);
    }
    return evidence;
  }

  NativeKeyAlias _parse(String alias) {
    try {
      return NativeKeyAlias.parse(alias);
    } on FormatException {
      throw const NativeKeyException(NativeKeyFailure.denied);
    }
  }

  NativeKeyAlias _alias(String audience, NativeKeyKind kind, String? alias) {
    try {
      final scoped =
          NativeKeyAlias.parse(alias ?? NativeKeyAlias.reserve(audience, kind));
      if (scoped.kind == kind && scoped.server.audience == audience) {
        return scoped;
      }
    } on FormatException {
      // A malformed or out-of-scope alias cannot reach native code.
    }
    throw const NativeKeyException(NativeKeyFailure.denied);
  }

  Future<T> _invoke<T>(String method, NativeKeyAlias alias,
      [Map<String, Object> extra = const {}]) async {
    try {
      final value = await _channel.invokeMethod<T>(method, {
        'audience': alias.server.audience,
        'environment': alias.server.name,
        'alias': alias.value,
        ...extra,
      });
      if (value != null) return value;
    } on MissingPluginException {
      // No peer answered. That says nothing about what the device can do.
      throw const NativeKeyException(NativeKeyFailure.unavailable);
    } on PlatformException catch (e) {
      final failure = NativeKeyFailure.values.firstWhere(
        (failure) => failure.name == e.code,
        orElse: () => NativeKeyFailure.unavailable,
      );
      if (failure == NativeKeyFailure.unavailable) {
        // Only log the method we called and allowlisted diagnostics. Platform
        // exceptions and their messages can contain aliases or request data.
        final details = e.details;
        final challenged = e.code == 'unavailable' &&
            method == 'createRequestKey' &&
            extra.containsKey('challenge');
        final generationFailed = challenged &&
            details is Map &&
            details['generationFailed'] == true;
        if (details case {
          'keystore': final int code,
          'retry': final int policy,
        }) {
          debugLog('[AUTH] $method keystore=$code retry=$policy');
          if (challenged && code == 16 && policy == 2 &&
              details['attestationKeysUnavailable'] == true) {
            // Device observations only. Missing properties never change access.
            final boot = switch (details['boot']) {
              'green' || 'yellow' || 'orange' || 'red' => details['boot'],
              _ => 'unknown',
            };
            final locked = switch (details['locked']) {
              '0' || '1' => details['locked'],
              _ => 'unknown',
            };
            debugLog('[AUTH] verified boot=$boot flash locked=$locked (device report)');
            throw NativeKeyException(failure, retry: AndroidKeyRetry.later,
                shortageReport: 'android_keys.16.2.$boot.$locked');
          }
          // Android KeyStoreException.RETRY_* (API 33+, reboot on 34+).
          throw NativeKeyException(failure,
              generationFailed: generationFailed && policy == 1,
              retry: switch (policy) {
                1 => AndroidKeyRetry.support,
                3 => AndroidKeyRetry.connectivity,
                4 => AndroidKeyRetry.update,
                _ => AndroidKeyRetry.later,
              });
        }
        final category = switch (details) {
          {'category': 'provider'} => 'provider',
          {'category': 'io'} => 'io',
          _ => 'unknown',
        };
        debugLog('[AUTH] $method failure=$category');
        if (generationFailed && category == 'provider') {
          throw NativeKeyException(failure, generationFailed: true);
        }
      }
      throw NativeKeyException(failure);
    } on TypeError {
      throw const NativeKeyException(NativeKeyFailure.unavailable);
    }
    throw const NativeKeyException(NativeKeyFailure.unavailable);
  }

  void _validateSignatureInput(
      NativeKeyAlias alias, SignaturePurpose purpose, Uint8List bytes) {
    if (bytes.isEmpty ||
        bytes.length > 8192 ||
        alias.kind == NativeKeyKind.apple) {
      throw const FormatException('Invalid signature input');
    }
    final text = _inputText(bytes);
    if (purpose == SignaturePurpose.requestProof) {
      _validateRequestProof(alias, text);
      return;
    }

    final control = authJsonObject(text);
    if (text != utf8.decode(authControlBytes(control)) ||
        control['protocol'] != appAuthProtocol) {
      throw const FormatException('Invalid signed control');
    }
    if (purpose == SignaturePurpose.enrollment ||
        purpose == SignaturePurpose.rotationPrevious ||
        purpose == SignaturePurpose.firstBinding) {
      final challenge = {...control};
      authDecodeBase64Url(challenge.remove('operation_hash') as String,
          length: 32);
      authDecodeBase64Url(challenge.remove('request_key_thumbprint') as String,
          length: 32);
      final parsed = AuthChallenge.fromJson(challenge);
      if ((parsed.purpose == AuthPurpose.enroll &&
              parsed.installIdOrEmpty.isNotEmpty) ||
          ({AuthPurpose.renew, AuthPurpose.rotate, AuthPurpose.firstBinding}
                  .contains(parsed.purpose) &&
              parsed.installIdOrEmpty.isEmpty)) {
        throw const FormatException('Invalid challenge identity');
      }
    }
    final correctAudience = control['audience'] == alias.server.audience;
    final valid = switch (purpose) {
      SignaturePurpose.enrollment => alias.kind == NativeKeyKind.request &&
          correctAudience &&
          control['purpose'] != AuthPurpose.firstBinding.wire,
      SignaturePurpose.rotationPrevious =>
        alias.kind == NativeKeyKind.request &&
            correctAudience &&
            control['purpose'] == AuthPurpose.rotate.wire,
      SignaturePurpose.recordingOpen => _validRecordingOpen(alias, control),
      SignaturePurpose.recordingFinal => _validRecordingFinal(control),
      SignaturePurpose.firstBinding => alias.kind == NativeKeyKind.recording &&
          correctAudience &&
          control['purpose'] == 'first_binding' &&
          control['request_key_thumbprint'] is String,
      SignaturePurpose.requestProof => false,
    };
    if (!valid) throw const FormatException('Invalid signed control');
  }

  static const _installationPostPaths = {
    '/wardrive-api.php/devices',
    '/wardrive-api.php/auth',
    '/wardrive-api.php/wardrive',
    '/wardrive-api.php/repeater',
    if (!ServerConfig.isAlpha) '/debug/submitdebug.php/support-ticket',
    '/debug/submitdebug.php/request-upload',
    '/debug/submitdebug.php/upload/',
    '/debug/submitdebug.php/upload-complete',
  };

  void _validateRequestProof(NativeKeyAlias alias, String text) {
    final parts = text.split('.');
    if (alias.kind != NativeKeyKind.request || parts.length != 2) {
      throw const FormatException('Invalid proof input');
    }
    final header = authJsonObject(_inputText(authDecodeBase64Url(parts[0])));
    final claims = authJsonObject(_inputText(authDecodeBase64Url(parts[1])));
    final target = claims['htu'];
    final origin = alias.server.audience;
    final time = claims['iat'];
    if (header.length != 3 ||
        header['typ'] != 'dpop+jwt' ||
        header['alg'] != 'ES256' ||
        claims.length != 8 ||
        claims['htm'] != 'POST' ||
        target is! String ||
        !target.startsWith(origin) ||
        !_installationPostPaths.contains(target.substring(origin.length)) ||
        time is! int ||
        time < 1 ||
        time > 9007199254740991) {
      throw const FormatException('Invalid proof input');
    }
    final emptyHash = authDigest(const []);
    final hasUploadQuery = target.endsWith('/debug/submitdebug.php/upload/');
    if ((claims['query_hash'] != emptyHash) != hasUploadQuery) {
      throw const FormatException('Invalid proof query');
    }
    for (final field in ['ath', 'body_hash', 'query_hash']) {
      authDecodeBase64Url(claims[field] as String, length: 32);
    }
    for (final field in ['jti', 'op_id']) {
      authDecodeBase64Url(claims[field] as String, length: 16);
    }
    PublicJwk.fromJson((header['jwk'] as Map).cast<String, Object?>());
  }

  bool _validRecordingOpen(NativeKeyAlias alias, Map<String, Object?> control) {
    const required = {
      'protocol',
      'action',
      'kind',
      'audience',
      'environment',
      'recording_id',
      'started_at',
      'public_key',
      'ver',
      'thumbprint',
    };
    const stringLimits = {
      'who': 80,
      'model': 100,
      'power': 32,
      'radio_freq': 40
    };
    final expectedKind =
        alias.kind == NativeKeyKind.request ? 'registered' : 'local';
    final startedAt = control['started_at'];
    final version = control['ver'];
    final radio = control['public_key'];
    if (!required.every(control.containsKey) ||
        control.keys.any((key) =>
            !required.contains(key) &&
            !stringLimits.containsKey(key) &&
            key != 'power_dbm') ||
        control['action'] != 'open' ||
        control['kind'] != expectedKind ||
        control['audience'] != alias.server.audience ||
        control['environment'] != alias.server.name ||
        startedAt is! int ||
        startedAt < 1 ||
        version is! String ||
        version.trim().isEmpty ||
        utf8.encode(version).length > 40 ||
        radio is! String ||
        !RegExp(r'^[A-F0-9]{64}$').hasMatch(radio)) {
      return false;
    }
    authDecodeBase64Url(control['recording_id'] as String, length: 16);
    authDecodeBase64Url(control['thumbprint'] as String, length: 32);
    for (final entry in stringLimits.entries) {
      if (!control.containsKey(entry.key)) continue;
      final value = control[entry.key];
      if (value is! String || utf8.encode(value).length > entry.value) {
        return false;
      }
    }
    final frequency = control['radio_freq'];
    if (frequency is String &&
        !RegExp(r'^[0-9][0-9.,]{0,39}$').hasMatch(frequency)) {
      return false;
    }
    if (control.containsKey('power_dbm')) {
      final dbm = control['power_dbm'];
      if (!(dbm is int && dbm >= 0 && dbm <= 50 ||
          dbm is String &&
              RegExp(r'^-(?:[1-9]|[12][0-9]|30)$').hasMatch(dbm))) {
        return false;
      }
    }
    return true;
  }

  bool _validRecordingFinal(Map<String, Object?> control) {
    final count = control['chunk_count'];
    if (control['action'] != 'final' ||
        control.length != 6 ||
        count is! int ||
        count < 1 ||
        count > 8192) {
      return false;
    }
    authDecodeBase64Url(control['recording_id'] as String, length: 16);
    authDecodeBase64Url(control['opening_hash'] as String, length: 32);
    authDecodeBase64Url(control['chunks_hash'] as String, length: 32);
    return true;
  }

  String _inputText(Uint8List bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xef &&
        bytes[1] == 0xbb &&
        bytes[2] == 0xbf) {
      throw const FormatException('Unexpected UTF-8 BOM');
    }
    return utf8.decode(bytes);
  }
}
