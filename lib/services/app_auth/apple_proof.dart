import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'models.dart';
import 'native_keys.dart';

/// Prepare only the Apple fields of an exchange. The caller owns the durable
/// aliases, challenge and retry policy. No key allocation or method switch on
/// a failed attempt. A lost HTTP result needs recovery with a fresh challenge.
class AppleProof {
  const AppleProof({NativeKeys keys = const NativeKeys()}) : _keys = keys;

  final NativeKeys _keys;

  Future<Map<String, String>> prepare({
    required AuthChallenge challenge,
    required AuthOperation operation,
    required KeyInfo key,
    required AppleKeyInfo apple,
    KeyInfo? previous,
    required DateTime Function() now,
  }) async {
    const denied = NativeKeyException(NativeKeyFailure.denied);
    void checkContext() {
      if (now().millisecondsSinceEpoch ~/ 1000 >= challenge.expiresAt) {
        throw denied;
      }
    }

    final rotate = operation.purpose == AuthPurpose.rotate;
    final inputs = operation.toJson();
    final initial = operation.purpose == AuthPurpose.enroll ||
        inputs['apple_attestation'] == 'initial';
    late final Uint8List bytes;
    try {
      final id = base64.decode(apple.keyId);
      for (final alias in [
        key.alias,
        apple.alias,
        if (previous != null) previous.alias
      ]) {
        final scoped = NativeKeyAlias.parse(alias);
        if (scoped.server.audience != challenge.audience ||
            scoped.server.name != operation.environment ||
            scoped.kind !=
                (alias == apple.alias
                    ? NativeKeyKind.apple
                    : NativeKeyKind.request)) {
          throw denied;
        }
      }
      if (challenge.provider != AuthProvider.apple ||
          id.length != 32 ||
          base64.encode(id) != apple.keyId ||
          key.alias == apple.alias ||
          rotate != (previous != null) ||
          previous != null &&
              (previous.alias == apple.alias ||
                  previous.jwk.thumbprint == key.jwk.thumbprint ||
                  previous.jwk.thumbprint != inputs['old_key_thumbprint'])) {
        throw denied;
      }
      bytes = challenge.evidenceBytes(operation, key.jwk);
    } on FormatException {
      throw denied;
    }
    final hash = Uint8List.fromList(sha256.convert(bytes).bytes);
    checkContext();
    final signature = await _keys.sign(key.alias, bytes,
        purpose: SignaturePurpose.enrollment);
    final proof = {
      'apple_key_id': apple.keyId,
      'signature': authBase64Url(signature),
    };
    if (previous != null) {
      checkContext();
      proof['old_signature'] = authBase64Url(await _keys.sign(
          previous.alias, bytes,
          purpose: SignaturePurpose.rotationPrevious));
    }
    if (initial) {
      checkContext();
      proof['evidence'] = authBase64Url(await _keys
          .appleEvidence(apple.alias, hash, true, expectedKeyId: apple.keyId));
    }
    checkContext();
    proof['assertion'] = authBase64Url(await _keys
        .appleEvidence(apple.alias, hash, false, expectedKeyId: apple.keyId));
    checkContext();
    return proof;
  }
}
