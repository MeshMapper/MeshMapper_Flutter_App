import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/app_auth/android_proof.dart';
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
  final now = DateTime.fromMillisecondsSinceEpoch(1797206400000);
  final old = NativeKeyAlias.reserve(dev, NativeKeyKind.request);
  final next = NativeKeyAlias.reserve(dev, NativeKeyKind.request);
  final calls = <MethodCall>[];
  final chain = List.generate(4, (i) => Uint8List.fromList([i]));
  String? error;
  String? record;
  late AuthStore store;
  AuthChallenge challenge(String name,
          [Map<String, Object> extra = const {}]) =>
      AuthChallenge.fromJson(
          {...fixtures[name]['challenge'], 'audience': dev, ...extra});
  AuthOperation operation(String name) =>
      AuthOperation.fromJson(fixtures[name]['operation']);
  final install = challenge('rotation').installIdOrEmpty;
  final recovery = AuthOperation.fromJson({
    ...operation('recovery').toJson(),
    'original_op_id': operation('rotation').id,
  });
  InstallationState rotation({bool lost = false}) => InstallationState(
      requestKeyAlias: old,
      proposedRequestKeyAlias: next,
      installId: install,
      provider: AuthProvider.android,
      generation: 1,
      pendingOperation: operation('rotation'),
      recoveryOperation: lost ? recovery : null);
  const proof = AndroidProof();

  setUp(() async {
    calls.clear();
    error = record = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      if (call.method == 'readInstallationState') {
        return record == null
            ? {'status': 'absent'}
            : {'status': 'present', 'record': record};
      }
      if (call.method == 'replaceInstallationState') {
        expect(args['expected_record'], record);
        record = args['record'];
        return {'status': 'committed'};
      }
      calls.add(call);
      if (error != null) throw PlatformException(code: error!);
      if (call.method == 'sign') return Uint8List(64);
      expect(['createRequestKey', 'readRequestKey'], contains(call.method));
      return {
        'alias': args['alias'],
        'jwk': fixtures[args['alias'] == old ? 'android' : 'rotation']['jwk'],
        if (call.method == 'createRequestKey') 'certificate_chain': chain
      };
    });
    store = await AuthStore.open(dev);
  });
  tearDown(() async {
    await store.close();
    messenger.setMockMethodCallHandler(channel, null);
  });

  test(
      'stage rotation checkpoints before challenge and never replaces pending work',
      () async {
    await store.replace(InstallationState(
        requestKeyAlias: old,
        provider: AuthProvider.android,
        installId: install,
        generation: 1));
    final op = await proof.stageRotation(store, opId: operation('rotation').id);
    expect(op.toJson(), operation('rotation').toJson());
    expect(calls.single.method, 'readRequestKey');
    await store.close();
    store = await AuthStore.open(dev);
    expect(store.state!.pendingOperation!.toJson(), op.toJson());
    expect(store.state!.requestKeyAlias, old);
    final proposed = store.state!.proposedRequestKeyAlias!;
    expect(proposed, isNot(old));
    await expectLater(proof.stageRotation(store, opId: operation('android').id),
        throwsA(isA<NativeKeyException>()));
    expect(store.state!.proposedRequestKeyAlias, proposed);
    expect(calls.length, 1);
  });

  test('concurrent rotations on one handle cannot overwrite a pending alias',
      () async {
    await store.replace(InstallationState(
        requestKeyAlias: old,
        provider: AuthProvider.android,
        installId: install,
        generation: 1));
    final results = await Future.wait([
      for (final name in ['rotation', 'android'])
        proof
            .stageRotation(store, opId: operation(name).id)
            .then<String?>((op) => op.id, onError: (_) => null)
    ]);
    expect(results.whereType<String>(), [store.state!.pendingOperation!.id]);
  });

  test('key_creation hashes C before creating K and signs canonical E',
      () async {
    final op = operation('android');
    final c = challenge('android');
    await store.replace(InstallationState(
        requestKeyAlias: old,
        provider: AuthProvider.android,
        pendingOperation: op));
    final fields =
        await proof.prepare(store: store, challenge: c, now: () => now);
    expect(calls.map((m) => m.method), ['createRequestKey', 'sign']);
    expect(calls.first.arguments['challenge'],
        sha256.convert(c.challengeBytes(op)).bytes);
    expect(calls.last.arguments['bytes'],
        c.evidenceBytes(op, PublicJwk.fromJson(fixtures['android']['jwk'])));
    expect(fields['evidence'], chain.map(authBase64Url));
    expect(fields['jwk'], fixtures['android']['jwk']);
    expect(fields.containsKey('old_signature'), false);
    await expectLater(
        proof.prepare(
            store: store,
            challenge: c,
            now: () => now.add(const Duration(seconds: 120))),
        throwsA(isA<NativeKeyException>()));
    expect(calls.length, 2);
  });

  test('expired_evidence_or_update rotates a distinct key over identical bytes',
      () async {
    final due = now.add(const Duration(minutes: 1));
    for (final updated in [false, true]) {
      expect(
          AndroidProof.needsRotation(
              now: updated ? now : due, evidenceDue: due, updated: updated),
          true);
    }
    expect(
        AndroidProof.needsRotation(now: now, evidenceDue: due, updated: false),
        false);
    await store.replace(rotation());
    final fields = await proof.prepare(
        store: store, challenge: challenge('rotation'), now: () => now);
    expect(fields.containsKey('old_signature'), true);
    expect(calls.map((m) => m.arguments['alias']), [next, next, old]);
    expect(calls[1].arguments['bytes'], calls[2].arguments['bytes']);
    expect(calls[2].arguments['purpose'], 'rotation_previous');
    expect(store.state!.requestKeyAlias, old);
    expect(store.state!.proposedRequestKeyAlias, next);
  });

  test(
      'rotation_response_lost retains both and recovers without key generation',
      () async {
    await store.replace(rotation());
    await proof.prepare(
        store: store, challenge: challenge('rotation'), now: () => now);
    await store.close();
    store = await AuthStore.open(dev);
    expect(store.state!.requestKeyAlias, old);
    expect(store.state!.proposedRequestKeyAlias, next);
    await store.replace(rotation(lost: true));
    for (final denial in [false, true]) {
      calls.clear();
      final fields = await proof.prepare(
          store: store,
          challenge: challenge(
              'recovery', {'install_id_or_empty': install, 'generation': 2}),
          now: () => now,
          recoverUnsupported: denial);
      expect(calls.map((m) => m.method), ['readRequestKey', 'sign']);
      expect(calls.map((m) => m.arguments['alias']),
          everyElement(denial ? old : next));
      expect(fields.keys, unorderedEquals(['signature', 'jwk']));
    }
    await expectLater(
        proof.prepare(
            store: store, challenge: challenge('rotation'), now: () => now),
        throwsA(isA<NativeKeyException>()));
  });

  test(
      'unsupported_vs_network_error requires an authoritative unsupported decision',
      () async {
    expect(
        AndroidProof.offerPortal(AuthStatusReply.fromJson(
            403, {'success': false, 'reason': 'verification_unsupported'})),
        true);
    for (final status in [
      null,
      AuthStatusReply.fromJson(
          503, {'success': false, 'reason': 'verification_unavailable'}),
      AuthStatusReply.fromJson(
          403, {'success': false, 'reason': 'proof_invalid'})
    ]) {
      expect(AndroidProof.offerPortal(status), false);
    }
    await store.replace(rotation());
    for (error in ['unsupported', 'locked', 'unavailable', 'denied']) {
      await expectLater(
          proof.prepare(
              store: store, challenge: challenge('rotation'), now: () => now),
          throwsA(isA<NativeKeyException>()));
    }
    expect(store.state!.requestKeyAlias, old);
    expect(calls.every((m) => m.method == 'createRequestKey'), true);
  });

  test('reject generation rollback before allocating a replacement alias',
      () async {
    await store.replace(InstallationState(
        requestKeyAlias: old,
        proposedRequestKeyAlias: next,
        installId: install,
        provider: AuthProvider.android,
        generation: 2,
        pendingOperation: operation('rotation')));
    await expectLater(
        proof.prepare(
            store: store, challenge: challenge('rotation'), now: () => now),
        throwsA(isA<NativeKeyException>()));
    expect(calls, isEmpty);
    final restored = challenge('rotation', {'generation': 4});
    await proof.prepare(store: store, challenge: restored, now: () => now);
    expect(calls.first.arguments['challenge_context'],
        restored.challengeBytes(operation('rotation')));
  });
}
