import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/app_auth/apple_proof.dart';
import 'package:mesh_mapper/services/app_auth/auth_store.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/app_auth/native_keys.dart';
import 'package:mesh_mapper/services/server_config.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(NativeKeys.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final fixtures = jsonDecode(
      File('test/fixtures/app_auth/v1.json').readAsStringSync())['contexts'];
  final dev = ServerEnvironment.dev.audience;
  final key = KeyInfo(NativeKeyAlias.reserve(dev, NativeKeyKind.request),
      PublicJwk.fromJson(fixtures['apple']['jwk']));
  final apple = AppleKeyInfo(NativeKeyAlias.reserve(dev, NativeKeyKind.apple),
      base64.encode(List.filled(32, 9)));
  final now = DateTime.fromMillisecondsSinceEpoch(1797206400000);
  final received = <MethodCall>[];
  String? error;
  String? stored;

  setUp(() {
    received.clear();
    stored = null;
    error = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      received.add(call);
      if (error == 'locked' ||
          error != null && call.method == 'appleEvidence') {
        throw PlatformException(code: error!);
      }
      if (call.method == 'replaceInstallationState') {
        expect(call.arguments['expected_record'], stored);
        stored = call.arguments['record'];
        return {'status': 'committed'};
      }
      if (call.method == 'appleEvidence' &&
          call.arguments['apple_key_id'] != apple.keyId) {
        throw PlatformException(code: 'denied');
      }
      return switch (call.method) {
        'readInstallationState' => stored == null
            ? {'status': 'absent'}
            : {'status': 'present', 'record': stored},
        'sign' => Uint8List(64),
        'appleEvidence' =>
          Uint8List.fromList([call.arguments['initial'] == true ? 5 : 6]),
        _ => throw MissingPluginException(),
      };
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<Map<String, String>> prove(
      {String context = 'apple', KeyInfo? previous, DateTime? clock}) {
    final fixture = fixtures[context];
    return const AppleProof().prepare(
      challenge: AuthChallenge.fromJson(
          {...fixture['challenge'] as Map<String, dynamic>, 'audience': dev}),
      operation: AuthOperation.fromJson(fixture['operation']),
      key: key,
      apple: apple,
      previous: previous,
      now: () => clock ?? now,
    );
  }

  test('same_challenge_retry', () async {
    error = 'unavailable';
    await expectLater(prove(), throwsA(isA<NativeKeyException>()));
    error = null;
    final proof = await prove();
    expect(
        proof.keys,
        unorderedEquals(
            ['signature', 'apple_key_id', 'assertion', 'evidence']));
    expect(proof['apple_key_id'], apple.keyId);
    expect(proof['evidence'], 'BQ');
    expect(proof['assertion'], 'Bg');
    expect(received.map((e) => e.method),
        ['sign', 'appleEvidence', 'sign', 'appleEvidence', 'appleEvidence']);
    final signed = received[0].arguments['bytes'] as Uint8List;
    expect(jsonDecode(utf8.decode(signed))['request_key_thumbprint'],
        key.jwk.thumbprint);
    expect(received[2].arguments['bytes'], signed);
    for (final call in received.where((e) => e.method == 'appleEvidence')) {
      expect(call.arguments['alias'], apple.alias);
      expect(authBase64Url(call.arguments['hash']), authDigest(signed));
    }
    expect(received[1].arguments['initial'], true);
    expect(received[3].arguments['initial'], true);
    expect(received[4].arguments['initial'], false);
  });

  test('K_replaced_under_same_A', () async {
    final fixture = fixtures['apple_existing_a'];
    final old = KeyInfo(NativeKeyAlias.reserve(dev, NativeKeyKind.request),
        PublicJwk.fromJson(fixture['old_jwk']));
    final proof = await prove(context: 'apple_existing_a', previous: old);
    expect(
        proof.keys,
        unorderedEquals(
            ['signature', 'old_signature', 'apple_key_id', 'assertion']));
    expect(received.map((call) => call.arguments['alias']),
        [key.alias, old.alias, apple.alias]);
    expect(received[0].arguments['bytes'], received[1].arguments['bytes']);
    expect(received[1].arguments['purpose'], 'rotation_previous');
    expect(received.last.arguments['initial'], false);
  });

  test('first A under a portal installation includes both proofs', () async {
    final old = KeyInfo(NativeKeyAlias.reserve(dev, NativeKeyKind.request),
        PublicJwk.fromJson(fixtures['apple_first_a']['old_jwk']));
    final proof = await prove(context: 'apple_first_a', previous: old);
    expect(
        proof.keys,
        unorderedEquals([
          'signature',
          'old_signature',
          'apple_key_id',
          'evidence',
          'assertion'
        ]));
    expect(received.map((call) => call.arguments['alias']),
        [key.alias, old.alias, apple.alias, apple.alias]);
  });

  test('recovery and renewal keep the same K and A with fresh assertions',
      () async {
    final fixture = fixtures['recovery'];
    for (final recovery in [true, false]) {
      final proof = await const AppleProof().prepare(
        challenge: AuthChallenge.fromJson({
          ...fixture['challenge'] as Map<String, dynamic>,
          'audience': dev,
          'provider': 'app_attest',
          if (!recovery) ...{
            'purpose': 'renew',
            'generation': 1,
            'install_id_or_empty': fixtures['apple_existing_a']['challenge']
                ['install_id_or_empty'],
          },
        }),
        operation: AuthOperation.fromJson({
          'action': recovery ? 'recover' : 'refresh',
          'platform': 'ios',
          'environment': 'dev',
          'op_id': fixture['operation']['op_id'],
          if (recovery)
            'original_op_id': fixture['operation']['original_op_id'],
        }),
        key: key,
        apple: apple,
        now: () => now,
      );
      expect(proof.keys,
          unorderedEquals(['signature', 'apple_key_id', 'assertion']));
      expect(received.last.arguments['initial'], false);
    }
    expect(received.map((call) => call.arguments['alias']),
        [key.alias, apple.alias, key.alias, apple.alias]);
    expect(received[1].arguments['hash'], isNot(received[3].arguments['hash']));
  });

  test('wrong well-formed Apple ID cannot produce an enrollment proof',
      () async {
    final fixture = fixtures['apple'];
    await expectLater(
        const AppleProof().prepare(
          challenge: AuthChallenge.fromJson({
            ...fixture['challenge'] as Map<String, dynamic>,
            'audience': dev
          }),
          operation: AuthOperation.fromJson(fixture['operation']),
          key: key,
          apple: AppleKeyInfo(apple.alias, base64.encode(List.filled(32, 8))),
          now: () => now,
        ),
        throwsA(isA<NativeKeyException>()
            .having((e) => e.failure, 'failure', NativeKeyFailure.denied)));
    expect(received.last.arguments['apple_key_id'],
        base64.encode(List.filled(32, 8)));
  });

  test('before_first_unlock', () async {
    final store = await AuthStore.open(dev);
    final queued = AuthOperation.fromJson(fixtures['apple']['operation']);
    await store.replace(InstallationState(
      requestKeyAlias: key.alias,
      appleKeyAlias: apple.alias,
      appleKeyId: apple.keyId,
      provider: AuthProvider.apple,
      pendingOperation: queued,
    ));
    received.clear();
    error = 'locked';
    await expectLater(
        prove(),
        throwsA(isA<NativeKeyException>()
            .having((e) => e.failure, 'failure', NativeKeyFailure.locked)));
    expect(received.map((e) => e.method), ['sign']);
    await store.close();
    await expectLater(
        AuthStore.open(dev),
        throwsA(isA<AuthStoreException>()
            .having((e) => e.failure, 'failure', AuthStoreFailure.locked)));
    error = null;
    final resumed = await AuthStore.open(dev);
    expect(resumed.state?.pendingOperation?.id, queued.id);
    expect(resumed.state?.appleKeyId, apple.keyId);
    await prove();
    expect(received[3].arguments['alias'], resumed.state?.requestKeyAlias);
    await resumed.close();
  });

  test('reinstall_with_old_keychain_id', () async {
    final store = await AuthStore.open(dev);
    expect(store.state, isNull);
    expect(received.single.method, 'readInstallationState');
    await store.close();
  });

  test('expired challenge cannot call native services', () async {
    await expectLater(prove(clock: now.add(const Duration(seconds: 120))),
        throwsA(isA<NativeKeyException>()));
    expect(received, isEmpty);
  });
}
