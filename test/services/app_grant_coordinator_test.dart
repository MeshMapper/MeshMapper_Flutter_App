import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/app_auth/mapping_authorization.dart';
import 'package:mesh_mapper/services/app_auth/auth_store.dart';
import 'package:mesh_mapper/services/app_auth/enrollment_client.dart';
import 'package:mesh_mapper/services/app_auth/grant_coordinator.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/app_auth/native_keys.dart';
import 'package:mesh_mapper/services/portal_account_service.dart';
import 'package:mesh_mapper/services/portal_token_store.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/pkce.dart';

String b(int seed, [int count = 16]) => authBase64Url(List.filled(count, seed));
http.Response reply(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status);
http.Response denial(AuthStatus status) =>
    reply({'reason': status.reason, 'success': false}, status.httpStatus!);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final contexts = jsonDecode(
      File('test/fixtures/app_auth/v1.json').readAsStringSync())['contexts'];
  const channel = MethodChannel(NativeKeys.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final records = <String, String>{};
  final keys = <String, Map>{};
  final methods = <String>[];
  final exchanges = <Map<String, dynamic>>[];
  final starts = <Map<String, String>>[];
  final browser = <Uri>[];
  late PortalAccountService portal;
  late InMemoryTokenStore tokens;
  late AuthStore store;
  late GrantCoordinator coordinator;
  late int time, generation, due;
  late String build;
  late bool personalBuild;
  late int manualUploads;
  AuthPlatform platform = AuthPlatform.android;
  FutureOr<http.Response> Function(Map<String, dynamic>)? respond;
  late String approval;
  http.Response? challengeReply;
  http.Response? consentReply;

  Future<http.Response> serve(http.Request request) async {
    if (request.url.path.contains('wardrive')) manualUploads++;
    expect(request.followRedirects, isFalse);
    if (request.url.path == '/portal_app_api.php') {
      expect(request.url.host, ServerConfig.portalHost);
      if (request.url.query == 'action=logout') return reply({'ok': true});
      expect(request.url.query, 'action=upload_start');
      expect(request.headers['authorization'], 'Bearer ${tokens.token}');
      starts.add(request.bodyFields);
      if (consentReply != null) return consentReply!;
      return reply({
        'consent_id': b(5),
        if (['portal_consent', 'portal_replace']
            .contains(request.bodyFields['purpose']))
          'proposed_request_id': approval
      });
    }
    expect(request.url.origin, store.audience);
    expect(request.headers.containsKey('authorization'), isFalse);
    final input = jsonDecode(request.body) as Map<String, dynamic>;
    if (request.url.path == '/app-auth/challenge') {
      if (challengeReply != null) return challengeReply!;
      final challenge = {...input}..remove('operation');
      expect(
          challenge.keys,
          unorderedEquals([
            'protocol',
            'purpose',
            'provider',
            'requested_scope',
            'audience',
            'install_id_or_empty'
          ]));
      return reply({
        ...challenge,
        'nonce': b(8, 32),
        'challenge_id': b(9),
        'expires_at': time + 120,
        'generation': input['install_id_or_empty'] == '' ? 0 : generation
      });
    }
    final grant = ['renew', 'recover', 'collect'].contains(input['purpose']);
    expect(request.url.path, grant ? '/app-auth/grant' : '/app-auth/enroll');
    expect(
        input.keys,
        unorderedEquals([
          'protocol',
          'audience',
          'purpose',
          'provider',
          'requested_scope',
          'install_id_or_empty',
          'operation',
          'challenge_id',
          'nonce',
          'jwk',
          'signature',
          if (input['provider'] == 'app_attest') ...[
            'apple_key_id',
            'assertion'
          ],
          if (input['purpose'] == 'rotate') 'old_signature',
          if (!grant && input['provider'] == 'portal') ...[
            'consent_code',
            'code_verifier'
          ] else if (!grant &&
              (input['purpose'] == 'enroll' ||
                  input['provider'] == 'android_key_attestation' ||
                  input['operation']['apple_attestation'] == 'initial'))
            'evidence'
        ]));
    exchanges.add(input);
    if (respond != null) return await respond!(input);
    if (['rotate', 'portal_replace', 'portal_consent']
            .contains(input['purpose']) &&
        input['install_id_or_empty'] != '') {
      generation++;
    }
    return reply({
      'install_id': b(7),
      'generation': generation,
      'access_token': b(exchanges.length, 32),
      'expires_in': 3600,
      'scopes': input['requested_scope'],
      'evidence_due_at':
          input['provider'] == 'android_key_attestation' ? due : null,
      if (input['provider'] == 'portal') 'approval_id': approval
    });
  }

  Future<void> open() async {
    store = await AuthStore.open(ServerConfig.environment.audience);
    coordinator = GrantCoordinator(
        store: store,
        platform: platform,
        portal: portal,
        client: EnrollmentClient(store.server, client: MockClient(serve)),
        build: build,
        personalBuild: personalBuild,
        now: () => DateTime.fromMillisecondsSinceEpoch(time * 1000));
  }

  Future<void> restart() async {
    coordinator.dispose();
    await store.close();
    await open();
  }

  setUp(() async {
    ServerConfig.useDev();
    records.clear();
    keys.clear();
    methods.clear();
    challengeReply = null;
    consentReply = null;
    exchanges.clear();
    starts.clear();
    browser.clear();
    respond = null;
    generation = 1;
    time = 1797206400;
    due = time + 86400;
    build = 'one';
    manualUploads = 0;
    personalBuild = false;
    approval = b(11);
    platform = AuthPlatform.android;
    tokens = InMemoryTokenStore()..token = b(2, 32);
    portal = PortalAccountService(
        client: MockClient(serve),
        store: tokens,
        launcher: (uri) async {
          browser.add(uri);
          return true;
        });
    await portal.init();
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      final site = args['audience'];
      if (call.method == 'readInstallationState') {
        return records.containsKey(site)
            ? {'status': 'present', 'record': records[site]}
            : {'status': 'absent'};
      }
      if (call.method == 'replaceInstallationState') {
        expect(args['expected_record'], records[site]);
        records[site] = args['record'];
        return {'status': 'committed'};
      }
      methods.add(call.method);
      final alias = args['alias'];
      switch (call.method) {
        case 'createRequestKey':
          keys.putIfAbsent(
              alias,
              () => contexts[keys.isEmpty ? 'android' : 'rotation']['jwk']
                  as Map);
          return {
            'alias': alias,
            'jwk': keys[alias],
            if (args['challenge'] != null)
              'certificate_chain':
                  List.generate(4, (i) => Uint8List.fromList([i]))
          };
        case 'readRequestKey':
          if (!keys.containsKey(alias)) {
            throw PlatformException(code: 'missing');
          }
          return {'alias': alias, 'jwk': keys[alias]};
        case 'sign':
          expect(keys.containsKey(alias), true);
          return Uint8List(64);
        case 'createAppleKey':
          return {'alias': alias, 'apple_key_id': base64.encode(Uint8List(32))};
        case 'appleEvidence':
          expect(args['apple_key_id'], store.state!.appleKeyId);
          return Uint8List.fromList([1]);
      }
      throw MissingPluginException();
    });
    await open();
  });
  tearDown(() async {
    coordinator.dispose();
    portal.dispose();
    await store.close();
    messenger.setMockMethodCallHandler(channel, null);
    ServerConfig.useLive();
  });
  Future<Grant> require() => coordinator.requireGrant(AuthScope.mapping);
  final failed = throwsA(isA<GrantFailure>());
  test('heartbeat_plus_batch_expiry', () async {
    final first = await require();
    time += 3600;
    final renewed = await Future.wait([require(), require()]);
    expect(renewed.first, same(renewed.last));
    expect(renewed.first.keyAlias, first.keyAlias);
    expect(exchanges.map((row) => row['purpose']), ['enroll', 'renew']);
    await coordinator.handleStatus(AuthStatus.grantExpired, forGrant: first);
    expect(await require(), same(renewed.first));
  });
  for (final offline in [false, true]) {
    test(offline ? 'record_offline_then_late_success' : 'timeout_dismissed',
        () async {
      final late = Completer<http.Response>();
      respond = (_) => late.future;
      var startedDrives = 0;
      final result = await coordinator.authorizeStart(
          timeout: const Duration(milliseconds: 100),
          prompt: (failure) async => offline ? StartChoice.offline : null,
          current: () => true);
      if (result == StartChoice.online) startedDrives++;
      expect(result, offline ? StartChoice.offline : null);
      late.complete(reply({
        'install_id': b(7),
        'generation': 1,
        'access_token': b(1, 32),
        'expires_in': 3600,
        'scopes': exchanges.single['requested_scope'],
        'evidence_due_at': due
      }));
      await pumpEventQueue();
      expect(startedDrives, 0);
      expect(manualUploads, 0);
      expect(exchanges.length, 1);
    });
  }
  test('verified_portal_logout', () async {
    final grant = await require();
    await portal.logout();
    expect(await require(), same(grant));
  });
  test('restored_install', () async {
    platform = AuthPlatform.ios;
    await restart();
    final grant = await require();
    final oldApple = store.state!.appleKeyAlias;
    records.clear();
    await restart();
    expect((await require()).keyAlias, isNot(grant.keyAlias));
    expect(store.state!.appleKeyAlias, isNot(oldApple));
    expect(exchanges.map((x) => x['purpose']), ['enroll', 'enroll']);
  });
  for (final target in [AuthPlatform.ios, AuthPlatform.android]) {
    test('lost rotation after restoration, no old K on ${target.name}',
        () async {
      platform = target;
      await restart();
      final old = await require();
      generation = 3;
      respond = (input) {
        expect(input['purpose'], 'rotate');
        generation = 4;
        throw TimeoutException('lost');
      };
      await expectLater(coordinator.verifyAgain(rotate: true), failed);
      expect(store.state!.generation, 1);
      keys.remove(old.keyAlias);
      final proposed = store.state!.proposedRequestKeyAlias;
      await restart();
      respond = null;
      final grant = await require();
      expect(grant.keyAlias, proposed);
      expect(grant.generation, 4);
      expect(exchanges.last['operation']['original_op_id'],
          exchanges[1]['operation']['op_id']);
    });
  }
  Future<void> unsupported() async {
    respond = (_) => denial(AuthStatus.verificationUnsupported);
    await expectLater(require(), failed);
    expect(coordinator.canConsent, true);
    respond = null;
  }

  Future<void> callback({bool cancel = false, String? nonce}) =>
      portal.handleAuthCallback(
          Uri.parse(PortalApi.redirectUri).replace(queryParameters: {
        'state': nonce ?? starts.last['state']!,
        if (cancel) 'error': 'access_denied' else 'consent_code': b(14, 32),
      }));
  Future<void> personal() async {
    await unsupported();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    await callback();
    expect((await require()).provider, AuthProvider.portal);
  }

  test(
      'explicit consent uses independent PKCE, exact callback and cold restart',
      () async {
    await unsupported();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    final start = starts.single;
    expect(
        start.keys,
        unorderedEquals([
          'state',
          'purpose',
          'thumbprint',
          'code_challenge',
          'code_challenge_method',
          'redirect_uri',
          'install_id_or_empty'
        ]));
    expect(start['code_challenge_method'], 'S256');
    expect(start['redirect_uri'], PortalApi.redirectUri);
    expect(start['state']!.length, 43);
    expect(browser.single.queryParameters,
        {'upload_authorize': '1', 'nonce': start['state']});
    expect(browser.single.origin, ServerConfig.portalUrl);
    await restart();
    final query = '?consent_code=${b(14, 32)}&state=${start['state']}';
    for (final bad in [
      '/$query',
      ':90$query',
      '$query#fragment',
      '$query&state=wrong',
      '$query&code=other'
    ]) {
      await portal
          .handleAuthCallback(Uri.parse('${PortalApi.redirectUri}$bad'));
    }
    await callback(nonce: b(1, 32));
    expect(coordinator.awaitingConsent, true);
    await Future.wait([callback(), callback()]);
    expect(exchanges.length, 2);
    expect(exchanges.last['purpose'], 'portal_consent');
    expect(exchanges.last['consent_code'], b(14, 32));
    expect(PkcePair.challengeFor(exchanges.last['code_verifier']),
        start['code_challenge']);
    expect(store.state!.approvalId, approval);
    expect(records.values.single, isNot(contains(b(14, 32))));
    expect(records.values.single, isNot(contains(tokens.token)));
  });
  test(
      'approval_pending collect, lost collect, password reauth and same account',
      () async {
    await unsupported();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    respond = (_) =>
        reply({'reason': 'approval_pending', 'request_id': approval}, 202);
    await callback();
    await restart();
    expect(coordinator.status, AuthStatus.approvalPending);
    await expectLater(require(), failed);
    respond = (_) => throw TimeoutException('lost');
    await expectLater(coordinator.verifyAgain(), failed);
    expect(exchanges.last['operation']['request_id'], approval);
    respond = (_) => denial(AuthStatus.signInRequired);
    await expectLater(coordinator.verifyAgain(), failed);
    expect(exchanges.last['operation']['prior_approval_id'], approval);
    expect(coordinator.status, AuthStatus.signInRequired);
    respond = null;
    await coordinator.beginConsent(AuthPurpose.portalReauth);
    expect(starts.last['request_id'], approval);
    await callback();
    expect((await require()).credentials.approvalId, approval);
  });
  test(
      'replacement canceled preserves A, lost switch uses A then proposed B for fresh sign-in',
      () async {
    await personal();
    final a = approval;
    final previous = await require();
    approval = b(12);
    await expectLater(
        coordinator.beginConsent(AuthPurpose.portalReplace), failed);
    await coordinator.beginConsent(AuthPurpose.portalReplace,
        confirmedReplacement: true);
    await callback(cancel: true);
    expect(await require(), same(previous));
    await coordinator.beginConsent(AuthPurpose.portalReplace,
        confirmedReplacement: true);
    expect(starts.last['approval_id'], a);
    respond = (_) => throw TimeoutException('lost');
    await callback();
    expect(store.state!.approvalId, a);
    generation++;
    await restart();
    respond = (_) => denial(AuthStatus.signInRequired);
    await expectLater(require(), failed);
    expect(exchanges.last['operation']['prior_approval_id'], a);
    expect(coordinator.status, AuthStatus.signInRequired);
    respond = null;
    await coordinator.beginConsent(AuthPurpose.portalReauth);
    expect(starts.last['approval_id'], approval);
    await callback();
    expect((await require()).credentials.approvalId, approval);
  });
  test('logout races renewal and invalidates only personal grant', () async {
    await personal();
    final previous = await require();
    time += 3600;
    final late = Completer<http.Response>();
    final sent = Completer<void>();
    respond = (_) {
      sent.complete();
      return late.future;
    };
    final renewal = require();
    await sent.future;
    await portal.logout();
    expect(coordinator.owns(previous), false);
    late.complete(reply({
      'install_id': b(7),
      'generation': 1,
      'access_token': b(1, 32),
      'expires_in': 3600,
      'scopes': exchanges.last['requested_scope'],
      'evidence_due_at': null,
      'approval_id': approval
    }));
    await expectLater(renewal, failed);
    await restart();
    await expectLater(require(), failed);
    expect(coordinator.status, AuthStatus.signInRequired);
  });
  test('lost initial personal outcome knows proposal before install ID',
      () async {
    await unsupported();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    respond = (_) => throw TimeoutException('lost');
    await callback();
    await restart();
    respond = (_) => denial(AuthStatus.signInRequired);
    await expectLater(require(), failed);
    expect(exchanges.last['install_id_or_empty'], '');
    expect(exchanges.last['operation'].containsKey('prior_approval_id'), false);
    await coordinator.beginConsent(AuthPurpose.portalReauth);
    expect(starts.last['request_id'], approval);
    respond = null;
    await callback();
    expect((await require()).credentials.approvalId, approval);
  });
  test(
      'earlier evidence deadline, lost unsupported denial under K1, explicit consent at newer generation',
      () async {
    due = time + 5;
    final old = await require();
    time += 5;
    respond = (_) => throw TimeoutException('lost');
    await expectLater(require(), failed);
    expect(exchanges.last['purpose'], 'rotate');
    generation++;
    respond = (input) => denial(input['jwk']['x'] == exchanges.first['jwk']['x']
        ? AuthStatus.verificationUnsupported
        : AuthStatus.proofInvalid);
    await expectLater(require(), failed);
    expect(exchanges.length, 4);
    expect(coordinator.canConsent, true);
    expect(store.state!.requestKeyAlias, old.keyAlias);
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    respond = null;
    await callback();
    expect((await require()).generation, 3);
    expect(store.state!.requestKeyAlias, old.keyAlias);
  });
  test('uncommitted enrollment retries identical envelope, never another nonce',
      () async {
    respond = (_) => throw TimeoutException('lost');
    await expectLater(require(), failed);
    await restart();
    respond = (input) {
      if (input['purpose'] == 'recover') {
        respond = null;
        return denial(AuthStatus.proofInvalid);
      }
      throw StateError('unexpected envelope');
    };
    await require();
    expect(exchanges.map((x) => x['purpose']), ['enroll', 'recover', 'enroll']);
    expect(jsonEncode(exchanges.first), jsonEncode(exchanges.last));
    expect(methods.where((name) => name == 'createRequestKey').length, 1);
  });
  test(
      'unavailable, rate limit and invalid proof cannot open a portal fallback',
      () async {
    respond = (_) => http.Response('', 429, headers: {'retry-after': '91'});
    await expectLater(require(), failed);
    await restart();
    time += 90;
    await expectLater(require(), failed);
    expect(exchanges.length, 1);
    await expectLater(
        coordinator.beginConsent(AuthPurpose.portalConsent), failed);
    time += 3;
    respond = (_) => denial(AuthStatus.proofInvalid);
    await expectLater(require(), failed);
    await expectLater(
        coordinator.beginConsent(AuthPurpose.portalConsent), failed);
    expect(starts, isEmpty);
  });
  test('obsolete revision never publishes delayed enrollment', () async {
    final late = Completer<http.Response>();
    final sent = Completer<void>();
    respond = (_) {
      sent.complete();
      return late.future;
    };
    final grant = require();
    await sent.future;
    ServerConfig.useLive();
    ServerConfig.useDev();
    late.complete(denial(AuthStatus.verificationUnsupported));
    await expectLater(grant, failed);
    expect(store.state!.installId, isNull);
    expect(coordinator.canConsent, false);
    expect(starts, isEmpty);
  });
  test(
      'withdrawal requires a new decision, personal rotation requires browser consent',
      () async {
    await personal();
    final old = await require();
    await coordinator.beginConsent(AuthPurpose.rotate);
    await callback();
    final next = await require();
    expect(next.keyAlias, isNot(old.keyAlias));
    await coordinator.handleStatus(AuthStatus.consentWithdrawn, forGrant: next);
    await restart();
    await expectLater(require(), failed);
    await expectLater(
        coordinator.beginConsent(AuthPurpose.portalReauth), failed);
    expect(coordinator.canConsent, true);
    approval = b(13);
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    await callback();
    expect((await require()).credentials.approvalId, approval);
  });
  test('heartbeat and queue share a renewal and preserve the drive clock',
      () async {
    final sends = <String>[];
    final gateway = MappingAuthorization(() => coordinator,
        send: (grant, leg, payload, id) async {
      expect(payload.containsKey('key'), false);
      sends.add(id);
      if (leg == 'auth') {
        return reply({
          'success': true,
          'session_id': 'TEST-1',
          'expires_at': time + 300,
          'tx_allowed': true,
          'rx_allowed': true,
          'resume_counter': 42
        });
      }
      expect(payload['session_id'], 'TEST-1');
      return reply({'success': true});
    });
    final api = ApiService(
        installation: gateway,
        client: MockClient((_) async => throw StateError('legacy')));
    addTearDown(api.dispose);
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    final expiry = api.sessionExpiresAt;
    final previous = await require();
    await coordinator.handleStatus(AuthStatus.grantExpired, forGrant: previous);
    await Future.wait<Object?>([
      api.sendHeartbeat(),
      api.uploadBatch([
        {'type': 'RX'}
      ])
    ]);
    expect(sends.length, 3);
    expect(exchanges.length, 2);
    expect(api.sessionId, 'TEST-1');
    expect(api.pingCounter, 42);
    expect(api.sessionExpiresAt, expiry);
    await coordinator.handleStatus(AuthStatus.installRevoked);
    expect(
        await api.uploadBatch([
          {'type': 'RX'}
        ]),
        UploadResult.held);
    expect(sends.length, 3);
    expect(api.sessionId, 'TEST-1');
  });

  test('logout cannot erase a withdrawal or restore a declined approval',
      () async {
    await personal();
    await coordinator.handleStatus(AuthStatus.consentWithdrawn);
    await portal.logout();
    await restart();
    expect(coordinator.status, AuthStatus.consentWithdrawn);
    expect(coordinator.canConsent, true);
  });

  test('uncommitted replacement with an expired code never adopts the proposal',
      () async {
    await personal();
    final a = approval;
    approval = b(15);
    await coordinator.beginConsent(AuthPurpose.portalReplace,
        confirmedReplacement: true);
    respond = (_) => throw TimeoutException('lost');
    await callback();
    await restart();
    respond = (input) => denial(input['purpose'] == 'recover'
        ? AuthStatus.proofInvalid
        : AuthStatus.signInRequired);
    await expectLater(require(), failed);
    expect(store.state!.approvalId, a);
    await coordinator.beginConsent(AuthPurpose.portalReauth);
    expect(starts.last['approval_id'], a);
  });

  test('expired personal response needs new explicit permission', () async {
    await unsupported();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    respond = (_) => denial(AuthStatus.signInRequired);
    await callback();
    expect(coordinator.canConsent, true);
    expect(coordinator.hasApplication, false);
  });

  test('invalidated enrollment from logout cannot replay a callback', () async {
    await unsupported();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    await portal.logout();
    await callback();
    expect(exchanges.length, 1);
    expect(coordinator.hasApplication, false);
    expect(coordinator.awaitingConsent, false);
  });

  test(
      'personal iOS build requires a separate consent and new approval after loss',
      () async {
    personalBuild = true;
    platform = AuthPlatform.ios;
    await restart();
    await expectLater(require(), failed);
    expect(exchanges, isEmpty);
    expect(coordinator.canConsent, true);
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    await callback();
    final original = await require();
    expect(methods.contains('createAppleKey'), false);
    keys.remove(original.keyAlias);
    await restart();
    await expectLater(require(), failed);
    expect(coordinator.keyMissing, true);
    await coordinator.startFreshInstallation();
    expect(coordinator.canConsent, true);
    await expectLater(require(), failed);
    expect(coordinator.hasApplication, false);
    expect(starts.length, 1);
  });

  test('lost K needs a new alias, never under a block or when key returns',
      () async {
    final first = await require();
    final key = keys.remove(first.keyAlias)!;
    await restart();
    await expectLater(require(), failed);
    expect(coordinator.keyMissing, true);
    keys[first.keyAlias] = key;
    await expectLater(coordinator.startFreshInstallation(), failed);
    expect(store.state!.requestKeyAlias, first.keyAlias);
    keys.clear();
    await expectLater(require(), failed);
    await coordinator.startFreshInstallation();
    expect((await require()).keyAlias, isNot(first.keyAlias));
    await coordinator.handleStatus(AuthStatus.installRevoked);
    keys.clear();
    await expectLater(coordinator.startFreshInstallation(), failed);
  });

  test(
      'build update rotates Android before deadline, revocation waits for user',
      () async {
    final first = await require();
    build = 'two';
    await restart();
    final next = await require();
    expect(next.keyAlias, isNot(first.keyAlias));
    expect(next.generation, 2);
    await coordinator.handleStatus(AuthStatus.installRevoked, forGrant: next);
    await restart();
    generation = 4;
    await expectLater(require(), failed);
    expect(exchanges.length, 2);
    expect((await coordinator.verifyAgain()).generation, 4);
  });

  test(
      'mapping retry keeps its operation ID and a radio block stops only that session',
      () async {
    final sends = <String>[];
    final gateway = MappingAuthorization(() => coordinator,
        send: (grant, leg, payload, id) async {
      sends.add(id);
      switch (sends.length) {
        case 1:
          return denial(AuthStatus.grantExpired);
        case 2:
          return reply({'success': true, 'session_id': 'S'});
        default:
          return denial(AuthStatus.radioRevoked);
      }
    });
    await gateway.post('auth', {});
    expect(sends.first, sends.last);
    final grant = await require();
    for (var i = 0; i < 2; i++) {
      await expectLater(gateway.post('wardrive', {'session_id': 'S'}), failed);
    }
    expect(sends.length, 3);
    expect(await require(), same(grant));
  });

  test('checkpoint with a foreign replay envelope never sends', () async {
    respond = (_) => throw TimeoutException('lost');
    await expectLater(require(), failed);
    final site = store.audience;
    final record = jsonDecode(records[site]!);
    final journal = jsonDecode(record['installation']['journal']);
    final request = jsonDecode(journal['envelope']);
    request['audience'] = 'https://wrong.invalid';
    journal['envelope'] = jsonEncode(request);
    record['installation']['journal'] = jsonEncode(journal);
    records[site] = jsonEncode(record);
    await expectLater(AuthStore.open(site), throwsA(isA<AuthStoreException>()));
    expect(exchanges.length, 1);
  });

  test('approval cannot be inferred from a recovery challenge refusal',
      () async {
    await personal();
    final a = approval;
    approval = b(21);
    await coordinator.beginConsent(AuthPurpose.portalReplace,
        confirmedReplacement: true);
    respond = (_) => throw TimeoutException('lost');
    await callback();
    await restart();
    challengeReply = denial(AuthStatus.signInRequired);
    await expectLater(require(), failed);
    expect(store.state!.approvalId, a);
    expect(coordinator.needsRecovery, true);
  });

  test('portal start backoff survives app restart and cannot start a browser',
      () async {
    await unsupported();
    consentReply = http.Response('', 503, headers: {'retry-after': '77'});
    await expectLater(
        coordinator.beginConsent(AuthPurpose.portalConsent), failed);
    await restart();
    await expectLater(
        coordinator.beginConsent(AuthPurpose.portalConsent), failed);
    expect(starts.length, 1);
    expect(browser, isEmpty);
  });

  test('malformed response never offers consent', () async {
    respond = (_) => http.Response(
        '{"success":false,"reason":"proof_invalid","reason":"verification_unsupported"}',
        403);
    await expectLater(require(), failed);
    expect(coordinator.canConsent, false);
    expect(coordinator.needsRecovery, true);
    expect(browser, isEmpty);
  });

  test('reinstall rejects an orphan Apple identifier and proves a new alias',
      () async {
    platform = AuthPlatform.ios;
    await restart();
    await require();
    final first = store.state!.appleKeyAlias;
    final identity = store.state!.appleKeyId;
    records.clear();
    await restart();
    await require();
    expect(store.state!.appleKeyAlias, isNot(first));
    expect(store.state!.appleKeyId, identity);
    expect(methods.where((name) => name == 'createAppleKey').length, 2);
  });

  test('restore of a personal installation requires a browser sign-in',
      () async {
    await personal();
    await coordinator.handleStatus(AuthStatus.installRevoked);
    generation += 2;
    await expectLater(coordinator.verifyAgain(), failed);
    expect(exchanges.length, 2);
    await coordinator.beginConsent(AuthPurpose.portalReauth);
    await callback();
    expect((await require()).generation, generation);
  });

  test('a timeout and retry while the original request runs coalesce',
      () async {
    final late = Completer<http.Response>();
    respond = (_) => late.future;
    final outcome = await coordinator.authorizeStart(
        current: () => true,
        timeout: const Duration(milliseconds: 100),
        prompt: (_) async {
          late.complete(reply({
            'install_id': b(7),
            'generation': 1,
            'access_token': b(9, 32),
            'expires_in': 3600,
            'scopes': exchanges.single['requested_scope'],
            'evidence_due_at': due
          }));
          return StartChoice.retry;
        });
    expect(outcome, StartChoice.online);
    expect(exchanges.length, 1);
  });

  test('a committed replacement recovered after logout never revives A',
      () async {
    await personal();
    approval = b(24);
    await coordinator.beginConsent(AuthPurpose.portalReplace,
        confirmedReplacement: true);
    respond = (_) => throw TimeoutException('lost');
    await callback();
    await portal.logout();
    await restart();
    generation++;
    respond = null;
    await expectLater(coordinator.verifyAgain(), failed);
    expect(store.state!.approvalId, approval);
    expect(coordinator.status, AuthStatus.signInRequired);
    await expectLater(require(), failed);
  });
  test('manual retry also requires the mapping scope', () async {
    await require();
    await coordinator.handleStatus(AuthStatus.installRevoked);
    respond = (_) => reply({
          'install_id': b(7),
          'generation': 1,
          'access_token': b(31, 32),
          'expires_in': 3600,
          'scopes': 'device.report',
          'evidence_due_at': due
        });
    var prompts = 0;
    final result = await coordinator.authorizeStart(
        current: () => true,
        prompt: (_) async => ++prompts == 1 ? StartChoice.retry : null);
    expect(result, isNull);
  });
  test(
      'expiry of a pending application in a new sign-in does not resend prior consent',
      () async {
    await unsupported();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    respond = (_) => throw TimeoutException('lost');
    await callback();
    await portal.logout();
    await restart();
    respond = (_) => denial(AuthStatus.proofInvalid);
    await expectLater(coordinator.verifyAgain(), failed);
    expect(
        exchanges.where((row) => row['purpose'] == 'portal_consent').length, 1);
  });
  test('first binding requests only mapping', () async {
    final client = EnrollmentClient(store.server, client: MockClient(serve));
    addTearDown(client.close);
    final op = AuthOperation.fromJson({
      'action': 'bind',
      'op_id': b(31),
      'platform': 'ios',
      'environment': 'dev',
      'recording_id': b(32),
      'manifest_hash': b(33, 32),
      'recording_key_thumbprint': b(34, 32)
    });
    expect(client.fields(op, AuthProvider.apple, b(7))['requested_scope'],
        'mapping');
  });
}
