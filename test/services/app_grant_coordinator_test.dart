import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:mesh_mapper/models/connection_state.dart' show ConnectionStep;
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/account_settings_page.dart';
import 'package:mesh_mapper/services/bluetooth/bluetooth_service.dart';
import 'package:mesh_mapper/services/meshcore/connection.dart';
import 'package:mesh_mapper/services/offline_session_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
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
import 'package:mesh_mapper/utils/store_links.dart';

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
  AuthPlatform platform = AuthPlatform.android;
  FutureOr<http.Response> Function(Map<String, dynamic>)? respond;
  late String approval;
  http.Response? challengeReply;
  http.Response? consentReply;
  bool appleOffline = false;
  int? profileId;

  Future<http.Response> serve(http.Request request) async {
    expect(request.followRedirects, isFalse);
    if (request.url.path == '/portal_app_api.php') {
      expect(request.url.host, ServerConfig.portalHost);
      if (request.url.query == 'action=me') {
        expect(request.headers['authorization'], 'Bearer ${tokens.token}');
        final id = profileId;
        return id == null
            ? reply({'ok': false})
            : reply({
                'ok': true,
                'user': {
                  'id': id,
                  'username': id == 1 ? 'first' : 'second',
                  'display_name': 'Driver'
                }
              });
      }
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
    appleOffline = false;
    exchanges.clear();
    starts.clear();
    browser.clear();
    respond = null;
    generation = 1;
    time = 1797206400;
    due = time + 86400;
    build = 'one';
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
    profileId = 1;
    expect(await portal.refreshMe(force: true), true);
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
          if (appleOffline) throw PlatformException(code: 'unsupported');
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
  Future<void> signIn(int id, {bool profile = true}) async {
    await portal.logout();
    tokens.token = b(id + 20, 32);
    await portal.init();
    profileId = profile ? id : null;
    if (profile) expect(await portal.refreshMe(force: true), true);
  }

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
    await signIn(2);
    approval = b(12);
    await expectLater(
        coordinator.beginConsent(AuthPurpose.portalReplace), failed);
    await coordinator.beginConsent(AuthPurpose.portalReplace,
        confirmedReplacement: true);
    await callback(cancel: true);
    expect(store.state!.approvalId, a);
    expect(coordinator.accountName, 'first');
    await expectLater(require(), failed);
    await coordinator.beginConsent(AuthPurpose.portalReplace,
        confirmedReplacement: true);
    expect(starts.last['approval_id'], a);
    respond = (_) => throw TimeoutException('lost');
    await callback();
    expect(store.state!.approvalId, a);
    generation++;
    await restart();
    respond = (_) => denial(AuthStatus.signInRequired);
    await expectLater(coordinator.verifyAgain(), failed);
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
    respond = (_) => denial(AuthStatus.proofInvalid);
    await expectLater(require(), failed);
    expect(store.state!.approvalId, a);
    expect(coordinator.needsRecovery, true);
    time += 125;
    await expectLater(coordinator.verifyAgain(), failed);
    expect(coordinator.needsRecovery, false);
    expect(store.state!.approvalId, a);
    await coordinator.beginConsent(AuthPurpose.portalReauth);
    expect(starts.last['approval_id'], a);
  });

  test('expired personal response needs new explicit permission', () async {
    await unsupported();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    respond = (_) => denial(AuthStatus.proofInvalid);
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

  for (final replacing in [true, false]) {
    test(
        'commit after negative recovery, refused replay keeps ${replacing ? "new owner" : "new key"}',
        () async {
      if (replacing) {
        await personal();
        await signIn(2);
        approval = b(22);
        await coordinator.beginConsent(AuthPurpose.portalReplace,
            confirmedReplacement: true);
      } else {
        await require();
      }
      final original = store.state!.requestKeyAlias;
      respond = (_) => throw TimeoutException('lost');
      if (replacing) {
        await callback();
      } else {
        await expectLater(coordinator.verifyAgain(rotate: true), failed);
      }
      final proposal = store.state!.proposedRequestKeyAlias;
      await restart();
      final observed = <String>[];
      respond = (input) {
        observed.add(input['purpose']);
        if (input['purpose'] != 'recover') {
          generation++;
          respond = null;
          if (!replacing) keys.remove(original);
        }
        return denial(AuthStatus.proofInvalid);
      };
      final recovered = await coordinator.verifyAgain();
      expect(observed, [
        'recover',
        if (!replacing) 'recover',
        replacing ? 'portal_replace' : 'rotate'
      ]);
      expect(exchanges.last['purpose'], 'recover');
      expect(recovered.keyAlias, proposal ?? original);
      if (replacing) expect(recovered.credentials.approvalId, approval);
    });
  }

  test(
      'expired consent code returns proof_invalid then allows fresh personal consent only',
      () async {
    await unsupported();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    respond = (_) => denial(AuthStatus.proofInvalid);
    await callback();
    expect(coordinator.canConsent, true);
    expect(coordinator.hasApplication, false);
    respond = null;
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    await callback();
    expect((await require()).provider, AuthProvider.portal);
  });

  test('wrong account proof leaves A eligible for same-owner reauth', () async {
    await personal();
    await signIn(2, profile: false);
    portal.hydrateAccount(const PortalAccount(
        id: 1, username: 'first', displayName: 'Stale cache'));
    await coordinator.beginConsent(AuthPurpose.portalReauth);
    respond = (_) => denial(AuthStatus.proofInvalid);
    await callback();
    expect(store.state!.approvalId, approval);
    await signIn(1);
    respond = null;
    await coordinator.beginConsent(AuthPurpose.portalReauth);
    await callback();
    expect((await require()).credentials.approvalId, approval);
  });

  test('cleared suspension permits explicit same-owner reauth only', () async {
    await personal();
    await coordinator.handleStatus(AuthStatus.accountSuspended);
    await restart();
    await expectLater(require(), failed);
    await expectLater(
        coordinator.beginConsent(AuthPurpose.portalReplace,
            confirmedReplacement: true),
        failed);
    await coordinator.beginConsent(AuthPurpose.portalReauth);
    await callback();
    expect((await require()).credentials.approvalId, approval);
  });

  test(
      'stale denial requires new Android evidence and retains the uncertain proposal',
      () async {
    due = time + 1;
    final k1 = await require();
    time += 2;
    respond = (_) => throw TimeoutException('lost');
    await expectLater(require(), failed);
    final k2 = store.state!.proposedRequestKeyAlias!;
    generation++;
    respond = (input) => input['jwk']['x'] == exchanges.first['jwk']['x']
        ? http.Response('', 503, headers: {'retry-after': '40'})
        : denial(AuthStatus.proofInvalid);
    await expectLater(require(), failed);
    expect(coordinator.canConsent, false);
    expect(store.state!.proposedRequestKeyAlias, k2);
    await restart();
    time += 130;
    due = time + 86400;
    respond = (input) {
      if (input['purpose'] == 'recover') {
        return input['jwk']['x'] == exchanges.first['jwk']['x']
            ? http.Response('', 503)
            : denial(AuthStatus.proofInvalid);
      }
      expect(input['purpose'], 'rotate');
      expect(records.values.single, contains(k2));
      expect(records.values.single, contains(k1.keyAlias));
      generation++;
      return reply({
        'install_id': b(7),
        'generation': generation,
        'access_token': b(21, 32),
        'expires_in': 3600,
        'scopes': input['requested_scope'],
        'evidence_due_at': due
      });
    };
    final refreshed = await coordinator.verifyAgain();
    expect(refreshed.generation, 3);
    expect(refreshed.keyAlias, isNot(k2));
    expect(refreshed.keyAlias, isNot(k1.keyAlias));
    expect(exchanges.last['evidence'], isNotNull);
  });

  test('hard denial while admission is in flight invalidates the late 200',
      () async {
    final sent = Completer<void>(), answer = Completer<http.Response>();
    final api = ApiService(
        client: MockClient(serve),
        installation: MappingAuthorization(() => coordinator,
            send: (_, __, ___, ____) async {
          sent.complete();
          return answer.future;
        }));
    addTearDown(api.dispose);
    final pending = api.requestAuth(
        reason: 'connect', publicKey: 'ab' * 32, lat: 0, lon: 0);
    await sent.future;
    time += 3600;
    final epoch = coordinator.authorityEpoch;
    respond = (_) => denial(AuthStatus.installRevoked);
    await expectLater(require(), failed);
    answer.complete(reply(
        {'success': true, 'session_id': 'late', 'expires_at': time + 300}));
    await expectLater(pending, failed);
    expect(api.sessionId, isNull);
    expect(coordinator.authorityEpoch, greaterThan(epoch));
  });

  test('manual and background grant renewal share a generation across scopes',
      () async {
    await require();
    time += 3600;
    final grants = await Future.wait([
      coordinator.verifyAgain(),
      require(),
      coordinator.requireGrant(AuthScope.deviceReport)
    ]);
    expect(exchanges.length, 2);
    expect(grants.toSet().length, 1);
  });

  test('a post-logout caller cannot join a previous unresolved renewal',
      () async {
    await personal();
    final late = Completer<http.Response>(), sent = Completer<void>();
    time += 3600;
    respond = (_) {
      sent.complete();
      return late.future;
    };
    final older = require();
    await sent.future;
    await portal.logout();
    final next = require();
    final status = await next
        .then<AuthStatus?>((_) => null,
            onError: (Object error) => (error as GrantFailure).status)
        .timeout(const Duration(milliseconds: 80), onTimeout: () => null);
    late.complete(denial(AuthStatus.signInRequired));
    await expectLater(older, failed);
    await expectLater(next, failed);
    expect(status, AuthStatus.signInRequired);
  });

  for (final local in [true, false]) {
    test(
        'optional Apple upgrade rolls back tentative A on ${local ? "local" : "server"} refusal',
        () async {
      personalBuild = true;
      platform = AuthPlatform.ios;
      await restart();
      await coordinator.beginConsent(AuthPurpose.portalConsent);
      await callback();
      final personalKey = (await require()).keyAlias;
      appleOffline = local;
      respond = (_) => denial(AuthStatus.proofInvalid);
      await expectLater(coordinator.verifyAgain(rotate: true), failed);
      expect(store.state!.appleKeyId, isNull);
      expect(store.state!.requestKeyAlias, personalKey);
      expect(store.state!.pendingOperation, isNull);
      await restart();
      respond = null;
      appleOffline = false;
      if (local) {
        expect((await require()).provider, AuthProvider.portal);
      } else {
        await expectLater(require(), failed);
      }
      expect((await coordinator.verifyAgain(rotate: local)).provider,
          AuthProvider.apple);
      expect(exchanges.last['operation']['apple_attestation'], 'initial');
    });
  }

  for (final status in [
    AuthStatus.updateRequired,
    AuthStatus.verificationUnavailable,
    AuthStatus.rateLimited
  ]) {
    test('admission delivers typed ${status.reason} to callers', () async {
      final api = ApiService(
          client: MockClient(serve),
          installation: MappingAuthorization(() => coordinator,
              send: (_, __, ___, ____) async => denial(status)));
      addTearDown(api.dispose);
      await expectLater(
          api.requestAuth(
              reason: 'connect', publicKey: 'ab' * 32, lat: 0, lon: 0),
          throwsA(isA<GrantFailure>()
              .having((failure) => failure.status, 'status', status)));
      expect(api.sessionId, isNull);
    });
  }
  test('lost Apple upgrade refused after restart discards tentative A',
      () async {
    personalBuild = true;
    platform = AuthPlatform.ios;
    await restart();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    await callback();
    respond = (_) => throw TimeoutException('lost');
    await expectLater(coordinator.verifyAgain(rotate: true), failed);
    await restart();
    respond = (_) => denial(AuthStatus.proofInvalid);
    await expectLater(coordinator.verifyAgain(), failed);
    time += 140;
    await expectLater(coordinator.verifyAgain(), failed);
    expect(store.state!.appleKeyAlias, isNull);
    expect(store.state!.appleKeyId, isNull);
  });

  test('an advanced generation cannot discard a proposal on negative probes',
      () async {
    await require();
    respond = (_) => throw TimeoutException('late');
    await expectLater(coordinator.verifyAgain(rotate: true), failed);
    generation++;
    time += 125;
    final k2 = store.state!.proposedRequestKeyAlias;
    respond = (_) => denial(AuthStatus.proofInvalid);
    await expectLater(coordinator.verifyAgain(), failed);
    expect(store.state!.proposedRequestKeyAlias, k2);
    expect(coordinator.canConsent, false);
    respond = null;
    expect((await coordinator.verifyAgain()).keyAlias, k2);
  });

  test('a fresh hard denial during recovery retains the uncertain proposal',
      () async {
    await require();
    respond = (_) => throw TimeoutException('late');
    await expectLater(coordinator.verifyAgain(rotate: true), failed);
    generation++;
    final k2 = store.state!.proposedRequestKeyAlias;
    respond = (_) => denial(AuthStatus.buildBlocked);
    await expectLater(coordinator.verifyAgain(), failed);
    expect(store.state!.proposedRequestKeyAlias, k2);
    expect(coordinator.canConsent, false);
    respond = null;
    expect((await coordinator.verifyAgain()).keyAlias, k2);
  });

  test(
      'parallel renewal at a generation change rechecks scope in serialized work',
      () async {
    due = time + 1;
    await require();
    time += 2;
    due = time + 86400;
    final entered = Completer<void>();
    final complete = Completer<http.Response>();
    respond = (input) {
      entered.complete();
      return complete.future;
    };
    final first = require();
    await entered.future;
    final second = coordinator.verifyAgain();
    final third = coordinator.requireGrant(AuthScope.deviceReport);
    complete.complete(reply({
      'install_id': b(7),
      'generation': ++generation,
      'access_token': b(35, 32),
      'expires_in': 3600,
      'scopes': exchanges.last['requested_scope'],
      'evidence_due_at': due
    }));
    final grants = await Future.wait([first, second, third]);
    expect(grants.toSet().length, 1);
    expect(grants.first.generation, 2);
    expect(exchanges.length, 2);
    expect(await coordinator.verifyAgain(), same(grants.first));
  });

  late _SyntheticApi api;
  late OfflineSessionService offline;
  Future<AppStateProvider> provider(SignedMappingPost send,
      {bool connected = false, bool recording = false}) async {
    SharedPreferences.setMockInitialValues({});
    offline = OfflineSessionService();
    await offline.init();
    api = _SyntheticApi(MappingAuthorization(() => coordinator, send: send));
    final app = _SyntheticProvider(
        recording: recording,
        bluetooth: _Radio(),
        connection: _Connection(),
        sessions: offline,
        auth: coordinator,
        api: api,
        connected: connected,
        timeout: const Duration(milliseconds: 100),
        position: Position(
            latitude: 0,
            longitude: 0,
            timestamp: DateTime.now(),
            accuracy: 1,
            altitude: 0,
            altitudeAccuracy: 0,
            heading: 0,
            headingAccuracy: 0,
            speed: 0,
            speedAccuracy: 0));
    app.installerStoreReader = () async => 'com.android.vending';
    addTearDown(app.dispose);
    return app;
  }

  for (final record in [true, false]) {
    test(record ? 'record_offline_then_late_success' : 'timeout_dismissed',
        () async {
      var sends = 0;
      final app = await provider((_, __, ___, ____) async {
        sends++;
        return reply({});
      });
      final answer = Completer<http.Response>();
      respond = (_) => answer.future;
      app.verificationPrompt = (failure, allowOffline, link) async {
        expect(allowOffline, true);
        return record ? StartChoice.offline : null;
      };
      final proceed =
          await app.authorizeConnection(ServerConfig.revision.value);
      expect(proceed, record);
      expect(app.offlineMode, record);
      answer.complete(reply({
        'install_id': b(7),
        'generation': 1,
        'access_token': b(41, 32),
        'expires_in': 3600,
        'scopes': exchanges.single['requested_scope'],
        'evidence_due_at': due
      }));
      await pumpEventQueue();
      expect(app.isConnected, false);
      expect(api.sessionId, isNull);
      expect(sends, 0);
      expect(app.offlineMode, record);
      expect(offline.sessionCount, 0);
    });
  }

  test('provider logout after admission prevents connection completion',
      () async {
    await personal();
    final app = await provider((_, __, ___, ____) async => reply(
        {'success': true, 'session_id': 'live', 'expires_at': time + 300}));
    expect(await app.authorizeConnection(ServerConfig.revision.value), true);
    final result = await app.createAuthCallback()();
    expect(result?['success'], true);
    expect(app.canCompleteConnection, true);
    expect(app.acceptConnectionStep(ConnectionStep.channelSetup), true);
    await portal.logout();
    expect(app.acceptConnectionStep(ConnectionStep.connected), false);
    expect(app.isConnected, false);
  });

  for (final status in [
    AuthStatus.updateRequired,
    AuthStatus.verificationUnavailable,
    AuthStatus.rateLimited
  ]) {
    for (final manual in [true, false]) {
      test(
          'provider ${manual ? "saved" : "live"} admission presents ${status.reason} once',
          () async {
        var sends = 0;
        final app = await provider((_, __, ___, ____) async {
          sends++;
          return denial(status);
        });
        final prompts = <GrantFailure>[];
        app.verificationPrompt = (failure, allowOffline, link) async {
          prompts.add(failure);
          expect(allowOffline, !manual);
          expect(link != null, status == AuthStatus.updateRequired);
          return null;
        };
        if (manual) {
          await offline.saveSession([
            {'type': 'RX'}
          ], deviceName: 'Radio', devicePublicKey: 'aa' * 32);
          final original = offline.sessions.single;
          final result =
              await app.uploadOfflineSessionWithAuth(original.filename);
          expect(
              result,
              status == AuthStatus.updateRequired
                  ? OfflineUploadResult.updateRequired
                  : OfflineUploadResult.authFailed);
          expect(offline.sessions.single, same(original));
        } else {
          expect(
              await app.authorizeConnection(ServerConfig.revision.value), true);
          final result = await app.createAuthCallback()();
          expect(result?['success'], false);
        }
        expect(prompts.single.status, status);
        if (status != AuthStatus.updateRequired) {
          expect(prompts.single.retryAfter, isNotNull);
        }
        expect(sends, 1);
        expect(app.offlineMode, false);
        expect(api.sessionId, isNull);
      });
    }
  }

  for (final status in [
    AuthStatus.updateRequired,
    AuthStatus.verificationUnavailable
  ]) {
    test('go online offers ${status.reason} and remains offline if dismissed',
        () async {
      var sends = 0;
      final app = await provider((_, __, ___, ____) async {
        sends++;
        return denial(status);
      }, connected: true, recording: true);
      final prompts = <AuthStatus>[];
      app.verificationPrompt = (failure, allowOffline, link) async {
        prompts.add(failure.status);
        expect(allowOffline, false);
        expect(link,
            status == AuthStatus.updateRequired ? StoreLinks.playStore : null);
        return null;
      };
      final result = await app.retryOnlineMode();
      expect(result.success, false);
      expect(prompts, [status], reason: result.error);
      expect(sends, 1);
      expect(app.offlineMode, true);
      expect(api.sessionId, isNull);
    });
  }

  test(
      'manual upload retries only on driver action then sends exactly one batch',
      () async {
    final actions = <String>[];
    final app = await provider((grant, route, body, id) async {
      actions.add(body['reason'] ?? route);
      if (actions.length == 1) {
        return http.Response('', 503, headers: {'retry-after': '5'});
      }
      if (body['reason'] == 'connect') {
        expect(body['offline_mode'], true);
        return reply({
          'success': true,
          'session_id': 'isolated',
          'expires_at': time + 300
        });
      }
      expect(body['session_id'], 'isolated');
      return reply({'success': true});
    });
    await offline.saveSession([
      {'type': 'RX'}
    ], deviceName: 'Radio', devicePublicKey: 'aa' * 32);
    final original = offline.sessions.single;
    app.verificationPrompt = (failure, allowOffline, link) async {
      expect(allowOffline, false);
      expect(
          failure.retryAfter, greaterThanOrEqualTo(const Duration(seconds: 5)));
      expect(offline.sessions.single, same(original));
      expect(actions, ['connect']);
      time += 6;
      return StartChoice.retry;
    };
    expect(await app.uploadOfflineSession(original.filename), true);
    expect(actions, ['connect', 'connect', 'wardrive', 'disconnect']);
    expect(offline.sessions.single.uploaded, true);
    expect(api.sessionId, isNull);
  });

  test('a saved update takes the channel route exactly once', () async {
    final app = await provider(
        (_, __, ___, ____) async => denial(AuthStatus.updateRequired));
    await offline.saveSession([
      {'type': 'RX'}
    ], deviceName: 'Radio', devicePublicKey: 'aa' * 32);
    final original = offline.sessions.single;
    final updates = <AppUpdateRequirement>[];
    app.verificationPrompt = (_, __, ___) async => fail('duplicate prompt');
    final result = await app.uploadOfflineSessionWithAuth(original.filename,
        onUpdateRequired: updates.add);
    expect(result, OfflineUploadResult.updateRequired);
    expect(updates.single.link, StoreLinks.playStore);
    expect(offline.sessions.single, same(original));
  });

  for (final cancel in [false, true]) {
    test('late admission offline choice after cancel=$cancel', () async {
      final app = await provider((_, __, ___, ____) async =>
          denial(AuthStatus.verificationUnavailable));
      final presented = Completer<void>(), choice = Completer<StartChoice>();
      app.verificationPrompt = (_, allowOffline, __) async {
        expect(allowOffline, true);
        presented.complete();
        return choice.future;
      };
      expect(await app.authorizeConnection(ServerConfig.revision.value), true);
      final result = app.createAuthCallback()();
      await presented.future;
      if (cancel) app.cancelVerification();
      choice.complete(StartChoice.offline);
      expect((await result)?['reason'],
          cancel ? 'upload_paused' : 'record_offline');
      expect(app.offlineMode, !cancel);
      expect(api.sessionId, isNull);
      expect(offline.sessionCount, 0);
    });
  }

  test('account change during delayed admission cannot resume the drive',
      () async {
    await personal();
    final app = await provider(
        (_, __, ___, ____) async => denial(AuthStatus.rateLimited));
    app.verificationPrompt = (_, __, ___) async {
      await signIn(2);
      time += 61;
      return StartChoice.retry;
    };
    expect(await app.authorizeConnection(ServerConfig.revision.value), true);
    final result = await app.createAuthCallback()();
    expect(result?['reason'], 'upload_paused');
    expect(app.canCompleteConnection, false);
    expect(api.sessionId, isNull);
  });

  test('saved upload cannot stop another radio heartbeat', () async {
    final app = await provider((grant, leg, payload, id) async {
      if (leg == 'auth') {
        return reply({
          'success': true,
          'session_id': payload['offline_mode'] == true ? 'saved' : 'live',
          'expires_at': time + 300
        });
      }
      return denial(AuthStatus.radioRevoked);
    }, connected: true);
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    await api.requestAuth(
        reason: 'connect',
        publicKey: 'bb' * 32,
        lat: 0,
        lon: 0,
        skipSessionStore: true,
        offlineMode: true);
    final before = api.disabled;
    await api.uploadBatchWithSessionId([
      {'type': 'RX'}
    ], 'saved');
    expect(api.disabled, before);
    await api.uploadBatch([
      {'type': 'RX'}
    ]);
    expect(api.disabled, greaterThan(before));
    expect(app.isConnected, true);
  });

  Future<Grant> interruptedAndroid() async {
    due = time + 1;
    final k1 = await require();
    time += 2;
    respond = (_) => throw TimeoutException('lost');
    await expectLater(require(), failed);
    generation++;
    return k1;
  }

  for (final lost in [false, true]) {
    test(
        'fresh unsupported after stale Android denial resolves both proposals, lost=$lost',
        () async {
      final k1 = await interruptedAndroid();
      final k2 = store.state!.proposedRequestKeyAlias;
      respond = (input) => input['jwk']['x'] == exchanges.first['jwk']['x']
          ? http.Response('', 503)
          : denial(AuthStatus.proofInvalid);
      await expectLater(require(), failed);
      expect(coordinator.canConsent, false);
      time += 130;
      await restart();
      respond = (input) {
        expect(input['purpose'], 'rotate');
        expect(records.values.single, contains(k2));
        generation++;
        if (lost) throw TimeoutException('lost fresh decision');
        return denial(AuthStatus.verificationUnsupported);
      };
      await expectLater(coordinator.verifyAgain(), failed);
      if (lost) {
        expect(coordinator.canConsent, false);
        await restart();
        respond = (input) => input['jwk']['x'] == exchanges.first['jwk']['x']
            ? denial(AuthStatus.verificationUnsupported)
            : denial(AuthStatus.proofInvalid);
        await expectLater(coordinator.verifyAgain(), failed);
      }
      expect(coordinator.status, AuthStatus.verificationUnsupported);
      expect(coordinator.needsRecovery, false);
      expect(coordinator.canConsent, true);
      expect(store.state!.requestKeyAlias, k1.keyAlias);
      expect(store.state!.generation, 1);
      expect(store.state!.proposedRequestKeyAlias, isNull);
      expect(records.values.single, isNot(contains(k2)));
      await restart();
      respond = null;
      await coordinator.beginConsent(AuthPurpose.portalConsent);
      await callback();
      final approved = await require();
      expect(approved.provider, AuthProvider.portal);
      expect(approved.generation, 4);
      expect(approved.keyAlias, k1.keyAlias);
    });
  }

  test('driver retry in outage prompt reattests after an Android stale denial',
      () async {
    final k1 = await interruptedAndroid();
    final app = await provider(
        (_, __, ___, ____) async => fail('no drive was started'));
    final prompts = <AuthStatus>[];
    respond = (input) {
      if (input['purpose'] == 'recover') {
        return input['jwk']['x'] == exchanges.first['jwk']['x']
            ? http.Response('', 503, headers: {'retry-after': '5'})
            : denial(AuthStatus.proofInvalid);
      }
      expect(input['purpose'], 'rotate');
      expect(input['evidence'], isNotNull);
      return reply({
        'install_id': b(7),
        'generation': ++generation,
        'access_token': b(40, 32),
        'expires_in': 3600,
        'scopes': input['requested_scope'],
        'evidence_due_at': time + 86400
      });
    };
    app.verificationPrompt = (failure, allowOffline, _) async {
      prompts.add(failure.status);
      expect(allowOffline, true);
      expect(coordinator.canConsent, false);
      expect(
          failure.retryAfter, greaterThanOrEqualTo(const Duration(seconds: 5)));
      time += 6;
      return prompts.length == 1 ? StartChoice.retry : null;
    };
    expect(await app.authorizeConnection(ServerConfig.revision.value), true);
    expect(prompts, [AuthStatus.verificationUnavailable]);
    expect((await require()).keyAlias, isNot(k1.keyAlias));
    expect(store.state!.generation, 3);
    expect(api.sessionId, isNull);
  });

  test(
      'outage retry during admission can finish interrupted Android reattestation',
      () async {
    due = time + 1;
    var admissions = 0;
    final app = await provider((grant, route, body, op) async {
      admissions++;
      if (admissions == 1) {
        time += 2;
        respond = (_) {
          generation++;
          throw TimeoutException('lost');
        };
        return denial(AuthStatus.grantExpired);
      }
      return reply(
          {'success': true, 'session_id': 'live', 'expires_at': time + 300});
    });
    expect(await app.authorizeConnection(ServerConfig.revision.value), true);
    var prompts = 0;
    app.verificationPrompt = (failure, allowOffline, _) async {
      if (++prompts == 1) {
        respond = (input) {
          if (input['purpose'] == 'recover') {
            return input['jwk']['x'] == exchanges.first['jwk']['x']
                ? http.Response('', 503, headers: {'retry-after': '5'})
                : denial(AuthStatus.proofInvalid);
          }
          return reply({
            'install_id': b(7),
            'generation': ++generation,
            'access_token': b(40, 32),
            'expires_in': 3600,
            'scopes': input['requested_scope'],
            'evidence_due_at': time + 86400
          });
        };
      } else {
        expect(failure.retryAfter, isNotNull);
        time += 6;
      }
      return prompts <= 2 ? StartChoice.retry : null;
    };
    final result = await app.createAuthCallback()();
    expect(result?['success'], true);
    expect(prompts, 2);
    expect(admissions, 2);
    expect(store.state!.generation, 3);
    expect(api.sessionId, 'live');
  });

  for (final target in [AuthPlatform.ios, AuthPlatform.android]) {
    for (final manual in [true, false]) {
      test(
          'interrupted renewal after restoration on ${target.name}, direct retry=$manual',
          () async {
        platform = target;
        await restart();
        final first = await require();
        final epoch = coordinator.authorityEpoch;
        time += 3600;
        respond = (_) => throw TimeoutException('lost renewal');
        await expectLater(require(), failed);
        expect(exchanges.last['purpose'], 'renew');
        generation += 2;
        time += 125;
        await restart();
        respond = null;
        if (!manual) {
          await expectLater(require(), failed);
          await expectLater(require(), failed);
          expect(exchanges.length, 2);
        }
        final renewed = await coordinator.verifyAgain();
        expect(renewed.keyAlias, first.keyAlias);
        expect(renewed.installId, first.installId);
        expect(renewed.generation, 3);
        expect(coordinator.authorityEpoch, greaterThan(epoch));
        expect(
            exchanges.map((e) => e['purpose']), ['enroll', 'renew', 'renew']);
        expect(exchanges.last['operation']['op_id'],
            isNot(exchanges[1]['operation']['op_id']));
        expect(coordinator.canConsent, false);
      });
    }
  }

  test(
      'interrupted personal renewal after restoration needs fresh browser reauth',
      () async {
    await personal();
    final first = await require();
    time += 3600;
    respond = (_) => throw TimeoutException('lost renewal');
    await expectLater(require(), failed);
    generation += 2;
    await restart();
    respond = null;
    await expectLater(coordinator.verifyAgain(), failed);
    expect(coordinator.needsRecovery, false);
    expect(coordinator.status, AuthStatus.signInRequired);
    await expectLater(require(), failed);
    await coordinator.beginConsent(AuthPurpose.portalReauth);
    expect(starts.last['approval_id'], approval);
    await callback();
    final fresh = await require();
    expect(fresh.generation, 3);
    expect(fresh.keyAlias, first.keyAlias);
  });

  Future<Grant> restorePersonalWithHold(AuthStatus hold,
      {bool relogin = true}) async {
    await personal();
    final original = await require();
    await coordinator.handleStatus(hold, forGrant: original);
    respond = (_) => throw TimeoutException('lost manual renewal');
    await expectLater(coordinator.verifyAgain(), failed);
    expect(exchanges.last['purpose'], 'renew');
    expect(coordinator.needsRecovery, true);
    if (relogin) await signIn(1);
    generation += 2;
    await restart();
    respond = null;
    await expectLater(coordinator.verifyAgain(), failed);
    expect(coordinator.needsRecovery, false);
    expect(store.state!.generation, 1);
    expect(store.state!.approvalId, approval);
    expect(coordinator.status, hold);
    await expectLater(require(), failed);
    await expectLater(coordinator.verifyAgain(), failed);
    return original;
  }

  testWidgets(
      'personal restoration after update hold and logout offers same-account browser proof',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await restorePersonalWithHold(AuthStatus.updateRequired);
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: app, child: const MaterialApp(home: AccountSettingsPage())));
    await tester.pumpAndSettle();
    final action = find.text('Sign back in for uploads');
    expect(action, findsOneWidget);
    expect(find.textContaining('Update MeshMapper'), findsOneWidget);
    expect(find.text('Request personal uploads'), findsNothing);
    expect(find.text('Try again'), findsNothing);
    await tester.ensureVisible(action);
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(starts.length, 1);
    await tester.tap(find.text('Continue in browser'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => pumpEventQueue());
    await tester.pumpAndSettle();
    expect(starts.last['purpose'], 'portal_reauth');
    expect(starts.last['approval_id'], approval);
    await tester.runAsync(() async {
      await callback();
      final fresh = await require();
      expect(fresh.generation, 3);
      expect(fresh.credentials.approvalId, approval);
    });
    await tester.pumpAndSettle();
    expect(find.text('Sign back in for uploads'), findsNothing);
    expect(api.sessionId, isNull);
  });

  for (final block in [
    AuthStatus.updateRequired,
    AuthStatus.buildBlocked,
    AuthStatus.proofInvalid
  ]) {
    test(
        'personal restoration keeps ${block.reason} until successful same-account proof',
        () async {
      final original = await restorePersonalWithHold(block,
          relogin: block != AuthStatus.buildBlocked);
      await restart();
      await expectLater(
          coordinator.beginConsent(AuthPurpose.portalReplace,
              confirmedReplacement: true),
          failed);
      await expectLater(coordinator.beginConsent(AuthPurpose.rotate), failed);
      expect(coordinator.canConsent, false);
      await coordinator.beginConsent(AuthPurpose.portalReauth);
      respond = (_) => denial(block);
      await callback();
      expect(coordinator.status, block);
      expect(coordinator.canConsent, false);
      await expectLater(require(), failed);
      await signIn(2);
      await expectLater(
          coordinator.beginConsent(AuthPurpose.portalReauth), failed);
      await signIn(1);
      await restart();
      respond = null;
      await coordinator.beginConsent(AuthPurpose.portalReauth);
      await callback();
      final fresh = await require();
      expect(fresh.generation, 3);
      expect(fresh.keyAlias, original.keyAlias);
      expect(fresh.credentials.approvalId, approval);
    });
  }

  Future<Grant> refusedUpgrade(AuthPlatform target, AuthStatus refusal) async {
    personalBuild = true;
    platform = target;
    await restart();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    await callback();
    final original = await require();
    respond = (_) => denial(refusal);
    await expectLater(coordinator.verifyAgain(rotate: true), failed);
    expect(exchanges.last['purpose'], 'rotate');
    expect(exchanges.last['provider'],
        target == AuthPlatform.ios ? 'app_attest' : 'android_key_attestation');
    expect(coordinator.usable(original), false);
    expect(coordinator.status, refusal);
    // The v1 checkpoint used the same marker for every upgrade refusal.
    expect(store.state!.journal['retryUpgrade'], 1);
    expect(store.state!.journal['hold'], refusal.name);
    expect(coordinator.needsRecovery, false);
    expect(store.state!.proposedRequestKeyAlias, isNull);
    expect(store.state!.appleKeyId, isNull);
    return original;
  }

  Future<void> expectNoUpgradeBypass() async {
    expect(coordinator.canConsent, false);
    await expectLater(require(), failed);
    await expectLater(
        coordinator.beginConsent(AuthPurpose.portalConsent), failed);
    await expectLater(
        coordinator.beginConsent(AuthPurpose.portalReplace,
            confirmedReplacement: true),
        failed);
    await expectLater(coordinator.beginConsent(AuthPurpose.rotate), failed);
    await expectLater(coordinator.startFreshInstallation(), failed);
  }

  for (final target in [AuthPlatform.ios, AuthPlatform.android]) {
    for (final refusal in [
      AuthStatus.signInRequired,
      AuthStatus.installRevoked,
      AuthStatus.accountSuspended,
    ]) {
      test(
          'optional upgrade on ${target.name} requires same-owner proof after ${refusal.reason}',
          () async {
        final original = await refusedUpgrade(target, refusal);
        await restart();
        expect(coordinator.status, refusal);
        await expectNoUpgradeBypass();
        await expectLater(coordinator.verifyAgain(), failed);
        await expectLater(coordinator.verifyAgain(rotate: true), failed);
        expect(exchanges.length, 2);
        expect(starts.length, 1);
        expect(coordinator.requiresReauthentication, true);
        await coordinator.beginConsent(AuthPurpose.portalReauth);
        expect(starts.last['purpose'], 'portal_reauth');
        expect(starts.last['approval_id'], approval);
        expect(starts.last['install_id_or_empty'], original.installId);
        expect(starts.last['thumbprint'], starts.first['thumbprint']);
        await expectLater(require(), failed);
        await callback();
        expect(exchanges.last['purpose'], 'portal_reauth');
        expect(coordinator.status, refusal);
        expect(store.state!.generation, original.generation);
        await signIn(2);
        await expectLater(
            coordinator.beginConsent(AuthPurpose.portalReauth), failed);
        await expectNoUpgradeBypass();
        expect(starts.length, 2);
        await signIn(1);
        await restart();
        await expectLater(require(), failed);
        expect(store.state!.approvalId, approval);
        expect(store.state!.requestKeyAlias, original.keyAlias);
        if (refusal == AuthStatus.installRevoked) generation += 2;
        respond = null;
        await coordinator.beginConsent(AuthPurpose.portalReauth);
        await callback();
        final fresh = await require();
        expect(exchanges.last['operation']['approval_id'], approval);
        expect(exchanges.last['jwk'], exchanges.first['jwk']);
        expect(fresh.keyAlias, original.keyAlias);
        expect(fresh.installId, original.installId);
        expect(fresh.credentials.approvalId, approval);
        expect(fresh.generation, generation);
        expect(coordinator.status, isNull);
        expect(exchanges.map((e) => e['purpose']),
            ['portal_consent', 'rotate', 'portal_reauth', 'portal_reauth']);
      });
    }

    for (final refusal in [
      AuthStatus.proofInvalid,
      AuthStatus.buildBlocked,
      AuthStatus.updateRequired,
    ]) {
      test(
          'invalid platform upgrade on ${target.name} cannot switch to browser after ${refusal.reason} and portal logout',
          () async {
        await refusedUpgrade(target, refusal);
        await signIn(1);
        await restart();
        expect(coordinator.requiresReauthentication, false);
        await expectNoUpgradeBypass();
        await expectLater(
            coordinator.beginConsent(AuthPurpose.portalReauth), failed);
        expect(starts.length, 1);
        expect(exchanges.length, 2);
        respond = null;
        final fresh = await coordinator.verifyAgain();
        expect(
            fresh.provider,
            target == AuthPlatform.ios
                ? AuthProvider.apple
                : AuthProvider.android);
        expect(exchanges.last['purpose'], 'rotate');
      });
    }
  }

  test('invalid platform upgrade cannot be reclassified by a later status',
      () async {
    await refusedUpgrade(AuthPlatform.ios, AuthStatus.proofInvalid);
    await coordinator.handleStatus(AuthStatus.signInRequired);
    await restart();
    expect(coordinator.status, AuthStatus.proofInvalid);
    await expectNoUpgradeBypass();
    await expectLater(
        coordinator.beginConsent(AuthPurpose.portalReauth), failed);
    expect(starts.length, 1);
  });

  for (final owner in [true, false]) {
    testWidgets('optional upgrade stored sign-in refusal, same owner=$owner',
        (tester) async {
      final app = (await tester.runAsync(() async {
        await refusedUpgrade(AuthPlatform.ios, AuthStatus.signInRequired);
        await signIn(owner ? 1 : 2);
        await restart();
        return provider((_, __, ___, ____) async => fail('no drive'));
      }))!;
      await tester.pumpWidget(ChangeNotifierProvider.value(
          value: app, child: const MaterialApp(home: AccountSettingsPage())));
      await tester.pumpAndSettle();
      final action = find.text('Sign back in for uploads');
      expect(find.textContaining('Change upload account'), findsNothing);
      if (!owner) {
        expect(action, findsNothing);
        return;
      }
      expect(action, findsOneWidget);
      expect(find.text('Request personal uploads'), findsNothing);
      expect(find.text('Try again'), findsNothing);
      await tester.ensureVisible(action);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(starts.length, 1);
      await tester.tap(find.text('Continue in browser'));
      await tester.pumpAndSettle();
      await tester.runAsync(() => pumpEventQueue());
      await tester.pumpAndSettle();
      expect(starts.last['purpose'], 'portal_reauth');
      expect(starts.last['approval_id'], approval);
      await tester.runAsync(() async {
        respond = null;
        await callback();
        expect((await require()).credentials.approvalId, approval);
      });
      await tester.pumpAndSettle();
      expect(action, findsNothing);
      expect(api.sessionId, isNull);
    });
  }

  test(
      'restoration cannot discard an uncertain replacement or transfer ownership',
      () async {
    await personal();
    final previous = approval;
    await signIn(2);
    approval = b(16);
    await coordinator.beginConsent(AuthPurpose.portalReplace,
        confirmedReplacement: true);
    respond = (_) => throw TimeoutException('lost switch');
    await callback();
    generation += 2;
    time += 130;
    await restart();
    respond = null;
    await expectLater(coordinator.verifyAgain(), failed);
    expect(coordinator.needsRecovery, true);
    expect(store.state!.approvalId, previous);
    expect(coordinator.canConsent, false);
    expect(exchanges.last['purpose'], 'portal_replace');
  });

  testWidgets(
      'unknown original owner permits confirmed replacement with the current account',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await signIn(1, profile: false);
      await personal();
      await signIn(2);
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: app, child: const MaterialApp(home: AccountSettingsPage())));
    await tester.pumpAndSettle();
    final change = find.text('Change upload account to @second');
    expect(change, findsOneWidget);
    expect(find.text('Sign back in for uploads'), findsOneWidget);
    await tester.ensureVisible(change);
    await tester.tap(change);
    await tester.pumpAndSettle();
    expect(find.text('Replace and continue'), findsOneWidget);
    expect(starts.length, 1);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      approval = b(28);
      await coordinator.beginConsent(AuthPurpose.portalReplace,
          confirmedReplacement: true);
      await callback();
      expect((await require()).credentials.approvalId, approval);
      expect(coordinator.accountName, 'second');
    });
  });

  testWidgets('stale cached owner cannot hide the authenticated owner return',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await signIn(1, profile: false);
      portal.hydrateAccount(const PortalAccount(
          id: 2, username: 'second', displayName: 'Unrelated cache'));
      await personal();
      await signIn(1);
      await restart();
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: app, child: const MaterialApp(home: AccountSettingsPage())));
    await tester.pumpAndSettle();
    expect(find.text('Sign back in for uploads'), findsOneWidget);
    expect(find.text('Personal uploads with @second'), findsNothing);
    await tester.runAsync(() async {
      await coordinator.beginConsent(AuthPurpose.portalReauth);
      await callback();
      expect((await require()).credentials.approvalId, approval);
      expect(coordinator.accountName, 'first');
    });
  });

  testWidgets(
      'missing current profile with a stale name offers both explicit browser paths',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await personal();
      await signIn(2, profile: false);
      portal.hydrateAccount(
          const PortalAccount(id: 1, username: 'first', displayName: 'Stale'));
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: app, child: const MaterialApp(home: AccountSettingsPage())));
    await tester.pumpAndSettle();
    expect(find.text('Sign back in for uploads'), findsOneWidget);
    final change = find.text('Change upload account');
    expect(change, findsOneWidget);
    await tester.ensureVisible(change);
    await tester.tap(change);
    await tester.pumpAndSettle();
    expect(find.text('Replace and continue'), findsOneWidget);
    expect(find.textContaining('your signed-in account will replace'),
        findsOneWidget);
    expect(starts.length, 1);
  });

  testWidgets('a suspended owner can explicitly reauthenticate after review',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await personal();
      await coordinator.handleStatus(AuthStatus.accountSuspended);
      return provider((_, __, ___, ____) async => reply({}));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: app, child: const MaterialApp(home: AccountSettingsPage())));
    await tester.pumpAndSettle();
    final button = find.text('Sign back in for uploads');
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.text('Continue in browser'), findsOneWidget);
    expect(starts.length, 1);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(coordinator.status, AuthStatus.accountSuspended);
  });

  testWidgets('account B can replace owner A only after confirmation',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await personal();
      await signIn(2);
      return provider((_, __, ___, ____) async => reply({}));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: app, child: const MaterialApp(home: AccountSettingsPage())));
    await tester.pumpAndSettle();
    expect(find.text('Sign back in for uploads'), findsNothing);
    final change = find.text('Change upload account to @second');
    expect(change, findsOneWidget);
    await tester.ensureVisible(change);
    await tester.tap(change);
    await tester.pumpAndSettle();
    expect(starts.length, 1);
    expect(find.text('Replace and continue'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(starts.length, 1);
    expect(coordinator.accountName, 'first');
  });
}

class _SyntheticProvider extends AppStateProvider {
  _SyntheticProvider(
      {required super.bluetooth,
      required super.connection,
      required super.sessions,
      required super.auth,
      required super.api,
      required super.position,
      required super.connected,
      required super.timeout,
      required super.recording})
      : super.forAuthorizationTests();

  @override
  String get zoneCode => 'TEST';
  @override
  Future<void> checkZoneStatus() async {}
}

class _SyntheticApi extends ApiService {
  @override
  Future<Map<String, dynamic>?> checkZoneStatus(
          {required double lat,
          required double lon,
          required double accuracyMeters,
          required String appVersion,
          String? radioFreq}) async =>
      {'success': true, 'in_zone': true};

  _SyntheticApi(MappingAuthorization auth)
      : super(
            installation: auth,
            client: MockClient(
                (_) async => throw StateError('unexpected transport')));
  int disabled = 0;
  @override
  void disableHeartbeat() {
    disabled++;
    super.disableHeartbeat();
  }
}

class _Radio extends Fake implements BluetoothService {
  @override
  DiscoveredDevice? get connectedDevice =>
      const DiscoveredDevice(id: 'fixture', name: 'Fixture');
}

class _Connection extends Fake implements MeshCoreConnection {
  @override
  String get devicePublicKey => 'ab' * 32;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
