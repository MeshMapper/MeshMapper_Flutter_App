import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/app_auth/recording_journal.dart';
import 'package:pointycastle/export.dart';

/// Faults surround real flush and rename operations in an isolated directory.
class RecordingDisk extends RecordingJournal {
  RecordingDisk(super.directory);
  bool refuse = false;
  bool Function(Map)? interruptBefore;
  bool Function(Map)? interruptAfter;

  @override
  Future<void> write(List<String> rows) async {
    bool interrupt(bool Function(Map)? fault) =>
        fault != null &&
        rows
            .where((row) => row.contains('"filename"'))
            .any((text) => fault(jsonDecode(text)));
    if (refuse || interrupt(interruptBefore)) throw const FileSystemException();
    await super.write(rows);
    if (interrupt(interruptAfter)) throw const FileSystemException();
  }
}

/// Disposable signing key for the local capture channel. The independent
/// verifier also checks the shared protocol vectors.
class FixtureSigner {
  static final curve = ECDomainParameters('prime256v1');
  static final scalar = BigInt.from(73879251);
  static final point = (curve.G * scalar)!;
  static Uint8List raw(BigInt value) => Uint8List.fromList([
        for (var i = 31; i >= 0; i--)
          ((value >> (i * 8)) & BigInt.from(255)).toInt()
      ]);
  static Map<String, Object> get jwk => {
        'kty': 'EC',
        'crv': 'P-256',
        'x': authBase64Url(raw(point.x!.toBigInteger()!)),
        'y': authBase64Url(raw(point.y!.toBigInteger()!)),
      };

  static Uint8List sign(Uint8List text, [BigInt? key]) {
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(
          true,
          PrivateKeyParameter<ECPrivateKey>(
              ECPrivateKey(key ?? scalar, curve)));
    final sig = signer.generateSignature(text) as ECSignature;
    return Uint8List.fromList([...raw(sig.r), ...raw(sig.s)]);
  }

  /// Signs as the named key of the shared protocol vectors.
  static Uint8List vector(String name, Uint8List text) => sign(
      text,
      BigInt.parse(
          sha256.convert(utf8.encode('mm-app-v1/test/key/$name')).toString(),
          radix: 16));

  static bool valid(Map jwk, Uint8List bytes, String signature) {
    final point = curve.curve.decodePoint(Uint8List.fromList([
      4,
      ...authDecodeBase64Url(jwk['x'], length: 32),
      ...authDecodeBase64Url(jwk['y'], length: 32)
    ]));
    final verifier = ECDSASigner(SHA256Digest())
      ..init(false, PublicKeyParameter<ECPublicKey>(ECPublicKey(point, curve)));
    final sig = authDecodeBase64Url(signature, length: 64);
    BigInt integer(int i) => sig
        .sublist(i, i + 32)
        .fold<BigInt>(BigInt.zero, (n, b) => (n << 8) + BigInt.from(b));
    return verifier.verifySignature(
        bytes, ECSignature(integer(0), integer(32)));
  }
}
