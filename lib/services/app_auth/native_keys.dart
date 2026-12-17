import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';

import '../server_config.dart';
import 'models.dart';

enum NativeKeyFailure { unavailable, unsupported, denied, locked }

class NativeKeyException implements Exception {
  const NativeKeyException(this.failure);

  final NativeKeyFailure failure;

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

  Future<KeyInfo> createRequestKey(String audience, Uint8List? challenge,
      {String? alias}) async {
    if (challenge != null && challenge.length != 32) {
      throw const NativeKeyException(NativeKeyFailure.denied);
    }
    return _create('createRequestKey', audience, NativeKeyKind.request, alias,
        extra: {
          if (challenge != null) 'challenge': Uint8List.fromList(challenge)
        });
  }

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

  Future<Uint8List> appleEvidence(
      String alias, Uint8List hash, bool initial) async {
    final scoped = _parse(alias);
    if (scoped.kind != NativeKeyKind.apple || hash.length != 32) {
      throw const NativeKeyException(NativeKeyFailure.denied);
    }
    final evidence = await _invoke<Uint8List>('appleEvidence', scoped,
        {'hash': Uint8List.fromList(hash), 'initial': initial});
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
      throw const NativeKeyException(NativeKeyFailure.unsupported);
    } on PlatformException catch (e) {
      final failure = NativeKeyFailure.values.firstWhere(
        (failure) => failure.name == e.code,
        orElse: () => NativeKeyFailure.unavailable,
      );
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
    final text = utf8.decode(bytes);
    if (purpose == SignaturePurpose.requestProof) {
      if (alias.kind != NativeKeyKind.request) {
        throw const FormatException('Invalid proof key');
      }
      final parts = text.split('.');
      if (parts.length != 2) throw const FormatException('Invalid proof input');
      final header = _jsonObject(utf8.decode(authDecodeBase64Url(parts[0])));
      final claims = _jsonObject(utf8.decode(authDecodeBase64Url(parts[1])));
      final target = claims['htu'];
      if (header.length != 3 ||
          header['typ'] != 'dpop+jwt' ||
          header['alg'] != 'ES256' ||
          target is! String ||
          !target.startsWith('${alias.server.audience}/') ||
          claims.length != 8 ||
          (claims['htm'] != 'GET' && claims['htm'] != 'POST') ||
          claims['iat'] is! int) {
        throw const FormatException('Invalid proof input');
      }
      final uri = Uri.parse(target);
      if (uri.hasQuery ||
          uri.hasFragment ||
          uri.hasPort ||
          uri.host != alias.server.domain) {
        throw const FormatException('Invalid proof target');
      }
      for (final field in ['ath', 'body_hash', 'query_hash']) {
        authDecodeBase64Url(claims[field] as String, length: 32);
      }
      for (final field in ['jti', 'op_id']) {
        authDecodeBase64Url(claims[field] as String, length: 16);
      }
      PublicJwk.fromJson((header['jwk'] as Map).cast<String, Object?>());
      return;
    }

    final control = _jsonObject(text);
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
      AuthChallenge.fromJson(challenge);
    }
    final action = control['action'];
    final audience = control['audience'];
    final correctAudience = audience == alias.server.audience;
    final valid = switch (purpose) {
      SignaturePurpose.enrollment => alias.kind == NativeKeyKind.request &&
          correctAudience &&
          control['request_key_thumbprint'] is String &&
          AuthPurpose.values.any((p) =>
              p != AuthPurpose.firstBinding && p.wire == control['purpose']),
      SignaturePurpose.rotationPrevious =>
        alias.kind == NativeKeyKind.request &&
            correctAudience &&
            control['request_key_thumbprint'] is String &&
            control['purpose'] == 'rotate',
      SignaturePurpose.recordingOpen => correctAudience &&
          control['environment'] == alias.server.name &&
          action == 'open' &&
          control['kind'] ==
              (alias.kind == NativeKeyKind.request ? 'registered' : 'local'),
      SignaturePurpose.recordingFinal => action == 'final' &&
          control.length == 6 &&
          control['chunk_count'] is int &&
          authDecodeBase64Url(control['recording_id'] as String, length: 16)
              .isNotEmpty &&
          authDecodeBase64Url(control['opening_hash'] as String, length: 32)
              .isNotEmpty &&
          authDecodeBase64Url(control['chunks_hash'] as String, length: 32)
              .isNotEmpty,
      SignaturePurpose.firstBinding => alias.kind == NativeKeyKind.recording &&
          correctAudience &&
          control['purpose'] == 'first_binding' &&
          control['request_key_thumbprint'] is String,
      SignaturePurpose.requestProof => false,
    };
    if (!valid) throw const FormatException('Invalid signed control');
  }

  Map<String, Object?> _jsonObject(String text) =>
      (jsonDecode(text) as Map).cast<String, Object?>();
}
