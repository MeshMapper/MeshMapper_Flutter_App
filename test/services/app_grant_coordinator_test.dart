import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/debug/store_capture.dart';
import 'package:mesh_mapper/models/api_queue_item.dart';
import 'package:mesh_mapper/models/noise_floor_session.dart' show NoiseFloorSession;
import 'package:mesh_mapper/models/connection_state.dart' show ConnectionStep;
import 'package:mesh_mapper/models/repeater.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/account_settings_page.dart';
import 'package:mesh_mapper/screens/settings/installation_status_page.dart';
import 'package:mesh_mapper/screens/settings_screen.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/app_auth/auth_store.dart';
import 'package:mesh_mapper/services/app_auth/drive_deadline.dart';
import 'package:mesh_mapper/services/app_auth/enrollment_client.dart';
import 'package:mesh_mapper/services/app_auth/grant_coordinator.dart';
import 'package:mesh_mapper/services/app_auth/live_queue_transfers.dart';
import 'package:mesh_mapper/services/app_auth/mapping_authorization.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/app_auth/native_keys.dart';
import 'package:mesh_mapper/services/app_auth/signed_transport.dart';
import 'package:mesh_mapper/services/repeater_admin/repeater_admin_api.dart';
import 'package:mesh_mapper/services/app_auth/tag_reservations.dart';
import 'package:mesh_mapper/services/border_loader.dart';
import 'package:mesh_mapper/services/debug_file_logger.dart';
import 'package:mesh_mapper/services/debug_submit_service.dart';
import 'package:mesh_mapper/services/bluetooth/bluetooth_service.dart';
import 'package:mesh_mapper/services/external_commands/external_command_models.dart';
import 'package:mesh_mapper/services/fix_altitude.dart';
import 'package:mesh_mapper/services/meshcore/connection.dart';
import 'package:mesh_mapper/services/meshcore/packet_metadata.dart';
import 'package:mesh_mapper/services/meshcore/packet_validator.dart';
import 'package:mesh_mapper/services/meshcore/rx_logger.dart';
import 'package:mesh_mapper/widgets/ping_controls.dart';
import 'package:mesh_mapper/widgets/verification_dialog.dart';

// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:mesh_mapper/services/offline_session_service.dart';
import 'package:mesh_mapper/services/portal_account_service.dart';
import 'package:mesh_mapper/services/profile_visibility.dart';
import 'package:mesh_mapper/services/portal_token_store.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/pkce.dart';
import 'package:mesh_mapper/utils/store_links.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'drive_fixtures.dart';
import 'server_revision_fixture.dart';
import 'recording_disk.dart';
import 'package:mesh_mapper/services/app_auth/recording_manifest.dart';
import 'app_transmit_deadline_test.dart' show parkedPing;

String b(int seed, [int count = 16]) => authBase64Url(List.filled(count, seed));
http.Response reply(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status);
http.Response denial(AuthStatus status) =>
    reply({'reason': status.reason, 'success': false}, status.httpStatus!);

class _DriveDisk extends InMemorySharedPreferencesStore {
  _DriveDisk() : super.empty();
  bool refuse = false;
  @override
  Future<bool> setValue(String type, String key, Object value) async =>
      refuse ? false : await super.setValue(type, key, value);
}

class _AcceptPacket extends PacketValidator {
  _AcceptPacket() : super(allowedChannels: const {});
  @override
  Future<ValidationResult> validate(PacketMetadata metadata,
          {bool skipRssiCheck = false}) async =>
      ValidationResult.success();
}

PacketMetadata syntheticPacket() => PacketMetadata.fromRawPacket(
    raw: Uint8List.fromList(
        [0x1D, 0x42, 0x74, 0x63, 0x85, 0x0C, ...List.filled(28, 1)]),
    snr: 8,
    rssi: -80);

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
  late String installId;
  late String build;
  late bool personalBuild;
  AuthPlatform platform = AuthPlatform.android;
  FutureOr<http.Response> Function(Map<String, dynamic>)? respond;
  late String approval;
  http.Response? challengeReply;
  http.Response? consentReply;
  bool rejectUploadCode = false;
  bool appleOffline = false;
  bool interruptFinal = false;
  // What the platform peer answers when asked for attestation: a refusal
  // code, no peer at all, or a certificate chain of this length.
  String? attestRefusal;
  Object? attestDetails;
  String? distribution;
  final reported = <String?>[];
  final fallbackReports = <String?>[];
  bool attestPeer = true;
  int attestChain = 4;
  int? profileId;

  Future<http.Response> serve(http.Request request) async {
    expect(request.followRedirects, isFalse);
    if (request.url.path == '/portal_app_api.php') {
      expect(request.url.host, ServerConfig.portalHost);
      if (request.url.query == 'action=me') {
        expect(request.headers['authorization'], 'Bearer ${tokens.token}');
        final id = profileId;
        if (id == -1) {
          return reply({'ok': false, 'error': 'token_invalid'}, 401);
        }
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
      if (request.url.query == 'action=token') {
        if (request.bodyFields.containsKey('upload_state')) {
          final fields = request.bodyFields;
          final digest = authDigest(ascii.encode(
              'mm-upload-v1.${fields["upload_state"]}.${fields["upload_challenge"]}.${fields["upload_thumbprint"]}'));
          expect(browser.last.queryParameters['upload_binding'], digest);
          expect(browser.last.toString(),
              isNot(contains(fields['upload_thumbprint']!)));
          expect(fields['upload_challenge'],
              isNot(browser.last.queryParameters['code_challenge']));
          expect(request.headers.containsKey('authorization'), isFalse);
          if (rejectUploadCode) return reply({'error': 'code_invalid'}, 400);
          return reply({
            'ok': true,
            'token': b(23, 32),
            'user': {'id': 1, 'username': 'first', 'display_name': 'Driver'},
            'upload': {
              'consent_id': b(5),
              'proposed_request_id': approval,
              'consent_code': b(14, 32),
            }
          });
        }
        throw http.ClientException('connection interrupted');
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
    final source = request.headers['X-MM-IOS-Distribution'];
    final fallback = request.headers['X-MM-Portal-Fallback'];
    final explains = request.url.path == '/app-auth/enroll' &&
        input['provider'] == 'android_key_attestation' &&
        ['enroll', 'rotate'].contains(input['purpose']);
    expect(request.headers['X-MM-Explain-Verification'], explains ? '1' : null);
    if (input['purpose'] == 'portal_consent' &&
        request.url.path == '/app-auth/enroll') {
      fallbackReports.add(fallback);
    } else {
      expect(fallback, isNull);
    }
    if (input['provider'] != 'app_attest' ||
        request.url.path == '/app-auth/challenge') {
      expect(source, isNull);
    } else {
      reported.add(source);
    }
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
      'install_id': installId,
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

  late Directory recordingsDir;
  late RecordingDisk recordingDisk;
  OfflineSessionService mobile() {
    recordingDisk = RecordingDisk(recordingsDir);
    return OfflineSessionService.mobile(() => coordinator,
        journal: recordingDisk);
  }

  // All account widgets in this fixture use the Development server.
  const devAccountSignIn = 'Sign in or create a Development account';
  const devUploadSignIn = 'Sign in with MeshMapper Development';
  const devUploadReauth = 'Sign back in with MeshMapper Development';

  setUp(() async {
    recordingsDir = Directory.systemTemp.createTempSync('signed-recordings-');
    Hive.init(recordingsDir.path);
    ServerConfig.useDev();
    records.clear();
    keys.clear();
    methods.clear();
    challengeReply = null;
    consentReply = null;
    rejectUploadCode = false;
    appleOffline = false;
    interruptFinal = false;
    attestRefusal = null;
    attestDetails = null;
    distribution = null;
    reported.clear();
    fallbackReports.clear();
    attestPeer = true;
    attestChain = 4;
    exchanges.clear();
    starts.clear();
    browser.clear();
    respond = null;
    generation = 1;
    installId = b(7);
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
      if (call.method == 'appleDistribution') {
        if (distribution == 'error') throw PlatformException(code: 'offline');
        if (distribution == 'slow') return Completer<String>().future;
        return distribution;
      }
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
        case 'createRecordingKey':
          keys.putIfAbsent(alias, () => FixtureSigner.jwk);
          return {'alias': alias, 'jwk': keys[alias]};
        case 'createRequestKey':
          if (args['challenge'] != null) {
            if (!attestPeer) throw MissingPluginException();
            if (attestRefusal case final code?) {
              throw PlatformException(code: code, details: attestDetails);
            }
          }
          keys.putIfAbsent(
              alias,
              () => contexts[keys.isEmpty ? 'android' : 'rotation']['jwk']
                  as Map);
          return {
            'alias': alias,
            'jwk': keys[alias],
            if (args['challenge'] != null)
              'certificate_chain':
                  List.generate(attestChain, (i) => Uint8List.fromList([i]))
          };
        case 'readRequestKey':
          if (!keys.containsKey(alias)) {
            throw PlatformException(code: 'missing');
          }
          return {'alias': alias, 'jwk': keys[alias]};
        case 'sign':
          if (interruptFinal && args['purpose'] == 'recording_final') {
            throw PlatformException(code: 'locked');
          }
          if (args['purpose'] == 'first_binding') {
            final saved = store.state!.pendingOperation!;
            expect(saved.purpose, AuthPurpose.firstBinding);
            final fields = authJsonObject(utf8.decode(args['bytes']));
            expect(fields['requested_scope'], 'mapping');
            expect(fields['operation_hash'], authDigest(saved.bytes));
            expect(fields['generation'], store.state!.generation);
            if (!keys.containsKey(alias)) {
              throw PlatformException(code: 'denied');
            }
          }
          expect(keys.containsKey(alias), true);
          if (NativeKeyAlias.parse(alias).kind == NativeKeyKind.recording) {
            return FixtureSigner.sign(args['bytes']);
          }
          if (args['purpose'] == 'request_proof') {
            return FixtureSigner.vector(
                jsonEncode(keys[alias]) ==
                        jsonEncode(contexts['android']['jwk'])
                    ? 'android'
                    : 'rotation',
                args['bytes']);
          }
          return Uint8List(64);
        case 'createAppleKey':
          if (!attestPeer) throw MissingPluginException();
          if (attestRefusal case final code?) {
            throw PlatformException(code: code);
          }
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
    await Hive.close();
    recordingsDir.deleteSync(recursive: true);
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
  test('iOS reports the distributor only on App Attest exchanges', () async {
    platform = AuthPlatform.ios;
    await restart();
    for (final value in [
      'testflight',
      'app_store',
      'bad',
      'error',
      'slow',
      null
    ]) {
      distribution = value;
      await require();
      time += 3600;
    }
    expect(reported, ['testflight', 'app_store', null, null, null, null]);
    expect(exchanges.first['purpose'], 'enroll');
    expect(exchanges.last['purpose'], 'renew');
  });

  group('verification logging', () {
    setUp(DebugFileLogger.beginCapture);
    tearDown(DebugFileLogger.discardCapture);

    String trace() => DebugFileLogger.pendingLogsForTest
        .where((line) => line.contains('[AUTH]'))
        .join('\n');

    test('distinguishes a saved block from a manual App Attest retry',
        () async {
      platform = AuthPlatform.ios;
      await restart();
      final grant = await require();
      await coordinator.handleStatus(AuthStatus.installRevoked,
          forGrant: grant);
      generation += 2;
      distribution = 'testflight';
      final result = await coordinator.authorizeStart(
          current: () => true,
          prompt: (failure) async {
            expect(failure.status, AuthStatus.installRevoked);
            return StartChoice.retry;
          });
      expect(result, StartChoice.online);
      final log = trace();
      expect(
          log,
          stringContainsInOrder([
            'local hold=installRevoked',
            'choice=retry',
            'app_attest renew',
            'dev challenge HTTP 200',
            'dev grant HTTP 200',
            'access granted',
          ]));
      for (final secret in [
        grant.accessToken,
        grant.installId,
        grant.keyAlias,
        b(8, 32),
        b(9),
        b(2, 32),
        'testflight',
        'signature',
        'assertion'
      ]) {
        expect(log, isNot(contains(secret)));
      }
    });

    test('separates an invalid reply from a transport failure', () async {
      challengeReply = http.Response('private-body', 200);
      await expectLater(require(), failed);
      expect(trace(),
          stringContainsInOrder(['challenge HTTP 200', 'invalid response']));
      expect(trace(), isNot(contains('private-body')));
    });

    test('shows an HTTP denial without response data', () async {
      respond = (_) => denial(AuthStatus.installRevoked);
      await expectLater(require(), failed);
      expect(trace(),
          stringContainsInOrder(['dev enroll HTTP 403', 'installRevoked']));
      expect(trace(), isNot(contains('"reason"')));
    });

    for (final error in [
      TimeoutException('private-value'),
      http.ClientException('private-value'),
    ]) {
      test('classifies ${error.runtimeType} without the exception text',
          () async {
        respond = (_) => throw error;
        await expectLater(require(), failed);
        expect(
            trace(),
            contains(error is TimeoutException
                ? 'dev enroll timeout'
                : 'dev enroll transport failure'));
        expect(trace(), isNot(contains('private-value')));
        expect(trace(), isNot(contains('enroll HTTP')));
      });
    }

    test('records server backoff and locally suppressed attempts', () async {
      challengeReply = http.Response('', 503, headers: {'retry-after': '45'});
      await expectLater(require(), failed);
      await expectLater(require(), failed);
      expect(
          trace(),
          stringContainsInOrder(
              ['challenge HTTP 503', 'retry after 45s', 'local backoff']));
    });

    test('Android key diagnostics exclude native messages and unknown data',
        () async {
      attestRefusal = 'unavailable';
      attestDetails = {'keystore': 16, 'retry': 2, 'message': 'private-value'};
      await expectLater(require(), failed);
      expect(trace(), contains('createRequestKey keystore=16 retry=2'));
      attestDetails = {'keystore': 'private-value', 'retry': 'private-value'};
      await expectLater(require(), failed);
      expect(trace(), isNot(contains('private-value')));
      expect(coordinator.canConsent, isFalse);
      expect(exchanges, isEmpty);
    });

    test('preserves the native failure category without key details', () async {
      attestRefusal = 'locked';
      await expectLater(require(), failed);
      expect(trace(), contains('native key failure=locked'));
      expect(trace(), isNot(contains('enroll HTTP')));
    });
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
    final ref = authDigest(
        utf8.encode('portal-fallback:${exchanges.first['challenge_id']}'));
    expect(fallbackReports, ['check.$ref']);
    expect(exchanges.last['consent_code'], b(14, 32));
    expect(PkcePair.challengeFor(exchanges.last['code_verifier']),
        start['code_challenge']);
    expect(store.state!.approvalId, approval);
    expect(records.values.single, isNot(contains(b(14, 32))));
    expect(records.values.single, isNot(contains(tokens.token)));
  });
  for (final target in [AuthPlatform.ios, AuthPlatform.android]) {
    test(
        'a device that cannot attest is offered account approval (${target.name})',
        () async {
      platform = target;
      await restart();
      attestRefusal = 'unsupported';
      await expectLater(
          require(),
          throwsA(isA<GrantFailure>().having(
              (f) => f.status, 'status', AuthStatus.deviceUnsupported)));
      // Nothing was sent and the enrollment is gone, not parked for a retry.
      expect(exchanges, isEmpty);
      expect(store.state!.pendingOperation, isNull);
      expect(store.state!.installId, isNull);
      expect(coordinator.needsRecovery, false);
      expect(coordinator.status, AuthStatus.deviceUnsupported);
      expect(coordinator.canConsent, true);
      // The outcome is kept: no attestation is tried again unasked.
      final asked = methods.length;
      await expectLater(require(), failed);
      expect(methods.length, asked);
      await restart();
      expect(coordinator.status, AuthStatus.deviceUnsupported);
      expect(coordinator.canConsent, true);
      await expectLater(require(), failed);
      expect(methods.length, asked);
      // The driver asks, the server decides: a plain key and a browser
      // approval for this installation, with no attestation involved.
      await coordinator.beginConsent(AuthPurpose.portalConsent);
      await callback();
      final grant = await require();
      expect(grant.provider, AuthProvider.portal);
      expect(grant.credentials.approvalId, approval);
      expect(exchanges.map((x) => x['purpose']), ['portal_consent']);
      expect(exchanges.single.containsKey('evidence'), false);
      expect(fallbackReports, ['device_unsupported']);
      expect(coordinator.status, isNull);
    });
    test(
        'an explicit retry after "cannot attest" verifies again the usual way (${target.name})',
        () async {
      platform = target;
      await restart();
      attestRefusal = 'unsupported';
      await expectLater(require(), failed);
      await expectLater(coordinator.verifyAgain(), failed);
      expect(coordinator.status, AuthStatus.deviceUnsupported);
      expect(coordinator.canConsent, true);
      expect(exchanges, isEmpty);
      attestRefusal = null;
      final grant = await coordinator.verifyAgain();
      expect(
          grant.provider,
          target == AuthPlatform.ios
              ? AuthProvider.apple
              : AuthProvider.android);
      expect(exchanges.map((x) => x['purpose']), ['enroll']);
      expect(coordinator.status, isNull);
      expect(coordinator.canConsent, false);
    });
    for (final cause in [
      'denied',
      'locked',
      'unavailable',
      'missing',
      'anything else',
      'no peer',
      if (target == AuthPlatform.android) ...['short chain', 'long chain'],
    ]) {
      test(
          'a native error ($cause) at enrollment never opens account approval (${target.name})',
          () async {
        platform = target;
        await restart();
        switch (cause) {
          case 'no peer':
            attestPeer = false;
          case 'short chain':
            attestChain = 3;
          case 'long chain':
            attestChain = 6;
          default:
            attestRefusal = cause;
        }
        for (var attempt = 0; attempt < 2; attempt++) {
          await expectLater(
              attempt == 0 ? require() : coordinator.verifyAgain(),
              throwsA(isA<GrantFailure>().having((f) => f.status, 'status',
                  AuthStatus.verificationUnavailable)));
          expect(exchanges, isEmpty);
          expect(coordinator.status, AuthStatus.verificationUnavailable);
          expect(coordinator.canConsent, false);
          expect(store.state!.journal.containsKey('hold'), false);
          await restart();
          expect(coordinator.canConsent, false);
          expect(coordinator.status, isNull);
        }
        await expectLater(
            coordinator.beginConsent(AuthPurpose.portalConsent), failed);
        expect(starts, isEmpty);
      });
    }
  }
  for (final manual in [false, true]) {
    test(
        'a failed attempt and then "cannot attest" still reach account approval '
        '(${manual ? 'Try again' : 'next request'})', () async {
      // An older Android calls the first software key only a failed attempt
      // and names "cannot attest" when a later key says the same.
      attestRefusal = 'unavailable';
      await expectLater(
          require(),
          throwsA(isA<GrantFailure>().having(
              (f) => f.status, 'status', AuthStatus.verificationUnavailable)));
      expect(coordinator.canConsent, false);
      expect(store.state!.pendingOperation, isNotNull);
      final alias = store.state!.requestKeyAlias;
      attestRefusal = 'unsupported';
      await expectLater(
          manual ? coordinator.verifyAgain() : require(),
          throwsA(isA<GrantFailure>().having(
              (f) => f.status, 'status', AuthStatus.deviceUnsupported)));
      // The same pending enrollment asked for its key again. Nothing was sent.
      expect(methods.where((name) => name == 'createRequestKey').length, 2);
      expect(store.state!.requestKeyAlias, alias);
      expect(exchanges, isEmpty);
      expect(store.state!.pendingOperation, isNull);
      expect(coordinator.status, AuthStatus.deviceUnsupported);
      expect(coordinator.canConsent, true);
    });
  }
  test('"cannot attest" on an enrolled installation is only a failed attempt',
      () async {
    final grant = await require();
    attestRefusal = 'unsupported';
    build = 'two';
    await restart();
    await expectLater(
        require(),
        throwsA(isA<GrantFailure>().having(
            (f) => f.status, 'status', AuthStatus.verificationUnavailable)));
    expect(exchanges.map((x) => x['purpose']), ['enroll']);
    expect(coordinator.canConsent, false);
    expect(store.state!.installId, grant.installId);
    expect(store.state!.provider, AuthProvider.android);
    expect(store.state!.journal.containsKey('hold'), false);
    attestRefusal = null;
    expect((await require()).generation, 2);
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
    invalidateServerRevision();
    ServerConfig.useDev();
    expect(coordinator.current, isFalse);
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
  test(
      'stationary denial arriving after a newer heartbeat terminates this session',
      () async {
    final denied = Completer<http.Response>();
    final started = Completer<void>();
    final api = _MappingApi(
        installation: MappingAuthorization(() => coordinator,
            send: (_, route, body, op) async {
          if (body['action'] == 'batch') {
            started.complete();
            return denied.future;
          }
          final now = time + (route == 'auth' ? 0 : 10);
          return http.Response(
              jsonEncode({
                'success': true,
                'grp_data_app_id': 0x01D0,
                'tx_allowed': true,
                'expires_at': now + 300,
                if (route == 'auth') ...{
                  'session_id': 'ZZZ-20261217-0003',
                  'rx_allowed': true,
                  'zone': {'code': 'ZZZ'},
                  ...block(1)
                }
              }),
              200,
              headers: {
                'date': HttpDate.format(DateTime.fromMillisecondsSinceEpoch(
                    now * 1000,
                    isUtc: true))
              });
        }),
        reservations:
            TagReservations(load: (_) async => null, save: (_, __) async {}),
        elapsed: () => 100);
    addTearDown(api.dispose);
    String? reason;
    api.onSessionError = (r, m, {subReason}) async {
      reason = subReason;
    };
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    final permit = api.permit('aa' * 32);
    final late = api.uploadBatch([
      {'type': 'RX'}
    ]);
    await started.future;
    await api.sendHeartbeat(lat: 0, lon: 0);
    denied.complete(reply({
      'success': false,
      'reason': 'session_revoked',
      'sub_reason': 'stationary'
    }, 401));
    await late;
    expect(permit.allowed(), false);
    expect(reason, 'stationary');
    expect(api.hasSession, false);
  });
  Future<(ApiService, ApiQueueService)> queueFixture(
      {int rejected = 0,
      bool releaseLost = false,
      OfflineSessionService? saved,
      void Function(Map, String)? observe,
      Future<void> Function(ApiQueueService)? early,
      Future<http.Response> Function()? batch,
      Future<http.Response> Function(Map<String, dynamic>, String)? wardrive,
      String Function(int admission)? session,
      void Function(Map<String, dynamic>)? onAuth,
      Duration Function()? uptime}) async {
    final dir = await Directory.systemTemp.createTemp('signed-queue-');
    Hive.init(dir.path);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    var connects = 0;
    var admissions = 0;
    final gateway = MappingAuthorization(() => coordinator, uptime: uptime,
        send: (_, leg, body, op) async {
      if (leg == 'wardrive') observe?.call(body, op);
      if (leg == 'wardrive' && wardrive != null) return wardrive(body, op);
      if (leg == 'wardrive' && batch != null) return batch();
      if (body['reason'] == 'disconnect' && releaseLost) {
        throw TimeoutException('lost release');
      }
      if (leg == 'auth') connects++;
      if (leg == 'auth') onAuth?.call(body);
      if (leg == 'auth' && body['reason'] != 'disconnect') admissions++;
      final now = time + connects;
      return http.Response(
          jsonEncode({
            'success': true,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': true,
            'expires_at': now + 300,
            'rejected': rejected,
            if (rejected > 0) 'rejected_reason': 'wire_tag_mismatch',
            if (leg == 'auth') ...{
              'session_id': session?.call(admissions) ?? 'ZZZ-20261217-0005',
              'zone': {'code': 'ZZZ'},
              'rx_allowed': true,
              if (connects == 1)
                ...block(1)
              else ...{'resume_counter': 0, 'issued_through': 64},
            }
          }),
          200,
          headers: {
            'date': HttpDate.format(
                DateTime.fromMillisecondsSinceEpoch(now * 1000, isUtc: true))
          });
    });
    final api = _MappingApi(installation: gateway, elapsed: () => 10);
    final queue = ApiQueueService(apiService: api);
    queue.recordings = saved;
    await queue.init();
    addTearDown(() {
      api.dispose();
      queue.dispose();
    });
    await early?.call(queue);
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    return (api, queue);
  }

  Future<void> fixtureRx(ApiQueueService queue, int timestamp) async {
    await queue.enqueueRx(
        latitude: 0,
        longitude: 0,
        heardRepeats: 'FF(5.25)',
        timestamp: timestamp,
        repeaterId: 'FF',
        externalAntenna: false);
    await queue.disconnectSnapshot();
  }

  test('live work leaves through the signed transport with the native key',
      () async {
    final dir = await Directory.systemTemp.createTemp('signed-wire-');
    Hive.init(dir.path);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    final wire = <http.Request>[];
    var dropped = false;
    final signed = SignedTransport(
        installation: InstallationAuthority(() => coordinator),
        now: () => time,
        client: MockClient((request) async {
          wire.add(request);
          final route = request.url.pathSegments.last;
          if (route == 'wardrive' && !dropped) {
            dropped = true;
            throw http.ClientException(
                'Connection closed before full header was received');
          }
          return http.Response(
              jsonEncode({
                'success': true,
                'grp_data_app_id': 0x01D0,
                'tx_allowed': true,
                'expires_at': time + 300,
                'rejected': 0,
                if (route == 'auth') ...{
                  'session_id': 'ZZZ-20261217-0005',
                  'zone': {'code': 'ZZZ'},
                  'rx_allowed': true,
                  ...block(1)
                },
                if (route == 'repeater') 'repeaters': const [],
              }),
              200,
              headers: {
                'date': HttpDate.format(DateTime.fromMillisecondsSinceEpoch(
                    time * 1000,
                    isUtc: true))
              });
        }));
    final gateway = MappingAuthorization(() => coordinator, transport: signed);
    final api = _MappingApi(installation: gateway, elapsed: () => 10);
    final queue = ApiQueueService(apiService: api);
    await queue.init();
    addTearDown(() {
      api.dispose();
      queue.dispose();
    });
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    expect(api.sessionId, 'ZZZ-20261217-0005');
    await fixtureRx(queue, 71);
    await queue.forceUpload();
    expect(queue.queueSize, 0);
    final admin = RepeaterAdminApi(
        client: MockClient((_) async => fail('no keyed request')),
        sessionId: () => api.sessionId,
        appVersion: () => '1.0.0',
        radioConfig: () => null,
        installation: gateway);
    expect((await admin.mine()).ok, true);
    await api.reportUnknownDevice(
        manufacturer: 'Fixture board',
        appVersion: '1.0.0',
        firmwareVersion: 'v1',
        operationId: mappingOperationId());

    final origin = ServerConfig.siteUrl;
    Map<String, Object?> claims(http.Request request) => authJsonObject(utf8
        .decode(authDecodeBase64Url(request.headers['dpop']!.split('.')[1])));
    final grant = await require();
    for (final request in wire) {
      final proof = request.headers['dpop']!.split('.');
      final header = authJsonObject(utf8.decode(authDecodeBase64Url(proof[0])));
      expect(request.url.origin, origin);
      expect(request.followRedirects, false);
      expect(request.headers['authorization'], 'DPoP ${grant.accessToken}');
      expect(header['jwk'], contexts['android']['jwk']);
      expect(
          FixtureSigner.valid(
              header['jwk'] as Map,
              Uint8List.fromList(ascii.encode('${proof[0]}.${proof[1]}')),
              proof[2]),
          true);
      expect(claims(request)['body_hash'], authDigest(request.bodyBytes));
      expect(claims(request)['htu'], '$origin${request.url.path}');
      expect(jsonDecode(request.body) as Map, isNot(contains('key')));
    }
    expect(wire.map((request) => request.url.pathSegments.last),
        ['auth', 'wardrive', 'wardrive', 'repeater', 'devices']);
    // The stale socket replay: the same bytes and operation, a new proof.
    expect(wire[2].bodyBytes, wire[1].bodyBytes);
    expect(claims(wire[2])['op_id'], claims(wire[1])['op_id']);
    expect(claims(wire[2])['op_id'], jsonDecode(wire[1].body)['batch_id']);
    expect(claims(wire[2])['jti'], isNot(claims(wire[1])['jti']));
    expect(wire.map((request) => claims(request)['jti']).toSet().length, 5);
    expect(jsonDecode(wire[3].body)['action'], 'mine');
  });

  test('a refused report, device or repeater action leaves the drive uploading',
      () async {
    final dir = await Directory.systemTemp.createTemp('signed-refusal-');
    Hive.init(dir.path);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    final routes = <String>[];
    http.Response? refusal;
    final signed = SignedTransport(
        installation: InstallationAuthority(() => coordinator),
        now: () => time,
        client: MockClient((request) async {
          final route = request.url.pathSegments.last;
          routes.add(route);
          final refused = refusal;
          if (refused != null && route != 'wardrive' && route != 'auth') {
            return refused;
          }
          return http.Response(
              jsonEncode({
                'success': true,
                'grp_data_app_id': 0x01D0,
                'tx_allowed': true,
                'expires_at': time + 300,
                'rejected': 0,
                if (route == 'auth') ...{
                  'session_id': 'ZZZ-20261217-0005',
                  'zone': {'code': 'ZZZ'},
                  'rx_allowed': true,
                  ...block(1)
                },
              }),
              200,
              headers: {
                'date': HttpDate.format(DateTime.fromMillisecondsSinceEpoch(
                    time * 1000,
                    isUtc: true))
              });
        }));
    final gateway = MappingAuthorization(() => coordinator, transport: signed);
    final api = _MappingApi(installation: gateway, elapsed: () => 10);
    final queue = ApiQueueService(apiService: api);
    await queue.init();
    addTearDown(() {
      api.dispose();
      queue.dispose();
    });
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    final grant = await require();
    final debug = DebugSubmitService(
        retryDelayUnit: const Duration(milliseconds: 1),
        client: MockClient((_) async => fail('no keyed request')),
        transport: signed);
    final admin = RepeaterAdminApi(
        client: MockClient((_) async => fail('no keyed request')),
        sessionId: () => api.sessionId,
        appVersion: () => '1.0.0',
        radioConfig: () => null,
        installation: gateway);
    Future<BugReportResult> report() => debug.submitBugReport(
        title: 'x' * 201,
        body: 'A pasted key ${'ab' * 32}',
        platform: 'app',
        ticketType: 'bug',
        deviceId: 'dev',
        publicKey: 'AB' * 32,
        appVersion: '1.0.0',
        devicePlatform: 'ios');
    Future<void> device() => api.reportUnknownDevice(
        manufacturer: 'Fixture board',
        appVersion: '1.0.0',
        firmwareVersion: 'v1',
        operationId: mappingOperationId());

    // The server refuses content it will not take with its generic reason.
    refusal = http.Response(
        jsonEncode({'success': false, 'reason': 'proof_invalid'}), 403);
    final refused = await report();
    expect(refused.success, false);
    expect(refused.errorMessage, ServerConfig.isAlpha
        ? 'Use Discord for Alpha feedback.'
        : 'The server did not accept this request.');
    expect((await admin.mine()).failure, RepeaterAdminFailureKind.invalid);
    await device();
    // Neither a rate limit nor an outage on these routes pauses mapping.
    refusal = http.Response(
        jsonEncode({'success': false, 'reason': 'rate_limited'}), 429,
        headers: {'retry-after': '600'});
    expect((await report()).success, false);
    expect((await admin.mine()).failure, RepeaterAdminFailureKind.rateLimited);
    await device();
    refusal = http.Response('', 503, headers: {'retry-after': '600'});
    expect((await report()).success, false);
    expect((await admin.mine()).failure, RepeaterAdminFailureKind.network);
    await device();
    expect(routes.where((route) => route != 'auth').toSet(),
        {if (!ServerConfig.isAlpha) 'support-ticket', 'repeater', 'devices'});

    // The same grant is still good and the live queue still uploads.
    expect(coordinator.status, isNull);
    expect(await require(), same(grant));
    await fixtureRx(queue, 73);
    await queue.forceUpload();
    expect(queue.queueSize, 0);
    expect(routes.last, 'wardrive');
    await restart();
    expect(await require(), isNotNull);
  });

  test('repeater actions are signed per permission and keep typed refusals',
      () async {
    final seen = <(Map, List<AuthScope>)>[];
    http.Response? next;
    final gateway = MappingAuthorization(() => coordinator,
        send: (grant, leg, body, op) async {
      if (leg == 'auth') {
        return reply({
          'success': true,
          'grp_data_app_id': 0x01D0,
          'tx_allowed': true,
          'rx_allowed': true,
          'expires_at': time + 300,
          'session_id': 'ZZZ-20261217-0005',
          'zone': {'code': 'ZZZ'},
          ...block(1)
        });
      }
      expect(leg, 'repeater');
      seen.add((body, grant.scopes));
      return next ?? reply({'success': true, 'repeaters': const []});
    });
    final api = _MappingApi(installation: gateway, elapsed: () => 10);
    addTearDown(api.dispose);
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    final admin = RepeaterAdminApi(
        client: MockClient((_) async => fail('no keyed request')),
        sessionId: () => api.sessionId,
        appVersion: () => '1.0.0',
        radioConfig: () => null,
        installation: gateway);
    expect((await admin.mine()).ok, true);
    expect((await admin.unclaim('ab' * 32)).ok, true);
    expect(seen.map((entry) => entry.$1['action']), ['mine', 'unclaim']);
    expect(seen[0].$2, contains(AuthScope.repeaterMine));
    expect(seen[1].$2, contains(AuthScope.repeaterUnclaim));
    for (final entry in seen) {
      expect(entry.$1, isNot(contains('key')));
    }
    next = http.Response(
        jsonEncode({'success': false, 'reason': 'rate_limited'}), 429,
        headers: {'retry-after': '40'});
    final limited = await admin.mine();
    expect(limited.failure, RepeaterAdminFailureKind.rateLimited);
    expect(limited.retryAfter!.inSeconds, inInclusiveRange(39, 41));
  });

  test('a bare transport success retains signed live work', () async {
    final (_, queue) =
        await queueFixture(batch: () async => reply({'success': true}));
    await fixtureRx(queue, 44);
    await queue.forceUpload();
    expect(queue.queueSize, 1);
  });

  test('accepted batch with failed source deletion stays out of a manual copy',
      () async {
    SharedPreferences.setMockInitialValues({});
    final dest = OfflineSessionService();
    await dest.init();
    late ApiQueueService active;
    var sends = 0;
    final (api, queue) = await queueFixture(batch: () async {
      sends++;
      await active.testBox!.close();
      return reply({
        'success': true,
        'expires_at': time + 300,
        'grp_data_app_id': 0x01D0,
        'tx_allowed': true,
        'rejected': 0
      });
    });
    active = queue;
    await fixtureRx(queue, 1);
    await queue.forceUpload();
    final stored = Hive.box<String>('drive_batches_v1').get(api.driveOwner);
    expect(jsonDecode(stored!)['accepted'], true);
    queue.testBox = await Hive.openBox<ApiQueueItem>('live_${api.driveOwner}',
        crashRecovery: false);
    await queue.enqueueRx(
        latitude: 0,
        longitude: 0,
        heardRepeats: 'FF(5.25)',
        timestamp: 2,
        repeaterId: 'FF',
        externalAntenna: false);
    expect(
        await queue.transferForDisconnect(dest, devicePublicKey: 'aa' * 32), 1);
    expect(dest.sessions.single.data['pings'].single['timestamp'], 2);
    expect(sends, 1);
  });

  test('clear cancels the frozen batch before replay and rebind', () async {
    final sent = <int>[];
    final (api, queue) = await queueFixture(
        observe: (body, id) => sent.add(body['data'].single['timestamp']),
        batch: () async {
          if (sent.length == 1) throw TimeoutException('lost');
          return reply({
            'success': true,
            'rejected': 0,
            'expires_at': time + 300,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': true
          });
        });
    await fixtureRx(queue, 1);
    await queue.forceUpload();
    await queue.clear();
    await fixtureRx(queue, 2);
    await queue.forceUpload();
    expect(sent, [1, 2]);
    await Hive.close();
    final next = ApiQueueService(apiService: api);
    await next.init();
    addTearDown(next.dispose);
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    expect(next.queueSize, 0);
  });

  for (final removed in [false, true]) {
    test('clear interruption before journal retirement removed=$removed',
        () async {
      final sent = <int>[];
      final (api, queue) = await queueFixture(
          observe: (body, id) => sent.add(body['data'].single['timestamp']),
          batch: () async {
            if (sent.length == 1) throw TimeoutException('lost');
            return reply({
              'success': true,
              'rejected': 0,
              'expires_at': time + 300,
              'grp_data_app_id': 0x01D0,
              'tx_allowed': true
            });
          });
      await fixtureRx(queue, 11);
      await queue.forceUpload();
      Future<void>? arrival;
      queue.onBatchClear = (deleted) async {
        if (deleted == removed) {
          // A capture during the clear waits for it, then lands after it.
          arrival = queue.enqueueRx(
              latitude: 0,
              longitude: 0,
              heardRepeats: 'FF(5.25)',
              timestamp: 12,
              repeaterId: 'FF',
              externalAntenna: false);
          throw const OfflineSaveException();
        }
      };
      await expectLater(queue.clear(), throwsA(isA<OfflineSaveException>()));
      await arrival;
      await Hive.close();
      final next = ApiQueueService(apiService: api);
      await next.init();
      addTearDown(next.dispose);
      await api.requestAuth(
          reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
      expect(next.queueSize, 1);
      await next.forceUpload();
      expect(sent, [11, 12]);
      expect(next.queueSize, 0);
    });
  }

  test('clear during a late batch response protects subsequent arrivals',
      () async {
    final entered = Completer<void>(), release = Completer<void>();
    var sent = 0;
    final (_, queue) = await queueFixture(batch: () async {
      if (sent++ == 0) {
        entered.complete();
        await release.future;
      }
      return reply({
        'success': true,
        'rejected': 0,
        'expires_at': time + 300,
        'grp_data_app_id': 0x01D0,
        'tx_allowed': true
      });
    });
    await fixtureRx(queue, 1);
    final first = queue.forceUpload();
    await entered.future;
    await queue.clear();
    await fixtureRx(queue, 2);
    release.complete();
    await first;
    expect(queue.queueSize, 1);
    await queue.forceUpload();
    expect(sent, 2);
    expect(queue.queueSize, 0);
  });

  for (final deferred in [false, true]) {
    test('clear waits for earlier tag handoff deferred=$deferred', () async {
      final (api, queue) = await queueFixture();
      final id = api.sessionId!;
      await api.reserveTag(id, capture);
      final box = queue.testBox!;
      if (deferred) queue.testBox = null;
      final writing = queue.finishTag(id, 1, 'FF(7.25)');
      if (deferred) {
        await expectLater(writing, throwsA(isA<OfflineSaveException>()));
        queue.testBox = box;
      }
      final clear = queue.clear();
      await queue.enqueueRx(
          latitude: 0,
          longitude: 0,
          heardRepeats: 'FF(5.25)',
          timestamp: 21,
          repeaterId: 'FF',
          externalAntenna: false);
      if (!deferred) await writing;
      await clear;
      await queue.disconnectSnapshot();
      expect(queue.testBox!.values.map((item) => item.type), ['RX']);
      expect(api.reservations.pending, isNull);
      expect((await api.reserveTag(id, capture))?.counter, 2);
    });
  }

  test('clear includes a pending memory fallback but keeps later RX', () async {
    final (_, queue) = await queueFixture();
    final box = queue.testBox!;
    Future<void> capture(int timestamp) => queue.enqueueRx(
        latitude: 0,
        longitude: 0,
        heardRepeats: 'FF(5.25)',
        timestamp: timestamp,
        repeaterId: 'FF',
        externalAntenna: false);
    queue.testBox = null;
    final first = capture(22);
    queue.testBox = box;
    final clear = queue.clear();
    await capture(23);
    await first;
    await clear;
    expect(queue.queueSize, 1);
    expect(box.values.single.toApiJson()['timestamp'], 23);
  });

  Map<String, dynamic> accepted([int rejected = 0]) => {
        'success': true,
        'rejected': rejected,
        if (rejected > 0) 'rejected_reason': 'wire_tag_mismatch',
        'expires_at': time + 300,
        'grp_data_app_id': 0x01D0,
        'tx_allowed': true
      };

  test('a held operation conflict is settled by the server record', () async {
    final sent = <(String, String)>[];
    final (api, queue) = await queueFixture(
        observe: (body, id) => sent.add((id, jsonEncode(body))),
        batch: () async => sent.length < 5
            ? denial(AuthStatus.operationConflict)
            : reply(accepted()));
    final notices = <String>[];
    queue.onPersistenceError = notices.add;
    var credited = 0;
    queue.onUploadSuccess = (count, _) => credited += count;
    await fixtureRx(queue, 7);
    await queue.forceUpload();
    expect(sent.length, 1);
    expect(queue.queueSize, 1);
    expect(
        jsonDecode(Hive.box<String>('drive_batches_v1').get(api.driveOwner)!)[
            'conflict'],
        true);
    // The exact bytes go out again under the same operation. A second
    // refusal means nothing was written for them, so the rows are freed.
    await queue.forceUpload();
    expect(sent.length, 2);
    expect(sent[1], sent[0]);
    expect(queue.queueSize, 1);
    expect(Hive.box<String>('drive_batches_v1').get(api.driveOwner), isNull);
    // The rows travel as a new operation with no embedded refill.
    await queue.forceUpload();
    expect(sent.length, 3);
    final first = jsonDecode(sent[0].$2) as Map;
    final next = jsonDecode(sent[2].$2) as Map;
    expect(sent[2].$1, isNot(sent[0].$1));
    expect(next['data'], first['data']);
    expect(next.containsKey('refill'), false);
    expect(queue.queueSize, 1);
    await queue.forceUpload();
    await queue.forceUpload();
    expect(sent.length, 5);
    expect(sent[4].$1, isNot(sent[2].$1));
    expect(queue.queueSize, 0);
    expect(credited, 1);
    expect(notices, isEmpty);
  });

  test('a recorded result settles a held conflict without a second credit',
      () async {
    final sent = <(String, String)>[];
    final (_, queue) = await queueFixture(
        observe: (body, id) => sent.add((id, jsonEncode(body))),
        batch: () async => sent.length == 1
            ? denial(AuthStatus.operationConflict)
            : reply(accepted()));
    var credited = 0;
    queue.onUploadSuccess = (count, _) => credited += count;
    await fixtureRx(queue, 8);
    await queue.forceUpload();
    expect(queue.queueSize, 1);
    await queue.forceUpload();
    expect(sent.length, 2);
    expect(sent[1], sent[0]);
    expect(queue.queueSize, 0);
    expect(credited, 1);
    await queue.forceUpload();
    expect(sent.length, 2);
  });

  test('a conflict that survives two new operations stays held, not sent',
      () async {
    var calls = 0;
    final (api, queue) = await queueFixture(batch: () async {
      calls++;
      return denial(AuthStatus.operationConflict);
    });
    final notices = <String>[];
    queue.onPersistenceError = notices.add;
    await fixtureRx(queue, 7);
    for (var pass = 0; pass < 8; pass++) {
      await queue.forceUpload();
    }
    // First send, replay, new operation, replay, new operation, then held.
    expect(calls, 5);
    expect(notices.single, contains('held for reconciliation'));
    expect(queue.queueSize, 1);
    final files = OfflineSessionService();
    SharedPreferences.setMockInitialValues({});
    await files.init();
    // A save keeps the conflicted rows out of the manual copy and out of
    // the queue. They wait for the server's record or the driver's clear.
    expect(await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
        0);
    expect(files.sessions, isEmpty);
    expect(calls, 5);
    expect(queue.queueSize, 0);
    expect(queue.heldRecordCount, 1);
    await Hive.close();
    final next = ApiQueueService(apiService: api);
    await next.init();
    addTearDown(next.dispose);
    expect(next.heldRecordCount, 1);
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    expect(next.queueSize, 0);
    await next.clear();
    expect(next.heldRecordCount, 0);
  });

  test('an unanswered batch is settled by its operation before any manual copy',
      () async {
    final sent = <(String, String)>[];
    final (_, queue) = await queueFixture(
        observe: (body, id) => sent.add((id, jsonEncode(body))),
        batch: () async {
          if (sent.length == 1) throw TimeoutException('lost');
          return reply(accepted());
        });
    var credited = 0;
    queue.onUploadSuccess = (count, _) => credited += count;
    SharedPreferences.setMockInitialValues({});
    final files = OfflineSessionService();
    await files.init();
    await fixtureRx(queue, 31);
    await queue.forceUpload();
    expect(queue.queueSize, 1);
    // The server had accepted it. The replay returns that record, so the
    // rows are credited once and never reach a manual recording.
    expect(await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
        0);
    expect(sent.length, 2);
    expect(sent[1], sent[0]);
    expect(files.sessions, isEmpty);
    expect(queue.queueSize, 0);
    expect(credited, 1);
  });

  /// A drive against the batch peer. The wire can lose a request before it
  /// arrives, or its reply on the way back.
  Future<(ApiService, ApiQueueService, _BatchPeer, _Wire)> endedDrive(
      {Duration Function()? uptime, OfflineSessionService? saved}) async {
    final peer = _BatchPeer(() => time);
    final wire = _Wire();
    final (api, queue) = await queueFixture(
        saved: saved,
        uptime: uptime,
        session: (admission) => 'ZZZ-20261217-000${4 + admission}',
        onAuth: peer.auth,
        wardrive: (body, op) async {
          if (body['action'] != 'batch') return reply(accepted());
          wire.sent.add((op, jsonEncode(body)));
          if (wire.lose == 'request') throw TimeoutException('lost');
          if (wire.lose == 'offline') {
            throw ConnectionNotOpened("Failed host lookup: 'example.invalid'");
          }
          if (wire.fail case final Object error) throw error;
          final hold = wire.hold;
          final posted = wire.posted;
          final answer = wire.answer?.call(body, op) ?? peer.post(body, op);
          posted?.complete();
          if (hold != null) await hold.future;
          if (wire.lose == 'reply') throw TimeoutException('lost');
          return answer;
        });
    return (api, queue, peer, wire);
  }

  Future<OfflineSessionService> manualFiles() async {
    SharedPreferences.setMockInitialValues({});
    final files = OfflineSessionService();
    await files.init();
    return files;
  }

  Future<void> nextDrive(ApiService api, ApiQueueService queue,
      {bool release = true}) async {
    if (release) {
      await api.requestAuth(reason: 'disconnect', publicKey: 'aa' * 32);
    }
    await queue.clearOnDisconnect();
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
  }

  Box<String> endedBox() => Hive.box<String>('drive_ended_v1');

  test(
      'only the rows of a possibly sent batch are kept back from a manual copy',
      () async {
    final (api, queue, peer, wire) = await endedDrive();
    final held = <int>[];
    queue.onUploadHeld = held.add;
    final files = await manualFiles();
    await fixtureRx(queue, 32);
    wire.lose = 'request';
    await queue.forceUpload();
    expect(
        jsonDecode(
            Hive.box<String>('drive_batches_v1').get(api.driveOwner)!)['sent'],
        isNotNull);
    await fixtureRx(queue, 33);
    // The drive ends with no answer. The batch that may have arrived stays
    // out of the manual copy. The row that was never in it is saved.
    expect(await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
        1);
    expect(files.sessions.single.data['pings'].single['timestamp'], 33);
    expect(held, [1]);
    expect(queue.queueSize, 0);
    expect(queue.heldRecordCount, 1);
    expect(endedBox().length, 1);
    expect(Hive.box<String>('drive_batches_v1').get(api.driveOwner), isNull);
    // One retry while the drive was still open, same bytes and operation.
    expect(wire.sent.length, 2);
    expect(wire.sent[1], wire.sent[0]);
    expect(peer.commits, 0);
  });

  test('a batch that never left the phone is saved with the rest', () async {
    final (api, queue, peer, wire) = await endedDrive();
    final held = <int>[];
    queue.onUploadHeld = held.add;
    final files = await manualFiles();
    await fixtureRx(queue, 34);
    wire.lose = 'offline';
    await queue.forceUpload();
    // Frozen, but no connection was ever opened for it.
    final frozen =
        jsonDecode(Hive.box<String>('drive_batches_v1').get(api.driveOwner)!);
    expect(frozen['body'], isNotNull);
    expect(frozen.containsKey('sent'), false);
    await fixtureRx(queue, 35);
    expect(await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
        2);
    expect(files.sessions.single.data['pings'].map((row) => row['timestamp']),
        [34, 35]);
    expect(held, isEmpty);
    expect(queue.heldRecordCount, 0);
    expect(endedBox().isEmpty, true);
    expect(wire.sent.length, 1);
    expect(peer.commits, 0);
    // Nothing is left to ask the server about on the next drive.
    wire.lose = null;
    await nextDrive(api, queue);
    await queue.forceUpload();
    expect(wire.sent.length, 1);
  });

  test('a connection failure after an earlier timeout still counts as sent',
      () async {
    final (api, queue, _, wire) = await endedDrive();
    await fixtureRx(queue, 36);
    wire.lose = 'request';
    await queue.forceUpload();
    wire.lose = 'offline';
    await queue.forceUpload();
    expect(wire.sent.length, 2);
    expect(
        jsonDecode(
            Hive.box<String>('drive_batches_v1').get(api.driveOwner)!)['sent'],
        isNotNull);
  });

  // The same operating system text on a connection that was already open
  // says nothing about what the server received.
  for (final (name, error) in <(String, Object)>[
    ('no route', const SocketException('No route to host')),
    ('unreachable', const SocketException('Network is unreachable')),
    (
      'refused text',
      http.ClientException('SocketException: Connection refused')
    ),
    (
      'lookup text',
      http.ClientException("Failed host lookup: 'example.invalid'")
    ),
  ]) {
    test('a failure on an open connection counts as sent ($name)', () async {
      final (api, queue, _, wire) = await endedDrive();
      final files = await manualFiles();
      await fixtureRx(queue, 46);
      wire.fail = error;
      await queue.forceUpload();
      expect(wire.sent.length, 1);
      expect(
          jsonDecode(Hive.box<String>('drive_batches_v1').get(api.driveOwner)!)[
              'sent'],
          isNotNull);
      // It is kept back at the end of the drive, never saved for a manual
      // upload that could credit it twice.
      expect(
          await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
          0);
      expect(files.sessions, isEmpty);
      expect(queue.heldRecordCount, 1);
    });
  }

  test('a batch still on the wire is kept back and its late answer is not lost',
      () async {
    final (api, queue, peer, wire) = await endedDrive();
    var credited = 0;
    queue.onUploadSuccess = (count, _) => credited += count;
    final files = await manualFiles();
    await fixtureRx(queue, 37);
    final hold = wire.hold = Completer<void>();
    final posted = wire.posted = Completer<void>();
    final upload = queue.forceUpload();
    // The server has committed the batch. Its reply is still on the way.
    await posted.future;
    wire.hold = null;
    wire.posted = null;
    await fixtureRx(queue, 38);
    expect(await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
        1);
    expect(files.sessions.single.data['pings'].single['timestamp'], 38);
    expect(queue.heldRecordCount, 1);
    // The answer arrives after the save. It is not applied to a queue that
    // has moved on, and the server's record still credits the batch once.
    hold.complete();
    await upload;
    expect(credited, 0);
    await nextDrive(api, queue);
    await queue.forceUpload();
    expect(credited, 1);
    expect(peer.commits, 1);
    expect(queue.heldRecordCount, 0);
    expect(wire.sent.map((request) => request.$1).toSet().length, 1);
  });

  test('a session refusal that answers the first request frees the batch',
      () async {
    final (api, queue, peer, wire) = await endedDrive();
    final held = <int>[];
    queue.onUploadHeld = held.add;
    final files = await manualFiles();
    var saved = -1;
    api.onSessionError = (reason, message, {subReason}) async {
      // The handler runs inside the upload that was refused, as in the app.
      saved =
          await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32);
    };
    await fixtureRx(queue, 39);
    await fixtureRx(queue, 40);
    wire.answer = (_, __) => denial(AuthStatus.sessionRevoked);
    await queue.forceUpload();
    expect(wire.sent.length, 1);
    expect(saved, 2);
    expect(files.sessions.single.data['pings'].map((row) => row['timestamp']),
        [39, 40]);
    expect(held, isEmpty);
    expect(queue.heldRecordCount, 0);
    expect(queue.queueSize, 0);
    expect(peer.commits, 0);
  });

  test('a session refusal of a retry leaves the possibly sent batch kept back',
      () async {
    final (api, queue, peer, wire) = await endedDrive();
    final held = <int>[];
    queue.onUploadHeld = held.add;
    final files = await manualFiles();
    var saved = -1;
    api.onSessionError = (reason, message, {subReason}) async {
      saved =
          await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32);
    };
    await fixtureRx(queue, 41);
    // The first request commits and its reply is lost. The retry meets a
    // session that has ended in the meantime.
    wire.lose = 'reply';
    await queue.forceUpload();
    expect(peer.commits, 1);
    await fixtureRx(queue, 42);
    wire.lose = null;
    wire.answer = (_, __) => denial(AuthStatus.sessionRevoked);
    await queue.forceUpload();
    expect(wire.sent.length, 2);
    expect(saved, 1);
    expect(files.sessions.single.data['pings'].single['timestamp'], 42);
    expect(held, [1]);
    expect(queue.heldRecordCount, 1);
  });

  test(
      'a session refusal of the retry a save makes itself still saves the rest',
      () async {
    final (api, queue, peer, wire) = await endedDrive();
    final held = <int>[];
    queue.onUploadHeld = held.add;
    final files = await manualFiles();
    final refusals = <String?>[];
    // A save that is already running hears the refusal and carries on.
    api.onSessionError =
        (reason, message, {subReason}) async => refusals.add(reason);
    await fixtureRx(queue, 43);
    wire.lose = 'reply';
    await queue.forceUpload();
    await fixtureRx(queue, 44);
    wire.lose = null;
    wire.answer = (_, __) => denial(AuthStatus.sessionRevoked);
    expect(await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
        1);
    expect(refusals, ['session_revoked']);
    expect(wire.sent.length, 2);
    expect(files.sessions.single.data['pings'].single['timestamp'], 44);
    expect(held, [1]);
    expect(queue.heldRecordCount, 1);
    expect(peer.commits, 1);
  });

  test('a release waits for a batch request that is still out', () async {
    final (api, queue, peer, wire) = await endedDrive();
    var credited = 0;
    queue.onUploadSuccess = (count, _) => credited += count;
    final first = api.sessionId!;
    await fixtureRx(queue, 45);
    final hold = wire.hold = Completer<void>();
    final posted = wire.posted = Completer<void>();
    final upload = queue.forceUpload();
    await posted.future;
    wire.hold = null;
    wire.posted = null;
    // The driver disconnects while the batch has no answer yet. The server
    // must not see the session end before it has answered the batch.
    final release = api.requestAuth(reason: 'disconnect', publicKey: 'aa' * 32);
    await pumpEventQueue();
    expect(peer.closed, isEmpty);
    hold.complete();
    await upload;
    await release;
    expect(peer.closed, {first});
    expect(peer.commits, 1);
    // An answer that arrives once the release has begun is not applied.
    // The server's record credits the batch on the next drive, once.
    expect(credited, 0);
    await nextDrive(api, queue, release: false);
    await queue.forceUpload();
    expect(credited, 1);
    expect(peer.commits, 1);
    expect(queue.queueSize, 0);
    expect(queue.heldRecordCount, 0);
  });

  test('a committed batch whose reply was lost is credited once by its record',
      () async {
    final (api, queue, peer, wire) = await endedDrive();
    var credited = 0;
    queue.onUploadSuccess = (count, _) => credited += count;
    final files = await manualFiles();
    final first = api.sessionId!;
    await fixtureRx(queue, 101);
    wire.lose = 'reply';
    await queue.forceUpload();
    expect(peer.commits, 1);
    await fixtureRx(queue, 102);
    expect(await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
        1);
    expect(files.sessions.single.data['pings'].single['timestamp'], 102);
    wire.lose = null;
    await nextDrive(api, queue);
    expect(api.sessionId, isNot(first));
    final open = (
      api.listeningOnly,
      api.sessionExpiresAt,
      api.reservations.issued,
      api.reservations.low
    );
    // A reply that looked like a live one must change nothing either.
    wire.answer = (body, op) {
      final recorded = peer.post(body, op);
      if (body['session_id'] != first) return recorded;
      return reply({
        ...jsonDecode(recorded.body) as Map,
        'grp_data_app_id': 0x01D0,
        'tx_allowed': true,
        'expires_at': time + 9000,
        ...block(1985)
      });
    };
    await queue.forceUpload();
    // The exact bytes went out again under the first session and operation.
    expect(wire.sent.length, 3);
    expect(wire.sent[2], wire.sent[0]);
    expect(jsonDecode(wire.sent[2].$2)['session_id'], first);
    expect(peer.commits, 1);
    expect(credited, 1);
    expect(queue.heldRecordCount, 0);
    expect(endedBox().isEmpty, true);
    // Nothing from the ended session reached the open one: no expiry, no
    // transmit permission and no tags.
    expect((
      api.listeningOnly,
      api.sessionExpiresAt,
      api.reservations.issued,
      api.reservations.low
    ), open);
    // It is neither asked about nor credited a second time.
    await queue.forceUpload();
    expect(wire.sent.length, 3);
    await fixtureRx(queue, 103);
    await queue.forceUpload();
    expect(wire.sent.length, 4);
    expect(wire.sent[3].$1, isNot(wire.sent[0].$1));
    expect(jsonDecode(wire.sent[3].$2)['session_id'], api.sessionId);
    expect(peer.commits, 2);
    expect(credited, 2);
  });

  for (final ending in ['closed', 'timed out']) {
    test(
        'a batch the server never held is queued again after two refusals, '
        'session $ending', () async {
      final (api, queue, peer, wire) = await endedDrive();
      var credited = 0;
      queue.onUploadSuccess = (count, _) => credited += count;
      final files = await manualFiles();
      final first = api.sessionId!;
      await fixtureRx(queue, 111);
      wire.lose = 'request';
      await queue.forceUpload();
      expect(
          await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
          0);
      expect(queue.heldRecordCount, 1);
      wire.lose = null;
      if (ending == 'timed out') peer.lapse(first);
      await nextDrive(api, queue, release: ending == 'closed');
      final statuses = <int>[];
      wire.answer = (body, op) {
        final answer = peer.post(body, op);
        statuses.add(answer.statusCode);
        return answer;
      };
      await queue.forceUpload();
      // Two reads of the record under the first session, both refused in
      // the way the server refuses a batch it holds nothing for. Only then
      // does the row travel as a new operation of the open session.
      expect(statuses, [ending == 'closed' ? 403 : 401, statuses.first, 200]);
      expect(wire.sent.length, 5);
      expect(wire.sent[2], wire.sent[0]);
      expect(wire.sent[3], wire.sent[0]);
      final reissued = jsonDecode(wire.sent[4].$2) as Map;
      expect(wire.sent[4].$1, isNot(wire.sent[0].$1));
      expect(reissued['session_id'], api.sessionId);
      expect(reissued['data'], jsonDecode(wire.sent[0].$2)['data']);
      expect(peer.commits, 1);
      expect(credited, 1);
      expect(queue.heldRecordCount, 0);
      expect(queue.queueSize, 0);
      expect(files.sessions, isEmpty);
      // The refusal stayed with that batch. The grant is still good.
      expect(coordinator.status, isNull);
    });
  }

  test('a single refusal never releases the rows', () async {
    var now = DateTime.utc(2026, 12, 17, 12);
    await withClock(Clock(() => now), () async {
      final (api, queue, peer, wire) = await endedDrive();
      final files = await manualFiles();
      final first = api.sessionId!;
      await fixtureRx(queue, 121);
      wire.lose = 'request';
      await queue.forceUpload();
      await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32);
      wire.lose = null;
      await nextDrive(api, queue);
      var reads = 0;
      wire.answer = (body, op) {
        if (body['session_id'] != first) return null;
        // The second read meets an outage, which is never a verdict.
        return ++reads == 2
            ? http.Response('', 503, headers: {'retry-after': '60'})
            : null;
      };
      await queue.forceUpload();
      expect(reads, 2);
      expect(wire.sent.length, 4);
      expect(queue.heldRecordCount, 1);
      expect(queue.queueSize, 0);
      expect(peer.commits, 0);
      // The outage did not pause the drive, and nothing is asked again
      // before the wait the server named has passed.
      expect(coordinator.status, isNull);
      await queue.forceUpload();
      expect(reads, 2);
      now = now.add(const Duration(minutes: 5));
      await queue.forceUpload();
      expect(reads, 4);
      expect(queue.heldRecordCount, 0);
      expect(peer.commits, 1);
      expect(jsonDecode(wire.sent.last.$2)['session_id'], api.sessionId);
    });
  });

  test('a refusal is no verdict without another request accepted close in time',
      () async {
    var now = DateTime.utc(2026, 12, 17, 12);
    var up = Duration.zero;
    await withClock(Clock(() => now), () async {
      final (api, queue, peer, wire) = await endedDrive(uptime: () => up);
      final files = await manualFiles();
      await fixtureRx(queue, 131);
      wire.lose = 'request';
      await queue.forceUpload();
      await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32);
      wire.lose = null;
      await nextDrive(api, queue);
      // Nothing else was accepted under this grant for a while, so the
      // refusal could as well come from a wrong clock or a stale grant.
      up += const Duration(minutes: 3);
      await queue.forceUpload();
      expect(wire.sent.length, 3);
      expect(queue.heldRecordCount, 1);
      expect(peer.commits, 0);
      // A heartbeat is accepted under the same grant and key.
      expect((await api.sendHeartbeat(lat: 0, lon: 0))?['success'], true);
      now = now.add(const Duration(minutes: 5));
      await queue.forceUpload();
      expect(queue.heldRecordCount, 0);
      expect(peer.commits, 1);
    });
  });

  /// What a drop must leave alone: the queue rows, every saved recording
  /// and each file of the recording store.
  String besides(ApiQueueService queue, OfflineSessionService files) =>
      jsonEncode({
        'queue': [for (final item in queue.testBox!.values) item.toApiJson()],
        'saved': [for (final session in files.sessions) session.data],
        'journal': Hive.box<String>('drive_batches_v1').toMap(),
        'disk': {
          for (final file
              in recordingsDir
                  .listSync(recursive: true)
                  .whereType<File>()
                  .toList()
                ..sort((a, b) => a.path.compareTo(b.path)))
            file.path: base64Encode(file.readAsBytesSync())
        },
      });

  /// A drive that ends with one batch sent and unanswered, one row saved
  /// for a manual upload and one row still in the queue. [signed] saves
  /// into the recording store a phone uses.
  Future<
      (
        ApiService,
        ApiQueueService,
        _BatchPeer,
        _Wire,
        OfflineSessionService
      )> keptBatch({bool signed = false}) async {
    OfflineSessionService? disk;
    if (signed) {
      SharedPreferences.setMockInitialValues({});
      disk = mobile();
      await disk.init();
    }
    final (api, queue, peer, wire) = await endedDrive(saved: disk);
    final files = disk ?? await manualFiles();
    await fixtureRx(queue, 161);
    wire.lose = 'request';
    await queue.forceUpload();
    await fixtureRx(queue, 162);
    expect(await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
        1);
    await fixtureRx(queue, 163);
    wire.lose = null;
    expect(queue.heldRecordCount, 1);
    expect(endedBox().length, 1);
    expect(Hive.box<ApiQueueItem>('ended_${api.driveOwner}').length, 1);
    expect(files.sessions.single.data['pings'].single['timestamp'], 162);
    expect(queue.queueSize, 1);
    expect(wire.sent.length, 2);
    return (api, queue, peer, wire, files);
  }

  for (final signed in [false, true]) {
    test(
        'a key rotation drops a kept batch and leaves a saved recording alone '
        '(${signed ? 'phone' : 'plain'} store)', () async {
      final (api, queue, peer, wire, files) = await keptBatch(signed: signed);
      final owner = api.driveOwner!;
      final before = besides(queue, files);
      expect((await coordinator.verifyAgain(rotate: true)).generation, 2);
      await nextDrive(api, queue);
      // The record of that batch can never be read under the new key. It is
      // gone, with its rows, and nothing was asked or sent for it.
      expect(queue.heldRecordCount, 0);
      expect(endedBox().isEmpty, true);
      expect(Hive.box<ApiQueueItem>('ended_$owner').isEmpty, true);
      expect(wire.sent.length, 2);
      // The saved recording still waits for its manual upload, and the queue
      // row is still queued.
      expect(besides(queue, files), before);
      expect(files.sessions.single.data['pings'].single['timestamp'], 162);
      await queue.forceUpload();
      expect(wire.sent.length, 3);
      expect(jsonDecode(wire.sent[2].$2)['data'].single['timestamp'], 163);
      expect(jsonDecode(wire.sent[2].$2)['session_id'], api.sessionId);
      expect(peer.commits, 1);
      expect(queue.queueSize, 0);
      expect(besides(queue, files), isNot(before));
      expect(files.sessions.single.data['pings'].single['timestamp'], 162);
    });
  }

  test('a batch sent under a key rotated during the drive is not kept at all',
      () async {
    final (_, queue, peer, wire) = await endedDrive();
    final held = <int>[];
    final dropped = <int>[];
    queue.onUploadHeld = held.add;
    queue.onUploadDropped = dropped.add;
    final files = await manualFiles();
    await fixtureRx(queue, 171);
    wire.lose = 'request';
    await queue.forceUpload();
    expect((await coordinator.verifyAgain(rotate: true)).generation, 2);
    await fixtureRx(queue, 172);
    expect(await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
        1);
    // The driver is not told that it waits for a check that cannot happen.
    expect(held, isEmpty);
    expect(dropped, [1]);
    expect(queue.heldRecordCount, 0);
    expect(endedBox().isEmpty, true);
    expect(files.sessions.single.data['pings'].single['timestamp'], 172);
    expect(queue.queueSize, 0);
    expect(peer.commits, 0);
  });

  test('a kept batch of another account is dropped, one of another radio stays',
      () async {
    final (api, queue, peer, wire, files) = await keptBatch();
    final key = endedBox().keys.single;
    final entry = jsonDecode(endedBox().get(key)!) as Map;
    // The mark names the installation, method and approval, not the radio.
    expect(entry['identity'], matches(RegExp(r'^[0-9a-f]{64}$')));
    expect(entry['identity'], isNot(entry['owner']));
    expect(entry['generation'], 1);
    final before = besides(queue, files);

    // Another radio on the same installation and account settles nothing
    // and drops nothing: the first radio can still come back.
    await api.requestAuth(reason: 'disconnect', publicKey: 'aa' * 32);
    await queue.clearOnDisconnect();
    await api.requestAuth(
        reason: 'connect', publicKey: 'bb' * 32, lat: 0, lon: 0);
    expect(api.driveOwner, isNot(entry['owner']));
    await queue.forceUpload();
    expect(queue.heldRecordCount, 1);
    expect(endedBox().get(key), jsonEncode(entry));
    expect(wire.sent.length, 2);

    // The same radio under another approval: the stored result belongs to
    // an account this installation no longer uploads for.
    await endedBox().put(key, jsonEncode({...entry, 'identity': 'f' * 64}));
    await api.requestAuth(reason: 'disconnect', publicKey: 'bb' * 32);
    await queue.clearOnDisconnect();
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    expect(queue.heldRecordCount, 0);
    expect(endedBox().isEmpty, true);
    expect(Hive.box<ApiQueueItem>('ended_${entry['owner']}').isEmpty, true);
    expect(wire.sent.length, 2);
    expect(besides(queue, files), before);
    expect(peer.commits, 0);
  });

  test('a kept batch is dropped 90 days after it was sent, not before',
      () async {
    var now = DateTime.utc(2026, 12, 17, 12);
    await withClock(Clock(() => now), () async {
      final (api, queue, _, wire, files) = await keptBatch();
      final owner = api.driveOwner!;
      final before = besides(queue, files);
      Future<int> shown() async {
        final fresh = ApiQueueService(apiService: api);
        addTearDown(fresh.dispose);
        await fresh.init();
        return fresh.heldRecordCount;
      }

      now = now.add(const Duration(days: 89, hours: 23));
      expect(await shown(), 1);
      expect(endedBox().length, 1);
      now = now.add(const Duration(hours: 1));
      // The count the Data settings tile shows is taken when the app
      // starts, with no radio connected and nothing sent.
      expect(await shown(), 0);
      expect(endedBox().isEmpty, true);
      expect(Hive.box<ApiQueueItem>('ended_$owner').isEmpty, true);
      expect(wire.sent.length, 2);
      expect(besides(queue, files), before);
    });
  });

  test('an interrupted drop finishes and touches only its own entries',
      () async {
    final (api, queue, _, wire, files) = await keptBatch();
    final owner = api.driveOwner!;
    final key = endedBox().keys.single;
    final entry = jsonDecode(endedBox().get(key)!) as Map;
    final rows = Hive.box<ApiQueueItem>('ended_$owner');
    // Rows of some other operation and a batch kept for another server.
    await rows.put('other|0', rows.values.single.copy());
    await endedBox().put(
        'elsewhere|op',
        jsonEncode({
          ...entry,
          'audience': 'https://elsewhere.example.invalid',
          'generation': 7
        }));
    final before = besides(queue, files);
    Future<int> restart() async {
      final fresh = ApiQueueService(apiService: api);
      addTearDown(fresh.dispose);
      await fresh.init();
      return fresh.heldRecordCount;
    }

    // The decision was written and the app died before anything was removed.
    await endedBox().put(key, jsonEncode({...entry, 'dropped': true}));
    expect(await restart(), 0);
    expect(endedBox().keys, ['elsewhere|op']);
    expect(rows.keys, ['other|0']);

    // The rows were removed and the app died before the entry was.
    await endedBox().put(key, jsonEncode({...entry, 'dropped': true}));
    expect(await restart(), 0);
    expect(endedBox().keys, ['elsewhere|op']);
    expect(rows.keys, ['other|0']);
    expect(wire.sent.length, 2);
    expect(besides(queue, files), before);
  });

  test('answers that are no verdict keep the batch and are not hammered',
      () async {
    var now = DateTime.utc(2026, 12, 17, 12);
    await withClock(Clock(() => now), () async {
      final (api, queue, peer, wire) = await endedDrive();
      final files = await manualFiles();
      final first = api.sessionId!;
      await fixtureRx(queue, 151);
      wire.lose = 'reply';
      await queue.forceUpload();
      await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32);
      wire.lose = null;
      await nextDrive(api, queue);
      http.Response? next;
      var reads = 0;
      wire.answer = (body, op) {
        if (body['session_id'] != first) return null;
        reads++;
        return next;
      };
      for (final answer in [
        http.Response('', 503),
        http.Response(
            jsonEncode({'success': false, 'reason': 'rate_limited'}), 429,
            headers: {'retry-after': '60'}),
        denial(AuthStatus.operationConflict),
        reply({'success': true}),
      ]) {
        next = answer;
        final before = reads;
        await queue.forceUpload();
        expect(reads, before + 1);
        // Asking again at once sends nothing.
        await queue.forceUpload();
        expect(reads, before + 1);
        expect(queue.heldRecordCount, 1);
        expect(coordinator.status, isNull);
        now = now.add(const Duration(hours: 1));
      }
      // The record answers at last and the batch is credited once.
      next = null;
      var credited = 0;
      queue.onUploadSuccess = (count, _) => credited += count;
      await queue.forceUpload();
      expect(credited, 1);
      expect(peer.commits, 1);
      expect(queue.heldRecordCount, 0);
    });
  });

  test('a tagged transmission of an ended batch is never sent again', () async {
    final (api, queue, peer, wire) = await endedDrive();
    final files = await manualFiles();
    final id = api.sessionId!;
    await api.reserveTag(id, capture);
    await queue.finishTag(id, 1, 'None');
    await fixtureRx(queue, 2);
    wire.lose = 'request';
    await queue.forceUpload();
    expect(
        jsonDecode(wire.sent[0].$2)['data'].map((row) => row['type']).toSet(),
        {'RX', 'TX'});
    expect(await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
        0);
    expect(queue.heldRecordCount, 2);
    wire.lose = null;
    await nextDrive(api, queue);
    await queue.forceUpload();
    // The server held nothing. The observation goes into a new operation.
    // The transmission was tagged under the ended session and is dropped.
    final reissued = jsonDecode(wire.sent.last.$2) as Map;
    expect(reissued['session_id'], api.sessionId);
    expect(reissued['data'].map((row) => row['type']), ['RX']);
    expect(jsonEncode(reissued), isNot(contains('wire_tag')));
    expect(peer.commits, 1);
    expect(queue.heldRecordCount, 0);
    expect(queue.queueSize, 0);
  });

  test('a rejected transmission in the recorded result is credited as rejected',
      () async {
    final (api, queue, peer, wire) = await endedDrive();
    final credits = <String>[];
    queue.onUploadSuccess = (count, items) =>
        credits.add('$count ${items.map((item) => item.type).join(',')}');
    final files = await manualFiles();
    final id = api.sessionId!;
    await api.reserveTag(id, capture);
    await queue.finishTag(id, 1, 'None');
    await fixtureRx(queue, 2);
    peer.rejects = 1;
    wire.lose = 'reply';
    await queue.forceUpload();
    await queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32);
    wire.lose = null;
    await nextDrive(api, queue);
    await queue.forceUpload();
    expect(credits, ['1 RX']);
    expect(queue.heldRecordCount, 0);
  });

  test('a possibly sent batch left by a killed app waits for its record',
      () async {
    final (api, queue, peer, wire) = await endedDrive();
    var credited = 0;
    final first = api.sessionId!;
    await fixtureRx(queue, 161);
    wire.lose = 'reply';
    await queue.forceUpload();
    await fixtureRx(queue, 162);
    // No save ran. The next start finds the journal of the earlier drive.
    await Hive.close();
    peer.close(first);
    wire.lose = null;
    final next = ApiQueueService(apiService: api);
    await next.init();
    addTearDown(next.dispose);
    next.onUploadSuccess = (count, _) => credited += count;
    expect(next.heldRecordCount, 0);
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    expect(api.sessionId, isNot(first));
    // The batch left the queue at once. The other row stays for upload.
    expect(next.heldRecordCount, 1);
    expect(next.queueSize, 1);
    await next.forceUpload();
    expect(wire.sent.length, 3);
    expect(wire.sent[1], wire.sent[0]);
    expect(jsonDecode(wire.sent[2].$2)['data'].single['timestamp'], 162);
    expect(peer.commits, 2);
    expect(credited, 2);
    expect(next.heldRecordCount, 0);
    expect(next.queueSize, 0);
  });

  test('another owner on the same radio never receives a possibly sent batch',
      () async {
    SharedPreferences.setMockInitialValues({});
    final files = mobile();
    await files.init();
    final (api, queue, peer, wire) = await endedDrive(saved: files);
    var credited = 0;
    queue.onUploadSuccess = (count, _) => credited += count;
    final owner = api.driveOwner!;
    await fixtureRx(queue, 171);
    wire.lose = 'reply';
    await queue.forceUpload();
    await fixtureRx(queue, 172);
    // Someone else connects this radio before the first owner saved.
    final other = 'f' * 64;
    final box =
        await Hive.openBox<ApiQueueItem>('live_$other', crashRecovery: false);
    await LiveQueueTransfers().bind(other, 'ZZZ-20261217-0099',
        {'devicePublicKey': 'aa' * 32}, box, files, () => true);
    // The row that was never sent is offered for a manual upload. The
    // batch that may be on the server stays with the owner who sent it.
    expect(files.sessions.single.data['pings'].single['timestamp'], 172);
    expect(box.isEmpty, true);
    expect(Hive.box<ApiQueueItem>('live_$owner').isEmpty, true);
    final kept = jsonDecode(endedBox().values.single) as Map;
    expect(kept['owner'], owner);
    expect(kept['body'], wire.sent[0].$2);
    // The first owner returns and the record credits the batch once.
    wire.lose = null;
    peer.close(api.sessionId!);
    await nextDrive(api, queue, release: false);
    await queue.forceUpload();
    expect(wire.sent.last, wire.sent[0]);
    expect(peer.commits, 1);
    expect(credited, 1);
    expect(queue.heldRecordCount, 0);
  });

  test('clear empties captures still waiting in the batching buffer', () async {
    // A capture heard before the owner was known waits in the buffer.
    final (_, queue) = await queueFixture(
        early: (queue) => queue.enqueueRx(
            latitude: 0,
            longitude: 0,
            heardRepeats: 'FF(5.25)',
            timestamp: 51,
            repeaterId: 'FF',
            externalAntenna: false));
    expect(queue.pendingLiveRecordCount, 1);
    expect(queue.testBox!.isEmpty, true);
    await queue.clear();
    expect(queue.hasLiveRecords, false);
    await queue.disconnectSnapshot();
    expect(queue.testBox!.isEmpty, true);
    expect(queue.pendingLiveRecordCount, 0);
  });

  test('a refused clear keeps captures waiting in the batching buffer',
      () async {
    final (_, queue) = await queueFixture(
        early: (queue) => queue.enqueueRx(
            latitude: 0,
            longitude: 0,
            heardRepeats: 'FF(5.25)',
            timestamp: 52,
            repeaterId: 'FF',
            externalAntenna: false));
    expect(queue.pendingLiveRecordCount, 1);
    queue.onBatchClear = (_) async => throw const OfflineSaveException();
    await expectLater(queue.clear(), throwsA(isA<OfflineSaveException>()));
    // The driver is told nothing was cleared, and nothing was.
    expect(queue.pendingLiveRecordCount, 1);
    await queue.disconnectSnapshot();
    expect(
        queue.testBox!.values.single.timestamp.millisecondsSinceEpoch, 52000);
    queue.onBatchClear = null;
    await queue.clear();
    expect(queue.pendingLiveRecordCount, 0);
  });

  test('verified older transfer before the first copy migrates once', () async {
    final disk = _DriveDisk();
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesStorePlatform.instance = disk;
    final prior = OfflineSessionService();
    await prior.init();
    final (api, queue) = await queueFixture();
    await fixtureRx(queue, 13);
    disk.refuse = true;
    await expectLater(
        queue.transferForDisconnect(prior, devicePublicKey: 'aa' * 32),
        throwsA(anything));
    final id = jsonDecode(
        Hive.box<String>('drive_transfers_v1').get(api.driveOwner)!)['id'];
    expect(prior.sessionCount, 0);
    disk.refuse = false;
    await Hive.close();
    final restored = mobile();
    await restored.init();
    final next = ApiQueueService(apiService: api);
    await next.init();
    addTearDown(next.dispose);
    await next.recoverTransfers(restored);
    final file = restored.sessions.single;
    expect(file.transferId, id);
    expect(file.transferOwner, api.driveOwner);
    expect(file.source!['opening']?['ver'], 'UNKNOWN');
    expect(file.source!['opening']['kind'], 'legacy');
    expect(jsonEncode(file.source), isNot(contains(id)));
    expect(file.data['pings'].single['timestamp'], 13);
  });

  test('old marker migration survives split commit and cannot be claimed twice',
      () async {
    final disk = _DriveDisk();
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesStorePlatform.instance = disk;
    final prior = OfflineSessionService();
    await prior.init();
    final (api, queue) = await queueFixture();
    await fixtureRx(queue, 42);
    final owner = api.driveOwner!;
    final key = queue.testBox!.keys.single;
    disk.refuse = true;
    await expectLater(
        queue.transferForDisconnect(prior, devicePublicKey: 'aa' * 32),
        throwsA(isA<OfflineSaveException>()));
    disk.refuse = false;
    final marker = Hive.box<String>('drive_transfers_v1').get(owner)!;
    await Hive.close();
    final files = mobile();
    await files.init();
    final next = ApiQueueService(apiService: api);
    await next.init();
    addTearDown(next.dispose);
    final block = await Directory('${recordingsDir.path}/mirror.next').create();
    await expectLater(
        next.recoverTransfers(files), throwsA(isA<OfflineSaveException>()));
    expect(Hive.box<ApiQueueItem>('live_$owner').length, 1);
    final bytes = await File('${recordingsDir.path}/recordings').readAsString();
    final original = jsonDecode(
        jsonDecode(bytes.split('\n').last)['rows'].last)['recordingV1'];
    await block.delete();
    await Hive.close();
    final restored = mobile();
    await restored.init();
    final retry = ApiQueueService(apiService: api);
    await retry.init();
    addTearDown(retry.dispose);
    await retry.recoverTransfers(restored);
    final file = restored.sessions.single;
    expect(file.source, original);
    expect(file.transferId, jsonDecode(marker)['id']);
    expect(file.transferOwner, owner);
    await restored.deleteSession(file.filename);
    await Hive.box<ApiQueueItem>('live_$owner').put(
        key,
        ApiQueueItem.fromRx(
            latitude: 0,
            longitude: 0,
            heardRepeats: 'FF(5.25)',
            timestamp: 42,
            externalAntenna: false));
    await Hive.box<String>('drive_transfers_v1').put(owner, marker);
    await expectLater(
        retry.recoverTransfers(restored), throwsA(isA<OfflineSaveException>()));
    expect(restored.sessions, isEmpty);
    expect(Hive.box<ApiQueueItem>('live_$owner').length, 1);
  });

  test(
      'later unproved transfer keeps source and cannot mint a legacy recording',
      () async {
    final disk = _DriveDisk();
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesStorePlatform.instance = disk;
    final (api, queue) = await queueFixture();
    final files = mobile();
    await files.init();
    final other = OfflineSessionService();
    await other.init();
    await fixtureRx(queue, 99);
    disk.refuse = true;
    await expectLater(
        queue.transferForDisconnect(other, devicePublicKey: 'aa' * 32),
        throwsA(anything));
    disk.refuse = false;
    await Hive.close();
    final restored = mobile();
    await restored.init();
    final next = ApiQueueService(apiService: api);
    await next.init();
    addTearDown(next.dispose);
    await expectLater(
        next.recoverTransfers(restored), throwsA(isA<OfflineSaveException>()));
    expect(restored.sessions, isEmpty);
    expect(Hive.box<ApiQueueItem>('live_${api.driveOwner}').length, 1);
    expect(next.hasPendingTransfer, true);
  });

  test('durable transfer holds the live source until the second copy verifies',
      () async {
    SharedPreferences.setMockInitialValues({});
    final files = mobile();
    await files.init();
    final (api, queue) = await queueFixture(saved: files);
    await fixtureRx(queue, 17);
    final block = await Directory('${recordingsDir.path}/mirror.next').create();
    await expectLater(
        queue.transferForDisconnect(files, devicePublicKey: 'aa' * 32),
        throwsA(isA<OfflineSaveException>()));
    expect(queue.queueSize, 1);
    expect(files.sessions, isEmpty);
    await block.delete();
    await Hive.close();
    SharedPreferences.setMockInitialValues({});
    final restored = mobile();
    await restored.init();
    expect(restored.sessions, isEmpty);
    final next = ApiQueueService(apiService: api);
    await next.init();
    addTearDown(next.dispose);
    await next.recoverTransfers(restored);
    expect(restored.sessions.single.source!['stage'], 'sealed');
    expect(restored.sessions.single.data['pings'].single['timestamp'], 17);
    expect(Hive.box<ApiQueueItem>('live_${api.driveOwner}').length, 0);
    expect(next.hasPendingTransfer, false);
  });

  test('upgrade reconciles an older transfer before exposing its exact owner',
      () async {
    SharedPreferences.setMockInitialValues({});
    final prior = OfflineSessionService();
    await prior.init();
    final (api, queue) = await queueFixture();
    await fixtureRx(queue, 42);
    queue.beforeTransferAck = () async => throw const OfflineSaveException();
    await expectLater(
        queue.transferForDisconnect(prior, devicePublicKey: 'aa' * 32),
        throwsA(anything));
    final prefs = await SharedPreferences.getInstance();
    final record = jsonDecode(prefs.getStringList('offline_sessions')!.single);
    record.remove('transferOwner');
    await prefs.setStringList('offline_sessions', [jsonEncode(record)]);
    await Hive.close();
    final restored = mobile();
    await restored.init();
    expect(restored.sessions, isEmpty);
    final reloaded = ApiQueueService(apiService: api);
    await reloaded.init();
    addTearDown(reloaded.dispose);
    await reloaded.recoverTransfers(restored);
    final file = restored.sessions.single;
    expect(file.transferId, record['transferId']);
    expect(file.transferOwner, api.driveOwner);
    expect(file.source!['opening']['kind'], 'legacy');
    expect(file.source!['opening']['ver'], 'UNKNOWN');
  });

  test(
      'interrupted live transfer seals under its original owner and saved version',
      () async {
    SharedPreferences.setMockInitialValues({});
    final saved = mobile();
    await saved.init();
    final (api, queue) = await queueFixture(saved: saved);
    final owner = api.driveOwner;
    final key = store.state!.requestKeyAlias;
    await fixtureRx(queue, 42);
    queue.beforeTransferAck = () async => throw const OfflineSaveException();
    await expectLater(
        queue.transferForDisconnect(saved,
            devicePublicKey: 'aa' * 32, appVersion: 'APP-999.9.9'),
        throwsA(anything));
    await Hive.close();
    final recovered = mobile();
    await recovered.init();
    expect(recovered.sessions, isEmpty);
    final old = ApiQueueService(apiService: api);
    await old.init();
    addTearDown(old.dispose);
    await old.recoverTransfers(recovered);
    final file = recovered.sessions.single;
    expect(file.transferOwner, owner);
    expect(file.source!['alias'], key);
    expect(file.source!['stage'], 'sealed');
    expect(file.source!['opening']['ver'], isNot('APP-999.9.9'));
    expect(file.source!['opening']['kind'], 'registered');
    expect(jsonEncode(file.source), isNot(contains(file.transferId!)));
  });

  test(
      'lost same-session batch resumes original bytes and operation after restart',
      () async {
    final sent = <String>[];
    final (api, queue) = await queueFixture(
        observe: (body, id) => sent.add(jsonEncode([id, body])),
        batch: () async {
          if (sent.length == 1) throw TimeoutException('lost');
          return reply({
            'success': true,
            'expires_at': time + 300,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': true,
            'rejected': 0
          });
        });
    await fixtureRx(queue, 10);
    await queue.forceUpload();
    expect(sent, hasLength(1));
    await Hive.close();
    final restored = ApiQueueService(apiService: api);
    await restored.init();
    addTearDown(restored.dispose);
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    await fixtureRx(restored, 11);
    await restored.forceUpload();
    expect(sent.last, sent.first);
    expect(restored.testBox!.values.single.timestamp.millisecondsSinceEpoch,
        11000);
  });

  for (final restart in [false, true]) {
    test(
        'failed tag handoff preserves heard repeaters on same-session rebind restart=$restart',
        () async {
      final (api, queue) = await queueFixture();
      final id = api.sessionId!;
      await api.reserveTag(id, capture);
      final box = queue.testBox!;
      queue.testBox = null;
      const echoes = '00(5.00),004E(5.00),004E91(5.00),002A(null)';
      await expectLater(queue.finishTag(id, 1, echoes), throwsA(anything));
      queue.testBox = box;
      if (restart) await Hive.close();
      final rebound = restart ? ApiQueueService(apiService: api) : queue;
      if (restart) {
        await rebound.init();
        addTearDown(rebound.dispose);
      }
      await api.requestAuth(
          reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
      final recovered = rebound.testBox!.values.single;
      expect(recovered.heardRepeats, echoes);
      expect(recovered.toApiJson()['heard_repeats'], echoes);
      expect((await api.reserveTag(id, capture))?.counter, 2);
    });
  }
  test('parked preflight settled before same-session queue rebind', () async {
    final (api, queue) = await queueFixture();
    final gate = Completer<void>();
    final reserved = Completer<void>();
    final ping = parkedPing(gate);
    addTearDown(ping.dispose);
    ping.getSessionId = () => api.sessionId;
    ping.reserveTag = (id, capture) async {
      final tag = await api.reserveTag(id, capture);
      reserved.complete();
      return tag;
    };
    ping.finishTag = queue.finishTag;
    final send = ping.sendTxPing();
    await reserved.future;
    await Future<void>.delayed(Duration.zero);
    await ping.forceDisableAutoPing().timeout(const Duration(seconds: 2));
    await ping.waitForTxWindow().timeout(const Duration(seconds: 2));
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    gate.complete();
    expect(await send, false);
    expect(queue.queueSize, 0);
    expect((await api.reserveTag(api.sessionId!, capture))?.counter, 2);
  });
  for (final situation in [
    'before acknowledgement',
    'failed save',
    'failed removal'
  ]) {
    test(
        'delayed stationary interrupts transfer $situation and stays discarded on restart',
        () async {
      final response = Completer<http.Response>();
      final posted = Completer<void>();
      // The late refusal answers a frozen batch that is still on the wire
      // while the rest of the queue is being saved.
      final (api, queue) = await queueFixture(batch: () {
        posted.complete();
        return response.future;
      });
      final disk = _DriveDisk();
      Future<OfflineSessionService> reopen() async {
        SharedPreferences.setMockInitialValues({});
        SharedPreferencesStorePlatform.instance = disk;
        final dest = OfflineSessionService();
        await dest.init();
        return dest;
      }

      final dest = await reopen();
      await dest.saveSession([
        {'type': 'RX', 'timestamp': 0}
      ], devicePublicKey: 'aa' * 32);
      final kept = dest.sessions.single.filename;
      final owner = api.driveOwner!;
      await fixtureRx(queue, 1);
      final upload = queue.forceUpload();
      await posted.future;
      await fixtureRx(queue, 2);
      final parked = Completer<void>();
      final resume = Completer<void>();
      final terminal = Completer<void>();
      queue.stopTerminalWriters = () async {
        terminal.complete();
      };
      queue.beforeTransferAck = () async {
        parked.complete();
        await resume.future;
      };
      disk.refuse = situation == 'failed save';
      final transfer = queue
          .transferForDisconnect(dest, devicePublicKey: 'aa' * 32)
          .then((_) => true, onError: (_) => false);
      if (disk.refuse) {
        expect(await transfer, false);
      } else {
        await parked.future;
      }
      var leaked = false;
      dest.onSessionsUpdated = (sessions) {
        if (sessions.any((s) => s.filename != kept)) leaked = true;
      };
      disk.refuse = situation != 'before acknowledgement';
      response.complete(reply({
        'success': false,
        'reason': 'session_revoked',
        'sub_reason': 'stationary'
      }, 401));
      await terminal.future.timeout(const Duration(seconds: 2));
      resume.complete();
      await upload.timeout(const Duration(seconds: 2));
      await transfer;
      expect(leaked, false);
      disk.refuse = false;
      await Hive.close();
      final restarted = await reopen();
      // Nothing denied can be selected in the gap before recovery starts.
      expect(restarted.sessions.map((s) => s.filename), [kept]);
      final recovered = ApiQueueService(apiService: api);
      await recovered.init();
      addTearDown(recovered.dispose);
      await recovered.recoverTransfers(restarted);
      expect(restarted.sessions.map((s) => s.filename), [kept]);
      final source =
          await Hive.openBox<ApiQueueItem>('live_$owner', crashRecovery: false);
      expect(source.isEmpty, true);
      expect(recovered.hasPendingTransfer, false);
      // The batch that was refused is not kept for a later answer either.
      expect(recovered.heldRecordCount, 0);
      expect((await Hive.openBox<String>('drive_ended_v1')).isEmpty, true);
    });
  }
  test('a transient tag handoff failure can retry without rebind', () async {
    final (api, queue) = await queueFixture();
    final id = api.sessionId!;
    await api.reserveTag(id, capture);
    final box = queue.testBox!;
    queue.testBox = null;
    await expectLater(queue.finishTag(id, 1, 'FF(7.25)'), throwsA(anything));
    queue.testBox = box;
    expect((await api.reserveTag(id, capture))?.counter, 2);
    expect(box.values.single.heardRepeats, 'FF(7.25)');
  });
  test('partial wire rejection never credits or forwards the rejected TX',
      () async {
    final (api, queue) = await queueFixture(rejected: 1);
    var credited = 0;
    final sent = <String>[];
    queue.onUploadSuccess = (count, items) {
      credited += count;
      sent.addAll(items.map((i) => i.type));
    };
    final id = api.sessionId!;
    await api.reserveTag(id, capture);
    await queue.finishTag(id, 1, 'None');
    await fixtureRx(queue, 2);
    await queue.forceUpload();
    expect(queue.queueSize, 0);
    expect(credited, 1);
    expect(sent, ['RX']);
  });
  test(
      'unreadable signed disconnect cannot report a successful empty transfer or clear',
      () async {
    final (_, queue) = await queueFixture();
    await fixtureRx(queue, 2);
    await queue.testBox!.close();
    await expectLater(queue.disconnectSnapshot(), throwsA(anything));
    await expectLater(queue.clear(), throwsA(anything));
  });
  test('a lost group release returning the same origin preserves tagged rows',
      () async {
    final (api, queue) = await queueFixture(releaseLost: true);
    final id = api.sessionId!;
    await api.reserveTag(id, capture);
    await queue.finishTag(id, 1, 'None');
    await api.requestAuth(
        reason: 'disconnect', publicKey: 'aa' * 32, keepPolicy: true);
    await api.requestAuth(
        reason: 'connect',
        publicKey: 'aa' * 32,
        iataCode: 'YYY',
        lat: 0,
        lon: 0);
    expect(api.sessionOrigin, 'ZZZ');
    expect(api.sessionId, id);
    expect(queue.testBox!.values.single.wireTag, token(1));
    expect((await api.reserveTag(id, capture))?.counter, 2);
  });
  test(
      'failed recovery configuration stays fenced across heartbeat until a new configured admission',
      () async {
    final (api, _) = await queueFixture();
    Future<void> admit() async {
      await api.requestAuth(
          reason: 'connect',
          publicKey: 'aa' * 32,
          lat: 0,
          lon: 0,
          configureBeforeTransmit: true);
    }

    await admit();
    final old = api.driveGeneration;
    api.pauseTransmissions();
    await api.sendHeartbeat(lat: 0, lon: 0);
    expect(api.listeningOnly, true);
    await admit();
    expect(api.confirmConfiguration(old), false);
    expect(api.listeningOnly, true);
    expect(api.confirmConfiguration(api.driveGeneration), true);
    expect(api.listeningOnly, false);
  });
  test('a validation crossing stationary Stop cannot become a later RX',
      () async {
    var observations = 0;
    final logger = RxLogger(
        onRxEntry: (_) async {
          observations++;
        },
        getGpsLocation: () =>
            (lat: 0.0, lon: 0.0, altitude: const FixAltitude.unknown()));
    logger.startWardriving();
    final interrupted = logger.handlePacket(syntheticPacket(), _AcceptPacket());
    await logger.stopWardriving(trigger: 'stationary');
    logger.startWardriving();
    expect(await interrupted, false);
    await logger.stopWardriving();
    expect(observations, 0);
  });
  test(
      'stationary stop fences logger flush and discards only the terminal queue',
      () async {
    final (api, queue) = await queueFixture();
    await fixtureRx(queue, 3);
    final logger = RxLogger(
        onRxEntry: (_) async => fixtureRx(queue, 5),
        getGpsLocation: () =>
            (lat: 0.0, lon: 0.0, altitude: const FixAltitude.unknown()));
    logger.startWardriving();
    expect(await logger.handlePacket(syntheticPacket(), _AcceptPacket()), true);
    queue.stopTerminalWriters =
        () => logger.stopWardriving(trigger: 'stationary');
    await queue.discardStationary(api.driveOwner!, api.sessionId!);
    expect(logger.isWardriving, false);
    await fixtureRx(queue, 6);
    expect(queue.queueSize, 0);
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    await fixtureRx(queue, 7);
    await queue.discardStationary('other', api.sessionId!);
    expect(queue.queueSize, 1);
  });
  for (final restart in [false, true]) {
    test(
        'signed transfer excludes automatic retries, exact acknowledgement, restart=$restart',
        () async {
      final (api, queue) = await queueFixture();
      final disk = _DriveDisk();
      Future<OfflineSessionService> reopen() async {
        SharedPreferences.setMockInitialValues({});
        SharedPreferencesStorePlatform.instance = disk;
        final service = OfflineSessionService();
        await service.init();
        return service;
      }

      final service = await reopen();
      await fixtureRx(queue, 1);
      var credits = 0;
      queue.onUploadSuccess = (n, items) {
        credits += n;
      };
      disk.refuse = !restart;
      if (restart) {
        queue.beforeTransferAck =
            () async => throw StateError('interrupted after save');
      }
      await expectLater(
          queue.transferForDisconnect(service, devicePublicKey: 'aa' * 32),
          throwsA(anything));
      expect(queue.hasPendingTransfer, true);
      expect(service.sessions, isEmpty);
      await queue.forceUpload();
      expect(credits, 0);
      await fixtureRx(queue, 2);
      disk.refuse = false;
      queue.beforeTransferAck = null;
      if (restart) await Hive.close();
      final destination = restart ? await reopen() : service;
      if (restart) {
        final reopened = ApiQueueService(apiService: api);
        await reopened.init();
        addTearDown(reopened.dispose);
        await reopened.recoverTransfers(destination);
      } else {
        await queue.recoverTransfers(destination);
      }
      expect(destination.sessionCount, 1);
      expect(destination.sessions.single.pingCount, 1);
      final source = Hive.box<ApiQueueItem>('live_${api.driveOwner}');
      expect(source.values.single.timestamp.millisecondsSinceEpoch, 2000);
      expect(destination.sessions.single.data.containsKey('transferId'), false);
      final confirmed = await reopen();
      expect(confirmed.sessionCount, 0);
      final afterRestart = ApiQueueService(apiService: api);
      await afterRestart.init();
      addTearDown(afterRestart.dispose);
      await afterRestart.recoverTransfers(confirmed);
      expect(confirmed.sessionCount, 1);
      expect(api.hasSession, true);
    });
  }
  test('restart recovers the committed TX, only for this radio and session',
      () async {
    final dir = await Directory.systemTemp.createTemp('drive-journal-');
    Hive.init(dir.path);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    var id = 'ZZZ-20261217-0001';
    var resumed = false;
    final posts = <List>[];
    final gateway =
        MappingAuthorization(() => coordinator, send: (_, leg, body, op) async {
      if (leg == 'wardrive') {
        posts.add(body['data']);
      }
      return http.Response(
          jsonEncode({
            'success': true,
            if (leg == 'wardrive') 'rejected': 0,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': true,
            'expires_at': time + 300,
            if (leg == 'auth') ...{
              'session_id': id,
              'zone': {'code': 'ZZZ'},
              'rx_allowed': true,
              if (!resumed)
                ...block(1)
              else ...{'resume_counter': 0, 'issued_through': 64},
            }
          }),
          200,
          headers: {
            'date': HttpDate.format(
                DateTime.fromMillisecondsSinceEpoch(time * 1000, isUtc: true))
          });
    });
    Future<(ApiService, ApiQueueService)> open(String key) async {
      final api = _MappingApi(installation: gateway, elapsed: () => 1000);
      final queue = ApiQueueService(apiService: api);
      await queue.init();
      await api.requestAuth(reason: 'connect', publicKey: key, lat: 0, lon: 0);
      expect(api.sessionId, id);
      return (api, queue);
    }

    final a = 'a' * 64, b = 'a' * 63 + 'b';
    var (api, queue) = await open(a);
    expect((await api.reserveTag(id, capture))?.counter, 1);
    expect(api.reservations.pending?.wireTag, token(1));
    await queue.forceUpload();
    expect(posts, isEmpty, reason: 'window not complete');
    api.dispose();
    queue.dispose();
    await Hive.close();
    Hive.init(dir.path);
    resumed = true;
    (api, queue) = await open(b);
    expect(queue.queueSize, 0);
    expect(api.pingCounter, 64,
        reason: 'lost consumption state skips all supply');
    api.dispose();
    queue.dispose();
    (api, queue) = await open(a);
    expect(api.pingCounter, 1);
    expect(queue.queueSize, 1);
    await queue.forceUpload();
    expect(posts.single.single['wire_tag'], token(1));
    expect(posts.single.single['ping_counter'], 1);
    expect((await api.reserveTag(id, capture))?.counter, 2);
    await queue.finishTag(id, 2, 'FF(5.25)');
    expect(queue.testBox!.values.single.heardRepeats, 'FF(5.25)');
    await queue.enqueueRx(
        latitude: 0,
        longitude: 0,
        heardRepeats: 'FF(5.25)',
        timestamp: 2,
        repeaterId: 'FF',
        externalAntenna: false);
    id = 'ZZZ-20261217-0002';
    resumed = false;
    time += 1;
    await api.requestAuth(reason: 'connect', publicKey: a, lat: 0, lon: 0);
    expect(api.sessionId, id);
    await queue.flushQueue();
    expect(posts.last.single['type'], 'RX');
    expect(posts.last.single.containsKey('wire_tag'), false);
    api.dispose();
    queue.dispose();
  });

  test(
      'Discovery and Trace use RX while flood modes require a slot and Flood',
      () async {
    var ms = 0;
    var rx = true;
    var flood = false;
    var disabled = false;
    final radio = 'fe' * 32;
    final gateway =
        MappingAuthorization(() => coordinator, send: (_, leg, body, op) async {
      if (leg == 'auth') {
        expect(body.containsKey('flood_slot'), false);
        expect(body['ping_transport'], 'grp_data_v1');
        expect(body['tag_format'], 'compact');
        expect(body.containsKey('rx_only'), false);
      }
      final now = time + ms ~/ 1000;
      return http.Response(
          jsonEncode({
            'success': true,
            'session_id': 'ZZZ-20261217-0003',
            'zone': {'code': 'ZZZ'},
            'rx_allowed': rx,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': flood,
            // An obsolete exemption must never authorize a send.
            'manual_allowed': true,
            'flood_disabled': disabled,
            'expires_at': now + 300,
            if (flood && leg == 'auth') ...block(1),
            if (body['action'] == 'refill') ...block(65),
          }),
          200,
          headers: {
            'date': HttpDate.format(
                DateTime.fromMillisecondsSinceEpoch(now * 1000, isUtc: true))
          });
    });
    final api = _MappingApi(
        installation: gateway,
        elapsed: () => ms,
        reservations:
            TagReservations(load: (_) async => null, save: (_, __) async {}));
    addTearDown(api.dispose);
    Future<void> admit() async {
      await api.requestAuth(
          reason: 'connect', publicKey: radio, lat: 0, lon: 0);
    }

    await admit();
    expect(api.listeningOnly, false);
    expect(api.permit(radio).allowed(), false);
    final id = api.sessionId!;
    expect(api.permit(radio, action: RadioAction.manualFlood).allowed(), false);
    expect(api.tagsAvailable, false);
    expect(await api.reserveTag(id, capture), isNull);
    final direct = api.permit(radio, action: RadioAction.direct);
    expect(direct.allowed(), true);
    expect(api.permit('ff' * 32, action: RadioAction.direct).allowed(), false);
    await api.sendHeartbeat(lat: 0, lon: 0);
    expect(direct.allowed(), true, reason: 'same-second direct heartbeat');
    // A region can turn off Flood while retaining configured slots.
    flood = true;
    disabled = true;
    await admit();
    expect(api.txAllowed, true);
    expect(api.permit(radio, action: RadioAction.manualFlood).allowed(), false);
    expect(api.permit(radio, action: RadioAction.autoFlood).allowed(), false);
    expect(api.permit(radio, action: RadioAction.direct).allowed(), true);
    disabled = false;
    await admit();
    final tap = api.permit(radio, action: RadioAction.manualFlood);
    expect(tap.allowed(), true);
    expect(api.tagsAvailable, true);
    for (var i = 1; i <= 56; i++) {
      expect((await api.reserveTag(id, capture))?.counter, i);
      await api.reservations.finish(id, i, (_, __) async {});
    }
    await api.fallbackRefill();
    expect(api.reservations.issued, 128);
    expect(api.txAllowed, true);
    expect(tap.allowed(), true);
    expect(api.permit(radio).allowed(), true);
    expect(direct.allowed(), false);
    flood = false;
    await admit();
    expect(tap.allowed(), false);
    expect(api.permit(radio).allowed(), false);
    expect(await api.reserveTag(id, capture), isNull);
    api.currentAutoMode = () => 'hybrid';
    expect(api.listeningOnly, true,
        reason: 'a running flood mode lost its slot');
    expect(api.canResumeDiscovery, true,
        reason: 'a group handoff can switch the blocked mode to Discovery');
    expect(api.permit(radio).allowed(), false);
    api.currentAutoMode = () => 'discovery';
    expect(api.listeningOnly, false);
    expect(api.permit(radio, action: RadioAction.direct).allowed(), true);
    api.currentAutoMode = () => 'trace';
    expect(api.listeningOnly, false);
    final trace = api.permit(radio, action: RadioAction.direct);
    expect(trace.allowed(), true);
    ms = 300000;
    expect(trace.allowed(), false);
    expect(api.canResumeDiscovery, false, reason: 'expired drive');
    expect(api.listeningOnly, true);

    // A slot alone cannot authorize Discovery or Trace.
    rx = false;
    flood = true;
    await admit();
    expect(api.txAllowed, true);
    expect(api.canResumeDiscovery, false);
    expect(api.permit(radio, action: RadioAction.direct).allowed(), false);
  });

  test('a fresh server ID replaces the radio format without changing Flood',
      () async {
    const id = 'ZZZ-20261217-0004';
    final radio = 'ef' * 32;
    var ms = 0;
    Object? appId = 0x01D0;
    var replay = false;
    final api = _MappingApi(
        installation: MappingAuthorization(() => coordinator,
            send: (_, leg, body, __) async {
          final now = time + ms ~/ 1000;
          return http.Response(
              jsonEncode({
                'success': true,
                'session_id': id,
                'zone': {'code': 'ZZZ'},
                'rx_allowed': true,
                'tx_allowed': true,
                if (appId != null) 'grp_data_app_id': appId,
                if (replay) 'replayed': true,
                'expires_at': now + 300,
                if (leg == 'auth') ...block(1),
              }),
              200,
              headers: {
                'date': HttpDate.format(DateTime.fromMillisecondsSinceEpoch(
                    now * 1000,
                    isUtc: true))
              });
        }),
        elapsed: () => ms,
        reservations:
            TagReservations(load: (_) async => null, save: (_, __) async {}));
    addTearDown(api.dispose);
    addTearDown(ServerConfig.resetForTest);
    Future<void> admit() async {
      ms += 1000;
      await api.requestAuth(
          reason: 'connect', publicKey: radio, lat: 0, lon: 0);
    }

    Future<void> refresh() async {
      ms += 1000;
      await api.sendHeartbeat(lat: 0, lon: 0);
    }

    await admit();
    expect(api.mappingCodec?.appId, 0x01D0);
    final pending = api.permit(radio);
    final direct = api.permit(radio, action: RadioAction.direct);
    expect(pending.allowed(), true);
    appId = 0x0123;
    replay = true;
    await refresh();
    expect(pending.allowed(), true);
    expect(api.mappingCodec?.appId, 0x01D0);
    replay = false;
    await refresh();
    expect(pending.allowed(), false);
    expect(direct.allowed(), true);
    expect(api.mappingCodec?.appId, 0x0123);
    expect(api.permit(radio).allowed(), true);
    appId = 0xff4d;
    await refresh();
    expect(api.mappingCodec, isNull);
    expect(api.permit(radio).allowed(), false);
    appId = null;
    await admit();
    expect(api.txAllowed, false);
    appId = 0x0200;
    await admit();
    expect(api.mappingCodec?.appId, 0x0200);
    final last = api.permit(radio);
    expect(last.allowed(), true);
    expect(ServerConfig.isDev, true);
    invalidateServerRevision();
    expect(last.allowed(), false);
    expect(api.receiveCodec, isNull);
    expect(api.mappingCodec, isNull);
    ServerConfig.useDev();
    expect(api.mappingCodec, isNull);
  });

  test('live admission needs no mapping preflight or extra permission flag',
      () async {
    final radio = 'fe' * 32;
    final bodies = <Map>[];
    final api = ApiService(
        mappingCapable: () => false,
        client: MockClient((request) async {
          bodies.add(jsonDecode(request.body) as Map);
          return reply({
            'success': true,
            'session_id': 'ZZZ-20261217-0003',
            'grp_data_app_id': 0x01D0,
            'tx_allowed': false,
            'rx_allowed': true,
          });
        }));
    addTearDown(api.dispose);
    addTearDown(ServerConfig.resetForTest);
    Future<void> connect() async {
      await api.requestAuth(
          reason: 'connect',
          publicKey: radio,
          lat: 0,
          lon: 0,
          accuracyMeters: 1);
    }

    await connect();
    expect(bodies.single['ping_transport'], 'grp_data_v1');
    expect(bodies.single['rx_only'], true);
    expect(bodies.single.containsKey('tag_format'), false);
    expect(api.txAllowed, false);
    expect(api.receiveCodec?.appId, 0x01D0);
    await api.requestAuth(reason: 'disconnect', publicKey: radio);
    expect(api.mappingCodec, isNull);
    expect(api.receiveCodec?.appId, 0x01D0);
    await api.requestAuth(
        reason: 'register',
        contactUri: 'fixture',
        offlineMode: true,
        skipSessionStore: true,
        lat: 0,
        lon: 0);
    for (final body in bodies.skip(1)) {
      expect(body.keys, isNot(contains('ping_transport')));
      expect(body.keys, isNot(contains('rx_only')));
      expect(body.keys, isNot(contains('tag_format')));
    }
    expect(bodies.length, 3);
  });

  test(
      'a TX denial invalidates grants until admission while direct RX survives',
      () async {
    final radio = 'fe' * 32;
    var capable = false;
    var ms = 0;
    var replay = false;
    bool? slot = false;
    var sent = 0;
    Map? record;
    final api = _MappingApi(
        installation: MappingAuthorization(() => coordinator,
            send: (_, leg, body, __) async {
          sent++;
          if (leg == 'auth') {
            expect(body['ping_transport'], 'grp_data_v1');
            expect(body['tag_format'], 'compact');
            expect(body['rx_only'], capable ? isNull : isTrue);
          }
          final now = time + ms ~/ 1000;
          return http.Response(
              jsonEncode({
                'success': true,
                'session_id': 'ZZZ-20261217-0003',
                'zone': {'code': 'ZZZ'},
                'rx_allowed': true,
                if (replay) 'replayed': true,
                'grp_data_app_id': 0x01D0,
                if (slot != null) 'tx_allowed': slot,
                'expires_at': now + 300,
                if (leg == 'auth' && capable) ...block(1),
              }),
              200,
              headers: {
                'date': HttpDate.format(DateTime.fromMillisecondsSinceEpoch(
                    now * 1000,
                    isUtc: true))
              });
        }),
        capable: () => capable,
        elapsed: () => ms,
        reservations: TagReservations(
            load: (_) async => record,
            save: (_, value) async {
              record = value;
            }));
    addTearDown(api.dispose);
    Future<void> admit() async {
      ms += 1000;
      await api.requestAuth(
          reason: 'connect', publicKey: radio, lat: 0, lon: 0);
    }

    Future<void> refresh() async {
      ms += 1000;
      await api.sendHeartbeat(lat: 0, lon: 0);
    }

    await admit();
    expect(api.permit(radio, action: RadioAction.direct).allowed(), true);
    expect(api.permit(radio).allowed(), false);
    await api.fallbackRefill();
    expect(sent, 1);
    capable = true;
    slot = true;
    await admit();
    final held = api.permit(radio);
    expect(held.allowed(), true);
    replay = true;
    await refresh();
    expect(api.permit(radio).until, held.until);
    replay = false;
    slot = false;
    await refresh();
    expect(held.allowed(), false);
    expect(api.rxAllowed, true);
    expect(api.permit(radio, action: RadioAction.direct).allowed(), true);
    slot = true;
    await refresh();
    expect(api.permit(radio).allowed(), false);
    expect(await api.reserveTag(api.sessionId!, capture), isNull);
    await admit();
    expect(api.permit(radio).allowed(), true);
    for (int i = 1; i <= 56; i++) {
      expect((await api.reserveTag(api.sessionId!, capture))?.counter, i);
      await api.reservations.finish(api.sessionId!, i, null);
    }
    slot = null;
    await api.fallbackRefill();
    expect(api.permit(radio).allowed(), false);
    expect(api.rxAllowed, true);
    final count = sent;
    await api.fallbackRefill();
    expect(sent, count);
  });

  test('a delayed standalone withdrawal overrides an overtaking batch grant',
      () async {
    const id = 'ZZZ-20261217-0004';
    final radio = 'ef' * 32;
    final refillSent = Completer<void>();
    final refillReply = Completer<http.Response>();
    final heartbeatSent = Completer<void>();
    final heartbeatReply = Completer<http.Response>();
    var ms = 0;
    http.Response response(int seconds,
        {bool allowed = true, bool admission = false}) {
      final now = time + seconds;
      return http.Response(
          jsonEncode({
            'success': true,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': allowed,
            'expires_at': now + 300,
            if (admission) ...{
              'session_id': id,
              'zone': {'code': 'ZZZ'},
              'rx_allowed': true,
              ...block(1),
            },
          }),
          200,
          headers: {
            'date': HttpDate.format(
                DateTime.fromMillisecondsSinceEpoch(now * 1000, isUtc: true)),
          });
    }

    final gateway = MappingAuthorization(() => coordinator,
        send: (_, route, body, __) async {
      if (route == 'auth') return response(0, admission: true);
      if (body['action'] == 'refill') {
        refillSent.complete();
        return refillReply.future;
      }
      if (body['action'] == 'heartbeat') {
        heartbeatSent.complete();
        return heartbeatReply.future;
      }
      expect(body['action'], 'batch');
      return response(3);
    });
    final api = _MappingApi(
        installation: gateway,
        elapsed: () => ms,
        reservations:
            TagReservations(load: (_) async => null, save: (_, __) async {}));
    addTearDown(api.dispose);
    await api.requestAuth(reason: 'connect', publicKey: radio, lat: 0, lon: 0);
    for (var i = 1; i <= 56; i++) {
      expect((await api.reserveTag(id, capture))?.counter, i);
      await api.reservations.finish(id, i, null);
    }
    ms = 1000;
    final refill = api.fallbackRefill();
    await refillSent.future;
    ms = 2000;
    final heartbeat = api.sendHeartbeat(lat: 0, lon: 0);
    await heartbeatSent.future;
    ms = 3000;
    await api.uploadBatch([
      {'type': 'RX'}
    ]);
    final held = api.permit(radio);
    expect(held.allowed(), true);
    expect(api.sessionExpiresAt, time + 303);

    ms = 4000;
    refillReply.complete(response(4, allowed: false));
    await refill;
    expect(held.allowed(), false);
    expect(api.txAllowed, false);
    expect(api.permit(radio, action: RadioAction.direct).allowed(), true);

    // The denial must not roll back the last applied sequence. A delayed
    // older heartbeat cannot extend the deadline for direct actions.
    ms = 5000;
    heartbeatReply.complete(response(5));
    await heartbeat;
    expect(api.sessionExpiresAt, time + 303);
    expect(api.permit(radio).allowed(), false);
    expect(await api.reserveTag(id, capture), isNull);
  });

  test('late heartbeat cannot revive an expired or replaced grant', () async {
    var ms = 0;
    final pending = Completer<http.Response>();
    final sent = Completer<void>();
    const id = 'ZZZ-20261217-0003';
    http.Response accepted(bool tx, int now) => http.Response(
            jsonEncode({
              'success': true,
              'grp_data_app_id': 0x01D0,
              'tx_allowed': tx,
              'rx_allowed': true,
              'expires_at': now + 300,
              'session_id': id,
              'zone': {'code': 'ZZZ'},
              if (tx) ...block(1),
            }),
            200,
            headers: {
              'date': HttpDate.format(
                  DateTime.fromMillisecondsSinceEpoch(now * 1000, isUtc: true))
            });
    final gateway =
        MappingAuthorization(() => coordinator, send: (_, leg, body, op) async {
      if (leg == 'auth') return accepted(true, time);
      if (body['heartbeat'] == true) {
        sent.complete();
        return pending.future;
      }
      return accepted(false, time + 60);
    });
    final api = _MappingApi(
        installation: gateway,
        elapsed: () => ms,
        reservations:
            TagReservations(load: (_) async => null, save: (_, __) async {}));
    addTearDown(api.dispose);
    await api.requestAuth(
        reason: 'connect', publicKey: 'fe' * 32, lat: 0, lon: 0);
    final original = api.permit('fe' * 32);
    expect(original.allowed(), true);
    expect(api.permit('ff' * 32).allowed(), false);
    ms = 2000;
    final heartbeat = api.sendHeartbeat(lat: 0, lon: 0);
    await sent.future;
    ms = 60000;
    await api.uploadBatch([
      {'type': 'RX'}
    ]);
    expect(api.txAllowed, false);
    expect(api.canResumeDiscovery, true);
    pending.complete(accepted(true, time + 62));
    await heartbeat;
    expect(api.sessionExpiresAt, time + 360);
    expect(api.txAllowed, false);
    expect(api.permit('fe' * 32).allowed(), false);
    expect(api.permit('fe' * 32, action: RadioAction.direct).allowed(), true);
    expect(original.allowed(), false);
    await expectLater(
        api.requestAuth(
            reason: 'connect', publicKey: 'ff' * 32, lat: 0, lon: 0),
        failed);
  });

  test(
      'late commands cannot borrow a later deadline and 30min waits for admission',
      () async {
    var ms = 0;
    var posts = 0;
    var recovered = 0;
    final gateway = MappingAuthorization(() => coordinator,
        send: (_, route, body, op) async {
      if (route == 'wardrive') posts++;
      final now = time + ms ~/ 1000;
      return http.Response(
          jsonEncode({
            'success': true,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': true,
            'rx_allowed': true,
            'expires_at': now + 300,
            if (route == 'auth') ...{
              'session_id': 'ZZZ-20261217-0001',
              'zone': {'code': 'ZZZ'},
              ...block(1)
            }
          }),
          200,
          headers: {
            'date': HttpDate.format(
                DateTime.fromMillisecondsSinceEpoch(now * 1000, isUtc: true))
          });
    });
    final api = _MappingApi(
        installation: gateway,
        elapsed: () => ms,
        reservations:
            TagReservations(load: (_) async => null, save: (_, __) async {}));
    addTearDown(api.dispose);
    api.onSessionExpiredRecovery = () async {
      recovered++;
      return SessionRecoveryResult.failed;
    };
    final radio = 'ae' * 32;
    await api.requestAuth(reason: 'connect', publicKey: radio, lat: 0, lon: 0);
    final command = api.permit(radio);
    ms = 200000;
    await api.sendHeartbeat(lat: 0, lon: 0);
    ms = 300000;
    expect(api.permit(radio).allowed(), true);
    expect(command.allowed(), false);
    ms = 2000000;
    api.onWake();
    expect(
        await api.uploadBatch([
          {'type': 'RX'}
        ]),
        UploadResult.held);
    expect(posts, 1);
    expect(recovered, 1);
    expect(api.listeningOnly, true);
  });

  test('replies dated a second before the grant keep the drive transmitting',
      () async {
    var ms = 0;
    var lag = 1;
    final routes = <String>[];
    final gateway = MappingAuthorization(() => coordinator,
        send: (_, route, body, op) async {
      routes.add(route == 'auth' ? route : '${body['action']}');
      final now = time + ms ~/ 1000;
      return http.Response(
          jsonEncode({
            'success': true,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': true,
            'rx_allowed': true,
            'expires_at': now + 300,
            if (route == 'auth') ...{
              'session_id': 'ZZZ-20261217-0001',
              'zone': {'code': 'ZZZ'},
              ...block(1)
            }
          }),
          200,
          headers: {
            // Stamped when the request arrived, before the grant was made.
            'date': HttpDate.format(DateTime.fromMillisecondsSinceEpoch(
                (now - lag) * 1000,
                isUtc: true))
          });
    });
    final api = _MappingApi(
        installation: gateway,
        elapsed: () => ms,
        reservations:
            TagReservations(load: (_) async => null, save: (_, __) async {}));
    addTearDown(api.dispose);
    final radio = 'ae' * 32;
    await api.requestAuth(reason: 'connect', publicKey: radio, lat: 0, lon: 0);
    expect(api.listeningOnly, false, reason: 'admission');
    expect(api.sessionExpiresAt, time + 300);
    expect(api.permit(radio).until, 299001);
    ms = 100000;
    await api.sendHeartbeat(lat: 0, lon: 0);
    expect(api.listeningOnly, false, reason: 'heartbeat');
    expect(api.sessionExpiresAt, time + 400);
    expect(api.permit(radio).until, 399001);
    ms = 200000;
    expect(
        await api.uploadBatch([
          {'type': 'RX'}
        ]),
        UploadResult.success);
    expect(api.listeningOnly, false, reason: 'batch');
    expect(api.sessionExpiresAt, time + 500);
    final command = api.permit(radio);
    expect(command.until, 499001);
    expect(routes, ['auth', 'heartbeat', 'batch']);

    // More boundaries than the round trip can hold is not a Server grant.
    ms = 300000;
    lag = 2;
    await api.sendHeartbeat(lat: 0, lon: 0);
    expect(api.sessionExpiresAt, time + 500);
    expect(api.permit(radio).until, 499001);
    ms = 499000;
    expect(command.allowed(), true);
    ms = 499001;
    expect(command.allowed(), false);
  });

  String dated(int seconds) => HttpDate.format(
      DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true));
  const clockText = "Check the phone's date and time";

  test('second radio registration errors leave the installation usable',
      () async {
    final grant = await require();
    var detail = 'invalid_advert';
    var requests = 0;
    final api = _SyntheticApi(MappingAuthorization(() => coordinator,
        send: (used, route, body, _) async {
      requests++;
      expect(used, same(grant));
      expect(route, 'auth');
      if (body['reason'] == 'connect') {
        if (body['public_key'] == 'bb' * 32) {
          return http.Response(
              '{"success":false,"reason":"unknown_device"}', 403);
        }
        return reply({
          'success': true,
          'session_id': 'ZZZ-20261217-0001',
          'rx_allowed': true,
          'tx_allowed': false,
          'grp_data_app_id': 0x01D0,
          'expires_at': time + 300,
          'zone': {'code': 'ZZZ'}
        });
      }
      expect(body['reason'], 'register');
      expect(body.containsKey('public_key'), false);
      return http.Response(
          jsonEncode({
            'success': false,
            'reason': 'registration_failed',
            'sub_reason': detail,
            'message': 'Do not display raw server text',
          }),
          400);
    }));
    addTearDown(api.dispose);
    Future<Map<String, dynamic>?> register(String? region) => api.requestAuth(
        reason: 'register',
        contactUri: 'fixture',
        publicKey: 'bb' * 32,
        iataCode: region,
        lat: 0,
        lon: 0);
    expect((await register(null))?['reason'], 'registration_failed');
    expect(requests, 0);
    expect(
        (await api.requestAuth(
            reason: 'connect',
            publicKey: 'bb' * 32,
            lat: 0,
            lon: 0))?['reason'],
        'unknown_device');
    for (final entry in {
      'invalid_advert': 'radio’s contact',
      'invalid_name': 'radio’s name',
      'radio_clock': 'radio’s clock',
      'region_mismatch': 'GPS',
      'other': 'MeshCore',
    }.entries) {
      detail = entry.key;
      final result = await register('ZZZ');
      expect(result?['message'], contains(entry.value));
      expect(api.hasSession, false);
      expect(coordinator.status, isNull);
      expect(coordinator.hasMappingGrant, true);
    }
    expect(
        (await api.requestAuth(
            reason: 'connect',
            publicKey: 'aa' * 32,
            lat: 0,
            lon: 0))?['success'],
        true);
    expect(api.hasSession, true);
  });

  test('a real installation refusal while registering still stops admission',
      () async {
    final api = _SyntheticApi(MappingAuthorization(() => coordinator,
        send: (_, __, ___, ____) async =>
            http.Response('{"success":false,"reason":"proof_invalid"}', 403)));
    addTearDown(api.dispose);
    await expectLater(
        api.requestAuth(
            reason: 'register',
            publicKey: 'bb' * 32,
            contactUri: 'fixture',
            iataCode: 'ZZZ',
            lat: 0,
            lon: 0),
        failed);
    expect(coordinator.status, AuthStatus.proofInvalid);
    expect(coordinator.hasMappingGrant, false);
  });

  test('only a reply dated outside the proof window shows a wrong clock', () {
    expect(clockOutsideProofWindow(dated(1061), 1000), true);
    expect(clockOutsideProofWindow(dated(939), 1000), true);
    expect(clockOutsideProofWindow(dated(1060), 1000), false);
    expect(clockOutsideProofWindow(dated(940), 1000), false);
    expect(clockOutsideProofWindow(dated(1000), 1000), false);
    expect(clockOutsideProofWindow(null, 1000), false);
    expect(clockOutsideProofWindow('yesterday', 1000), false);
    expect(verificationMessage(AuthStatus.proofInvalid, clockOff: true),
        contains(clockText));
    expect(verificationMessage(AuthStatus.proofInvalid),
        isNot(contains(clockText)));
    // The clock explains an invalid proof and nothing else.
    for (final status in AuthStatus.values) {
      if (status == AuthStatus.proofInvalid) continue;
      expect(verificationMessage(status, clockOff: true),
          verificationMessage(status));
    }
  });

  for (final (name, offset, clock) in [
    ('61 s ahead of the phone', 61, true),
    ('61 s behind the phone', -61, true),
    ('60 s ahead of the phone', 60, false),
    ('60 s behind the phone', -60, false),
    ('without a date', null, false),
  ]) {
    test('a refused proof dated $name: wrong clock is $clock', () async {
      var refuse = true;
      final api = _MappingApi(
          installation: MappingAuthorization(() => coordinator,
              send: (_, route, body, op) async => refuse
                  ? http.Response(
                      jsonEncode({'success': false, 'reason': 'proof_invalid'}),
                      403,
                      headers: {
                          if (offset != null) 'date': dated(time + offset)
                        })
                  : reply({
                      'success': true,
                      'session_id': 'ZZZ-20261217-0001',
                      'rx_allowed': true,
                      'grp_data_app_id': 0x01D0,
                      'tx_allowed': false,
                      'expires_at': time + 300,
                      'zone': {'code': 'ZZZ'}
                    })),
          reservations:
              TagReservations(load: (_) async => null, save: (_, __) async {}));
      addTearDown(api.dispose);
      Future<Map<String, dynamic>?> connect() => api.requestAuth(
          reason: 'connect', publicKey: 'ae' * 32, lat: 0, lon: 0);
      await expectLater(connect(), failed);
      expect(coordinator.status, AuthStatus.proofInvalid);
      expect(coordinator.clockOff, clock);
      final text = verificationMessage(coordinator.status!,
          clockOff: coordinator.clockOff);
      expect(text.contains(clockText), clock);
      // A later request under the hold says the same.
      await expectLater(connect(), failed);
      expect(coordinator.clockOff, clock);
      // Once the phone verifies again nothing blames the clock, and a later
      // refusal without that evidence does not inherit it.
      refuse = false;
      await coordinator.verifyAgain();
      expect(coordinator.status, isNull);
      expect(coordinator.clockOff, false);
      await coordinator.handleStatus(AuthStatus.proofInvalid);
      expect(coordinator.status, AuthStatus.proofInvalid);
      expect(coordinator.clockOff, false);
    });
  }

  // A drive whose server refuses the proof of every session named in
  // [stale], as it does for a drive it no longer binds to the current key.
  ApiService boundDrive(List<String> calls, Set<String> stale,
      {bool Function()? admits, int Function()? lateBy}) {
    var sessions = 0;
    final api = _MappingApi(
        installation: MappingAuthorization(() => coordinator,
            send: (_, route, body, op) async {
          if (route == 'auth') {
            calls.add('auth');
            if (admits?.call() == false) return denial(AuthStatus.proofInvalid);
            return reply({
              'success': true,
              'session_id': 'ZZZ-20261217-000${++sessions}',
              'rx_allowed': true,
              'grp_data_app_id': 0x01D0,
              'tx_allowed': false,
              'expires_at': time + 300,
              'zone': {'code': 'ZZZ'}
            });
          }
          calls.add('${body['action']} ${body['session_id']}');
          if (stale.contains(body['session_id'])) {
            return http.Response(
                jsonEncode({'success': false, 'reason': 'proof_invalid'}), 403,
                headers: {if (lateBy != null) 'date': dated(time + lateBy())});
          }
          return reply({
            'success': true,
            'expires_at': time + 300,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': false,
            'rejected': 0
          });
        }),
        reservations:
            TagReservations(load: (_) async => null, save: (_, __) async {}));
    addTearDown(api.dispose);
    api.onSessionExpiredRecovery = () async {
      try {
        final result = await api.requestAuth(
            reason: 'connect', publicKey: 'ae' * 32, lat: 0, lon: 0);
        return result?['success'] == true
            ? SessionRecoveryResult.recovered
            : SessionRecoveryResult.failed;
      } catch (_) {
        return SessionRecoveryResult.failed;
      }
    };
    return api;
  }

  const first = 'ZZZ-20261217-0001';
  const second = 'ZZZ-20261217-0002';
  const rows = [
    {'type': 'RX'}
  ];

  test('a proof refused on a live drive gets one fresh admission first',
      () async {
    final calls = <String>[];
    final stale = <String>{};
    final api = boundDrive(calls, stale);
    await api.requestAuth(
        reason: 'connect', publicKey: 'ae' * 32, lat: 0, lon: 0);
    // The key was rotated while this drive was timed out: the server still
    // binds it to the earlier generation and refuses the proof.
    stale.add(first);
    expect(await api.uploadBatch(rows), UploadResult.held);
    expect(calls, ['auth', 'batch $first', 'auth']);
    expect(coordinator.status, isNull);
    expect(api.sessionId, second);
    expect(await api.uploadBatch(rows), UploadResult.success);
    expect(calls.last, 'batch $second');
    // The same on a heartbeat, once a request of the new drive was accepted.
    stale.add(second);
    await api.sendHeartbeat(lat: 0, lon: 0);
    expect(calls.sublist(4), ['heartbeat $second', 'auth']);
    expect(coordinator.status, isNull);
    expect(api.sessionId, 'ZZZ-20261217-0003');
  });

  test('a refused fresh admission is the verdict on the installation',
      () async {
    final calls = <String>[];
    final stale = <String>{first};
    var admit = true;
    final api = boundDrive(calls, stale, admits: () => admit);
    await api.requestAuth(
        reason: 'connect', publicKey: 'ae' * 32, lat: 0, lon: 0);
    admit = false;
    expect(await api.uploadBatch(rows), UploadResult.held);
    expect(calls, ['auth', 'batch $first', 'auth']);
    expect(coordinator.status, AuthStatus.proofInvalid);
    expect(await api.uploadBatch(rows), UploadResult.held);
    await api.sendHeartbeat(lat: 0, lon: 0);
    expect(calls.length, 3);
  });

  test('a proof refused again on the freshly admitted drive holds at once',
      () async {
    final calls = <String>[];
    final stale = <String>{first, second};
    final api = boundDrive(calls, stale);
    await api.requestAuth(
        reason: 'connect', publicKey: 'ae' * 32, lat: 0, lon: 0);
    expect(await api.uploadBatch(rows), UploadResult.held);
    expect(coordinator.status, isNull);
    expect(api.sessionId, second);
    expect(await api.uploadBatch(rows), UploadResult.held);
    expect(calls, ['auth', 'batch $first', 'auth', 'batch $second']);
    expect(coordinator.status, AuthStatus.proofInvalid);
  });

  test('without a fresh admission the refused proof holds as before', () async {
    final calls = <String>[];
    final api = boundDrive(calls, {first});
    await api.requestAuth(
        reason: 'connect', publicKey: 'ae' * 32, lat: 0, lon: 0);
    api.onSessionExpiredRecovery = () async => SessionRecoveryResult.superseded;
    expect(await api.uploadBatch(rows), UploadResult.held);
    expect(calls, ['auth', 'batch $first']);
    expect(coordinator.status, AuthStatus.proofInvalid);
    expect(coordinator.clockOff, false);
  });

  test('a wrong clock explains the refusal: no fresh admission is tried',
      () async {
    final calls = <String>[];
    final api = boundDrive(calls, {first}, lateBy: () => 300);
    await api.requestAuth(
        reason: 'connect', publicKey: 'ae' * 32, lat: 0, lon: 0);
    expect(await api.uploadBatch(rows), UploadResult.held);
    expect(calls, ['auth', 'batch $first']);
    expect(coordinator.status, AuthStatus.proofInvalid);
    expect(coordinator.clockOff, true);
  });

  test(
      'expired queue survives failed admission and a new confirmed session retries',
      () async {
    final api = _MappingApi(
        installation: MappingAuthorization(() => coordinator,
            send: (_, leg, body, op) async {
          if (leg == 'auth') {
            return reply({
              'success': true,
              'session_id': 'ZZZ-20261217-0001',
              'rx_allowed': true,
              'grp_data_app_id': 0x01D0,
              'tx_allowed': false,
              'expires_at': time + 300,
              'zone': {'code': 'ZZZ'}
            });
          }
          return reply({'success': false, 'reason': 'session_expired'}, 401);
        }),
        reservations:
            TagReservations(load: (_) async => null, save: (_, __) async {}));
    addTearDown(api.dispose);
    await api.requestAuth(
        reason: 'connect', publicKey: 'cd' * 32, lat: 0, lon: 0);
    api.onSessionExpiredRecovery = () async => SessionRecoveryResult.failed;
    expect(
        await api.uploadBatch([
          {'type': 'RX'}
        ]),
        UploadResult.held);
    expect(api.hasSession, true);
    expect(api.listeningOnly, true);
    api.onSessionExpiredRecovery = () async => SessionRecoveryResult.recovered;
    expect(
        await api.uploadBatch([
          {'type': 'RX'}
        ]),
        UploadResult.held);
  });

  test(
      'active uploads refill without heartbeat and standalone retry never extends time',
      () async {
    var ms = 0;
    const id = 'ZZZ-20261217-0001';
    final radio = 'fa' * 32;
    final refs = <String>[];
    Map? record;
    final journal = TagReservations(
        load: (_) async => record,
        save: (_, v) async {
          record = v;
        });
    var allowed = true;
    var standalone = 0;
    var server = time;
    final gateway = MappingAuthorization(() => coordinator,
        send: (grant, leg, body, op) async {
      final data = <String, dynamic>{
        'success': true,
        'grp_data_app_id': 0x01D0,
        'tx_allowed': allowed,
        'expires_at': server + 300
      };
      if (leg == 'auth') {
        data.addAll({
          'session_id': id,
          'rx_allowed': true,
          'zone': {'code': 'ZZZ'}
        });
        if (record == null) {
          data.addAll(block(1));
        } else if (allowed) {
          data.addAll({'resume_counter': 0, 'issued_through': 128});
        }
      } else if (body['action'] == 'batch') {
        expect(body['batch_id'], op);
        expect(body.containsKey('tag_format'), isFalse);
        expect(body['refill']['tag_format'], 'compact');
        refs.add(body['refill']['op_id']);
        throw TimeoutException('reply lost');
      } else if (body['action'] == 'refill') {
        refs.add(op);
        standalone++;
        expect(body['previous'], 64);
        expect(body['tag_format'], 'compact');
        data.addAll(block(65));
      } else {
        expect(body['action'], 'heartbeat');
      }
      return http.Response(jsonEncode(data), 200, headers: {
        'date': HttpDate.format(
            DateTime.fromMillisecondsSinceEpoch(server * 1000, isUtc: true))
      });
    });
    final api = _MappingApi(
        installation: gateway, reservations: journal, elapsed: () => ms);
    addTearDown(api.dispose);
    Future<void> connect() async {
      await api.requestAuth(
          reason: 'connect', publicKey: radio, lat: 0, lon: 0);
    }

    await connect();
    expect(api.listeningOnly, false);
    for (var i = 1; i <= 56; i++) {
      expect((await api.reserveTag(id, capture))?.counter, i);
      await journal.finish(id, i, (_, __) async {});
    }
    expect(
        await api.uploadBatch([
          {'type': 'RX'}
        ]),
        UploadResult.held);
    expect(refs, hasLength(1));
    server += 5;
    ms += 5000;
    await Future.wait([api.fallbackRefill(), api.fallbackRefill()]);
    expect(standalone, 1);
    expect(refs[1], refs.first);
    expect(journal.issued, 128);
    ms = 299000;
    withClock(Clock.fixed(DateTime.utc(2038)), () {
      expect(api.listeningOnly, false);
    });
    ms = 300000;
    withClock(Clock.fixed(DateTime.utc(2000)), () {
      api.onWake();
      expect(api.listeningOnly, true);
    });
    ms = 720000;
    server = time + 720;
    allowed = false;
    await connect();
    expect(api.listeningOnly, false, reason: 'RX resumed without a TX slot');
    expect(api.permit(radio, action: RadioAction.direct).allowed(), true);
    expect(api.permit(radio).allowed(), false);
    expect(await api.reserveTag(id, capture), isNull);
    expect(journal.consumed, 56);
    allowed = true;
    server += 1;
    await connect();
    expect(api.listeningOnly, false);
    expect((await api.reserveTag(id, capture))?.counter, 57);
    await coordinator.handleStatus(AuthStatus.installRevoked);
    expect(api.listeningOnly, true);
  });

  test('heartbeat recovers the lost standalone operation exactly once',
      () async {
    const id = 'ZZZ-20261217-0004';
    final operations = <String>[];
    final gateway = MappingAuthorization(() => coordinator,
        send: (grant, route, payload, op) async {
      final data = <String, dynamic>{
        'success': true,
        'grp_data_app_id': 0x01D0,
        'tx_allowed': true,
        'expires_at': time + 300,
      };
      if (route == 'auth') {
        data.addAll({
          'session_id': id,
          'rx_allowed': true,
          'zone': {'code': 'ZZZ'},
          'resume_counter': 8,
          'issued_through': 64,
        });
      } else if (payload['action'] == 'refill') {
        operations.add(op);
        throw TimeoutException('reply lost');
      } else {
        expect(payload['action'], 'heartbeat');
        expect(payload['coords'], isA<Map>());
        expect(payload['refill']['previous'], 64);
        operations.add(payload['refill']['op_id']);
        data.addAll(block(65));
      }
      return http.Response(jsonEncode(data), 200, headers: {
        'date': HttpDate.format(
            DateTime.fromMillisecondsSinceEpoch(time * 1000, isUtc: true))
      });
    });
    final api = _MappingApi(
        installation: gateway,
        elapsed: () => 1000,
        reservations:
            TagReservations(load: (_) async => null, save: (_, __) async {}));
    addTearDown(api.dispose);
    await api.requestAuth(
        reason: 'connect', publicKey: 'bb' * 32, lat: 0, lon: 0);
    expect(await api.reserveTag(id, capture), isNull);
    await api.fallbackRefill();
    await api.fallbackRefill();
    expect(operations, hasLength(1));
    await api.sendHeartbeat(lat: 0, lon: 0);
    expect(operations, hasLength(2));
    expect(operations.toSet(), hasLength(1));
    expect((await api.reserveTag(id, capture))?.counter, 65);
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
          'session_id': 'ZZZ-20261217-0001',
          'expires_at': time + 300,
          'grp_data_app_id': 0x01D0,
          'tx_allowed': true,
          'rx_allowed': true,
          'zone': {'code': 'ZZZ'},
          'resume_counter': 42
        });
      }
      expect(payload['session_id'], 'ZZZ-20261217-0001');
      return reply({'success': true});
    });
    final api = _MappingApi(
        installation: gateway,
        reservations:
            TagReservations(load: (_) async => null, save: (_, __) async {}),
        client: MockClient((_) async => throw StateError('legacy')));
    addTearDown(api.dispose);
    await api.requestAuth(
        reason: 'connect', publicKey: 'aa' * 32, lat: 0, lon: 0);
    final expiry = api.sessionExpiresAt;
    final previous = await require();
    await coordinator.handleStatus(AuthStatus.grantExpired, forGrant: previous);
    await Future.wait<Object?>([
      api.sendHeartbeat(lat: 0, lon: 0),
      api.uploadBatch([
        {'type': 'RX'}
      ])
    ]);
    expect(sends.length, 3);
    expect(exchanges.length, 2);
    expect(api.sessionId, 'ZZZ-20261217-0001');
    expect(api.pingCounter, 42);
    expect(api.sessionExpiresAt, expiry);
    await coordinator.handleStatus(AuthStatus.installRevoked);
    expect(
        await api.uploadBatch([
          {'type': 'RX'}
        ]),
        UploadResult.held);
    expect(sends.length, 3);
    expect(api.sessionId, 'ZZZ-20261217-0001');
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
    expect(fallbackReports, ['personal_build']);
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

  for (final hold in [AuthStatus.updateRequired, AuthStatus.buildBlocked]) {
    for (final target in [AuthPlatform.android, AuthPlatform.ios]) {
      test(
          'a ${hold.name} outcome holds only the build it was given to '
          '(${target.name})', () async {
        Matcher refused(AuthStatus status) => throwsA(
            isA<GrantFailure>().having((f) => f.status, 'status', status));
        platform = target;
        await restart();
        // A mapping refusal on build A is kept across a restart of build A.
        final grant = await require();
        await coordinator.handleStatus(hold, forGrant: grant);
        expect(coordinator.status, hold);
        await restart();
        var asked = exchanges.length;
        await expectLater(require(), refused(hold));
        expect(exchanges.length, asked,
            reason: 'the same build is not retried');

        // Build B: the next automatic request asks the Server, which
        // refuses again. That refusal holds build B, across a restart.
        respond = (_) => denial(hold);
        build = 'two';
        await restart();
        expect(coordinator.status, isNull);
        await expectLater(require(), refused(hold));
        expect(exchanges.length, greaterThan(asked), reason: 'asked again');
        asked = exchanges.length;
        await restart();
        await expectLater(require(), refused(hold));
        expect(exchanges.length, asked);

        // Build C, the update that is accepted: asked again, hold cleared.
        respond = null;
        build = 'three';
        await restart();
        expect(coordinator.status, isNull);
        await require();
        expect(exchanges.length, greaterThan(asked));
        expect(coordinator.status, isNull);
        expect(store.state!.journal.containsKey('hold'), false);
      });
    }
  }

  test('"cannot attest" stays held after a build change, as before', () async {
    attestRefusal = 'unsupported';
    await expectLater(
        require(),
        throwsA(isA<GrantFailure>()
            .having((f) => f.status, 'status', AuthStatus.deviceUnsupported)));
    final asked = methods.length;
    build = 'two';
    await restart();
    expect(coordinator.status, AuthStatus.deviceUnsupported);
    await expectLater(require(), failed);
    expect(methods.length, asked);
    expect(exchanges, isEmpty);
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
    DebugFileLogger.beginCapture();
    addTearDown(DebugFileLogger.discardCapture);
    final late = Completer<http.Response>();
    respond = (_) => late.future;
    final outcome = await coordinator.authorizeStart(
        current: () => true,
        timeout: const Duration(milliseconds: 100),
        prompt: (_) async {
          expect(DebugFileLogger.pendingLogsForTest.join('\n'),
              contains('start paused=verificationUnavailable'));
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
    expect(
        DebugFileLogger.pendingLogsForTest.join('\n'),
        stringContainsInOrder(
            ['start timeout', 'choice=retry', 'access granted']));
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
    final api = _MappingApi(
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
      final api = _MappingApi(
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
  for (final code in [503, 429]) {
    test('a recovered mapping request clears the stale $code notice', () async {
      var attempts = 0;
      final mapping = MappingAuthorization(() => coordinator,
          send: (_, __, ___, ____) async => ++attempts == 1
              ? http.Response('', code, headers: {'retry-after': '5'})
              : reply({'success': true}));
      final grant = await require();
      await expectLater(mapping.post('wardrive', {}), failed);
      expect(
          coordinator.status,
          code == 503
              ? AuthStatus.verificationUnavailable
              : AuthStatus.rateLimited);
      expect(coordinator.retryAfter, isNotNull);
      time += 10;
      expect((await mapping.post('wardrive', {})).statusCode, 200);
      expect(coordinator.status, isNull);
      expect(coordinator.owns(grant), true);
    });
  }

  test('a revoked personal approval needs browser sign-in even after restore',
      () async {
    personalBuild = true;
    await restart();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    await callback();
    final grant = await require();
    await coordinator.handleStatus(AuthStatus.installRevoked, forGrant: grant);
    generation += 2;
    final count = exchanges.length;
    await expectLater(coordinator.verifyAgain(), failed);
    expect(exchanges.length, count);
    expect(coordinator.status, AuthStatus.installRevoked);
    expect(coordinator.requiresReauthentication, isTrue);
    await coordinator.beginConsent(AuthPurpose.portalReauth);
    await callback();
    expect(exchanges.last['purpose'], 'portal_reauth');
    expect(coordinator.status, isNull);
    expect(coordinator.owns(grant), isFalse);
  });

  test('a delayed success cannot dismiss a newer outage or revocation',
      () async {
    final grant = await require();
    Future<void> outage() =>
        coordinator.handleStatus(AuthStatus.verificationUnavailable,
            forGrant: grant, retryAfter: const Duration(seconds: 5));
    await outage();
    time += 10;
    final late = coordinator.onMappingRecovery(grant)!;
    await outage();
    late();
    expect(coordinator.retryAfter, isNotNull);
    time += 10;
    late();
    expect(coordinator.status, AuthStatus.verificationUnavailable);
    final beforeBlock = coordinator.onMappingRecovery(grant)!;
    await coordinator.handleStatus(AuthStatus.installRevoked, forGrant: grant);
    beforeBlock();
    expect(coordinator.status, AuthStatus.installRevoked);
    expect(coordinator.owns(grant), false);
  });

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
      {_Connection? connection,
      ProfileRequests? profileRequests,
      bool connected = false,
      bool recording = false,
      bool restore = false,
      bool open = true}) async {
    if (!restore) SharedPreferences.setMockInitialValues({});
    offline = mobile();
    if (open) await offline.init();
    api = _SyntheticApi(MappingAuthorization(() => coordinator, send: send));
    final app = _SyntheticProvider(
        profileRequests: profileRequests,
        recording: recording,
        bluetooth: _Radio(),
        connection: connection ?? _Connection(),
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

  test('privacy holds the original radio through a retry on another radio', () async {
    final first = 'CC' * 32;
    final second = 'AB' * 32;
    final requests = ProfileRequests(migrate: true, persist: (_) async {});
    await requests.rememberNotice();
    final app = await provider((_, __, ___, ____) async => fail('no submission'),
        connected: true, profileRequests: requests);
    expect(app.profileHeld, isTrue);
    expect(await api.uploadBatch([{'type': 'RX'}]), UploadResult.held);
    await app.declineProfileMigration(second);
    expect(app.profileHeld, isFalse);
    await offline.saveSession([
      <String, dynamic>{'type': 'RX', 'timestamp': 1}
    ], devicePublicKey: first, deviceName: 'Anonymous');
    final file = offline.sessions.single;
    final bytes = jsonEncode(file.source);
    for (var retry = 0; retry < 2; retry++) {
      expect(await app.uploadOfflineSessionWithAuth(file.filename),
          OfflineUploadResult.privacyPending);
    }
    expect(offline.sessions.single.deviceName, 'Anonymous');
    expect(jsonEncode(offline.sessions.single.source), bytes);
    expect(offline.sessions.single.uploaded, isFalse);
  });

  if (ServerConfig.isAlpha) {
    test('Alpha Delete All keeps active logging and respects an off choice', () async {
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => recordingsDir.path);
      addTearDown(() async {
        await DebugFileLogger.disable();
        messenger.setMockMethodCallHandler(channel, null);
      });
      final app = await provider((_, __, ___, ____) async => fail('no send'));
      await DebugFileLogger.enable();
      DebugFileLogger.write('INFO', 'previous sample');
      expect(await app.deleteAllDebugLogs(), isTrue);
      expect(app.debugLogsEnabled, isTrue);
      expect(app.debugLogFiles, hasLength(1));
      DebugFileLogger.write('INFO', 'fresh sample');
      await DebugFileLogger.disable();
      final contents = await app.debugLogFiles.single.readAsString();
      expect(contents, contains('fresh sample'));
      expect(contents, isNot(contains('previous sample')));
      expect(await app.deleteAllDebugLogs(), isTrue);
      expect(app.debugLogsEnabled, isFalse);
      expect(app.debugLogFiles, isEmpty);
    });
  }

  test('Recent Only filters the map independently of Alpha radio settings',
      () async {
    final app = await provider((_, __, ___, ____) async => fail('no send'));
    expect(app.coverageOverlayDays, isNull);
    for (final enabled in [false, true]) {
      app.updatePreferences(app.preferences.copyWith(
          smartPingEnabled: enabled, smartPingDays: 12));
      final revision = app.mapRevision;
      final before = app.preferences;
      app.setRecentCoverageOnly(true);
      expect(app.coverageOverlayDays,
          ServerConfig.isAlpha ? 7 : (enabled ? 12 : null));
      expect(app.preferences,
          before.copyWith(smartPingRecentCoverageOnly: true));
      app.setRecentCoverageOnly(false);
      expect(app.coverageOverlayDays, isNull);
      expect(app.preferences, before);
      expect(app.mapRevision, revision);
    }
  });

  test('clearing live markers keeps the logs, statistics and History', () async {
    final app = await provider((_, __, ___, ____) async => fail('no send'));
    final first = buildStoreCaptureSample(
        newest: DateTime.utc(2026, 12, 1), repeaters: []);
    app.applyStoreCaptureSample(first);
    final before = app.markerClearRevision;
    app.clearLivePingMarkers();
    expect(app.markerClearRevision, before + 1);
    expect(app.txLogEntries, first.txLog);
    expect(app.rxLogEntries, first.rxLog);
    expect(app.pingStats, same(first.stats));
    expect(app.storedNoiseFloorSessions, containsAll(first.sessions));
    for (final time in [
      app.txPings.first.timestamp,
      app.rxPings.first.timestamp,
      app.discLogEntries.first.timestamp,
      app.traceLogEntries.first.timestamp,
    ]) {
      expect(app.isLiveMarkerHidden(time), isTrue);
    }
    app.applyStoreCaptureSample(buildStoreCaptureSample(
        newest: DateTime.utc(2026, 12, 2), repeaters: []));
    expect(app.isLiveMarkerHidden(app.txPings.first.timestamp), isFalse);
  });

  const alphaApk = 'https://dev.meshmapper.net/alpha/latest.apk';
  const alphaFlight = 'https://testflight.apple.com/join/A12b3C45';
  final androidUpdate = ServerConfig.isAlpha
      ? StoreLink(Uri.parse(alphaApk), 'Download Alpha APK')
      : StoreLinks.playStore;

  Future<T> withUpdateSource<T>(Future<T> Function() action,
      {bool expectCheck = true, bool published = true}) async {
    final requests = <http.Request>[];
    final result = await http.runWithClient(action, () {
      return MockClient((request) async {
        requests.add(request);
        return reply({
          if (published)
            for (final (os, url) in [('android', alphaApk), ('ios', alphaFlight)])
              os: {'version': '1.6.0', 'build_epoch': 1999999999, 'url': url},
        });
      });
    });
    if (ServerConfig.isAlpha && expectCheck) {
      final request = requests.single;
      expect(request.method, 'GET');
      expect(request.url.toString(), 'https://dev.meshmapper.net/alpha/latest.json');
      expect(request.headers.containsKey('authorization'), isFalse);
    } else {
      expect(requests, isEmpty);
    }
    return result;
  }

  for (final (source, receipt, expected) in [
    ('testflight', null, StoreLinks.testFlight),
    ('app_store', 'com.apple.testflight', StoreLinks.appStore),
    (null, 'com.apple.testflight', StoreLinks.testFlight),
  ]) {
    test('iOS update route for distributor $source with receipt $receipt', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      platform = AuthPlatform.ios;
      distribution = source;
      await restart();
      final app = await provider(
          (_, __, ___, ____) async => denial(AuthStatus.updateRequired));
      var checkedReceipt = false;
      app.installerStoreReader = () async {
        checkedReceipt = true;
        return receipt;
      };
      StoreLink? shown;
      app.verificationPrompt = (failure, action, link) async {
        shown = link;
        return null;
      };
      expect(await app.authorizeConnection(ServerConfig.revision.value), true);
      await withUpdateSource(() => app.createAuthCallback()());
      expect(checkedReceipt, !ServerConfig.isAlpha && source == null);
      expect(shown, ServerConfig.isAlpha
          ? StoreLink(Uri.parse(alphaFlight), 'Update Alpha in TestFlight')
          : expected);
    });
  }

  test('provider ends reconnect after cancelling the parked final counter',
      () async {
    final app = await provider((_, leg, __, ___) async {
      if (leg != 'auth') fail('no more tags or reconnect needed');
      return http.Response(
          jsonEncode({
            'success': true,
            'session_id': 'ZZZ-20261217-0001',
            'zone': {'code': 'ZZZ'},
            'grp_data_app_id': 0x01D0,
            'tx_allowed': true,
            'rx_allowed': true,
            'expires_at': time + 300,
            'resume_counter': 1984,
            'issued_through': 1984,
          }),
          200,
          headers: {
            'date': HttpDate.format(
                DateTime.fromMillisecondsSinceEpoch(time * 1000, isUtc: true))
          });
    }, connected: true);
    expect(await app.authorizeConnection(ServerConfig.revision.value), true);
    await api.requestAuth(
        reason: 'connect', publicKey: 'ab' * 32, lat: 0, lon: 0);
    final id = api.sessionId!;
    final journal = api.reservations;
    final op = (await journal.refill(id))!;
    await journal.accept(id, op, block(1985));
    for (int i = 1985; i < 2047; i++) {
      await journal.consume(id, ping: capture);
      await journal.finish(id, i, null);
    }
    final gate = Completer<void>();
    final ping = parkedPing(gate);
    addTearDown(ping.dispose);
    ping.getSessionId = () => api.sessionId;
    ping.reserveTag = api.reserveTag;
    ping.finishTag = (id, counter, heard) async {
      expect(heard, isNull);
      await journal.finish(id, counter, null);
    };
    final send = ping.sendTxPing();
    await Future<void>.delayed(Duration.zero);
    expect(api.pingCounter, 2047);
    expect(await app.settleReconnectPings(ping), false);
    expect(journal.pending, isNull);
    gate.complete();
    expect(await send, false);
  });
  testWidgets(
      'Delete account opens only the selected portal and Cancel keeps the login',
      (tester) async {
    final app = (await tester.runAsync(() async {
      portal.hydrateAccount(
          const PortalAccount(id: 1, username: 'first', displayName: 'First'));
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    final urls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher,
        (call) async {
      urls.add(call.arguments['url'] as String);
      return true;
    });
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: const MaterialApp(home: AccountSettingsPage())));
    await tester.pumpAndSettle();
    expect(urls, isEmpty);
    await tester.tap(find.text('Delete account'));
    await tester.pumpAndSettle();
    expect(urls, ['https://portal.dev.meshmapper.net/delete-account/']);
    Future<void> returnFromBrowser() async {
      await tester.runAsync(() async {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pumpAndSettle();
    }

    await returnFromBrowser();
    expect(app.isPortalLoggedIn, isTrue);
    await tester.tap(find.text('Delete account'));
    await tester.pumpAndSettle();
    profileId = -1;
    await returnFromBrowser();
    expect(app.isPortalLoggedIn, isFalse);
    expect(exchanges, isEmpty);
  });

  testWidgets(
      'signed-out users can open the public policy without sending identifiers',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await portal.logout();
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    final urls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher,
        (call) async {
      expect(call.method, 'launch');
      urls.add(call.arguments['url'] as String);
      return true;
    });
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: const MaterialApp(home: SettingsScreen())));
    await tester.pumpAndSettle();
    final about = find.text('About & Support');
    await tester.scrollUntilVisible(about, 200);
    await tester.pumpAndSettle();
    await tester.tap(about);
    await tester.pumpAndSettle();
    expect(urls, isEmpty);
    await tester.tap(find.text('Privacy Policy'));
    await tester.pumpAndSettle();
    expect(urls, ['https://wiki.meshmapper.net/privacy/']);
    expect(exchanges, isEmpty);
  });

  testWidgets('Account & Access has separate routes for signed-out users',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final app = (await tester.runAsync(() async {
      await portal.logout();
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: const MaterialApp(home: SettingsScreen())));
    await tester.pumpAndSettle();
    final account = find.text('MeshMapper Account');
    final status = find.text('Installation Status');
    final about = find.text('About & Support');
    final access = find.ancestor(
        of: find.text('Account & Access'), matching: find.byType(Card));
    expect(find.descendant(of: access, matching: account), findsOneWidget);
    expect(find.descendant(of: access, matching: status), findsOneWidget);
    expect(find.descendant(of: access, matching: about), findsNothing);
    final endpoints = find.text('API Endpoints');
    expect(find.descendant(of: access, matching: endpoints), findsNothing);
    if (ServerConfig.isAlpha) {
      expect(endpoints, findsNothing);
      expect(find.text('Profile Visibility'), findsOneWidget);
    } else {
      expect(tester.getTopLeft(endpoints).dy,
          lessThan(tester.getTopLeft(account).dy));
    }
    expect(
        tester.getTopLeft(account).dy, lessThan(tester.getTopLeft(status).dy));
    expect(tester.getTopLeft(status).dy, lessThan(tester.getTopLeft(about).dy));
    expect(find.text('Developer Tools'), findsNothing);
    final android = defaultTargetPlatform == TargetPlatform.android;
    if (android) {
      await tester.scrollUntilVisible(find.text('Close App'), 200);
      await tester.pumpAndSettle();
    }
    final androidOnly = android ? findsOneWidget : findsNothing;
    expect(find.text('Close App'), androidOnly);
    expect(find.text('Support MeshMapper on Ko-fi'), androidOnly);
    await tester.ensureVisible(status);
    await tester.pumpAndSettle();
    expect(find.text('Not yet verified'), findsOneWidget);
    await tester.tap(status);
    await tester.pumpAndSettle();
    expect(find.byType(InstallationStatusPage), findsOneWidget);
    expect(find.text('Not yet verified'), findsOneWidget);
    expect(find.text(devAccountSignIn), findsNothing);
    expect(exchanges, isEmpty);
    expect(browser, isEmpty);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.ensureVisible(account);
    await tester.pumpAndSettle();
    await tester.tap(account);
    await tester.pumpAndSettle();
    expect(find.byType(AccountSettingsPage), findsOneWidget);
    expect(find.text('Delete account'), findsNothing);
    expect(find.text(devAccountSignIn), findsOneWidget);
    expect(find.text('Upload access'), findsNothing);
    expect(status, findsNothing);
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('account return hides an unchecked cached name in Settings',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await portal.reloadForServer();
      portal.hydrateAccount(const PortalAccount(
          id: 42, username: 'previous', displayName: 'Previous User'));
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: const MaterialApp(home: SettingsScreen())));
    expect(app.isPortalLoggedIn, isTrue);
    expect(find.text('MeshMapper Account'), findsOneWidget);
    expect(find.text('Previous User'), findsNothing);
  });

  testWidgets('account return keeps My Repeaters out of a signed-out account',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await portal.logout();
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: const MaterialApp(home: AccountSettingsPage())));
    expect(find.text(devAccountSignIn), findsOneWidget);
    expect(find.text('My Repeaters'), findsNothing);
  });

  testWidgets('account return explains a network failure on the sign-in tile',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await portal.logout();
      await portal.beginSignIn();
      final state = tokens.pending!.state;
      await portal.handleAuthCallback(
          Uri.parse('meshmapper-auth://callback?code=one&state=$state'));
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: const MaterialApp(home: AccountSettingsPage())));
    expect(find.textContaining('Tap to sign in again'), findsOneWidget);
  });

  testWidgets(
      'account return shows a block alert after leaving Installation Status',
      (tester) async {
    final response = Completer<http.Response>();
    final app = (await tester.runAsync(() async {
      await portal.logout();
      await require();
      respond = (_) => response.future;
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    await tester.runAsync(() async {
      await tester.tap(find.text('Check now'));
      await pumpEventQueue();
    });
    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(nav.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Another page')))));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      response.complete(denial(AuthStatus.installRevoked));
      await pumpEventQueue();
    });
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsOneWidget);
  });

  testWidgets(
      'account return: Installation Status checks even with a cached grant',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await portal.logout();
      await require();
      respond = (_) => denial(AuthStatus.installRevoked);
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    expect(find.text('Last check passed'), findsOneWidget);
    expect(find.text('Verified'), findsNothing);
    expect(exchanges, hasLength(1));
    await tester.runAsync(() async {
      await tester.tap(find.text('Check now'));
      await pumpEventQueue();
    });
    await tester.pumpAndSettle();
    expect(exchanges, hasLength(2));
    expect(coordinator.status, AuthStatus.installRevoked);
    expect(find.text('Uploads paused'), findsOneWidget);
    expect(find.text('Request review by email'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('Check now'), findsNothing);
    expect(find.byIcon(Icons.verified_outlined), findsNothing);
  });

  test('stored enrollment and expired grants never claim current access',
      () async {
    await require();
    time += 3601;
    expect(installationStatus(coordinator), 'Access not checked');
    await restart();
    expect(coordinator.enrolled, isTrue);
    expect(installationStatus(coordinator), 'Access not checked');
    expect(exchanges, hasLength(1));
    await coordinator.handleStatus(AuthStatus.installRevoked);
    await restart();
    expect(installationStatus(coordinator), 'Uploads paused');
    expect(exchanges, hasLength(1));
  });

  const shortage = {
    'keystore': 16,
    'retry': 2,
    'attestationKeysUnavailable': true,
    'boot': 'orange',
    'locked': '0',
  };

  test('repeated Android generation failures offer consent without a grant',
      () async {
    attestRefusal = 'unavailable';
    attestDetails = {'generationFailed': true, 'category': 'provider'};
    await expectLater(require(), failed);
    expect(coordinator.canConsent, isFalse);
    final alias = store.state!.requestKeyAlias;
    time += 121;
    await restart();
    await expectLater(coordinator.verifyAgain(fresh: true), failed);
    expect(coordinator.canConsent, isTrue);
    expect(coordinator.hasMappingGrant, isFalse);
    expect(exchanges, isEmpty);
    expect(starts, isEmpty);
    await restart();
    expect(coordinator.canConsent, isTrue);
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    expect(browser, hasLength(1));
    expect(coordinator.hasMappingGrant, isFalse);
    await callback();
    final grant = await require();
    expect(grant.provider, AuthProvider.portal);
    expect(grant.keyAlias, isNot(alias));
    expect(fallbackReports, ['android_key_failed']);
    expect(exchanges.single['purpose'], 'portal_consent');
  });

  test('an Android generation failure during rotation never offers consent',
      () async {
    final old = await require();
    build = 'two';
    await restart();
    attestRefusal = 'unavailable';
    attestDetails = {'generationFailed': true, 'keystore': 16, 'retry': 1};
    for (var i = 0; i < 3; i++) {
      await expectLater(coordinator.verifyAgain(fresh: true), failed);
      expect(coordinator.canConsent, isFalse);
      expect(store.state!.installId, old.installId);
    }
  });

  Future<Uri> startCombined() async {
    await portal.logout();
    attestRefusal = 'unavailable';
    attestDetails = {'generationFailed': true, 'keystore': 16, 'retry': 1};
    await expectLater(require(), failed);
    await expectLater(coordinator.verifyAgain(), failed);
    await coordinator.beginUploadSignIn(fromConnect: true);
    final state = browser.single.queryParameters['state'];
    return Uri.parse('${PortalApi.redirectUri}?code=combined&state=$state');
  }

  for (final (cold, pending) in [(false, false), (true, true), (true, false)]) {
    test('single visit after Android key failures (cold: $cold, pending: $pending)', () async {
      final uri = await startCombined();
      final saved = tokens.pending!;
      if (cold) {
        // Recreate the service with only the persisted sign-in after process loss.
        tokens.pending = PendingPkce.fromJson(jsonDecode(jsonEncode(saved.toJson())));
        portal.dispose();
        portal = PortalAccountService(
            client: MockClient(serve), store: tokens, launcher: (url) async {
          browser.add(url);
          return true;
        });
        await restart();
        await portal.init();
      }
      if (pending) {
        respond = (_) =>
            reply({'reason': 'approval_pending', 'request_id': approval}, 202);
      }
      await portal.handleAuthCallback(uri);
      await portal.handleAuthCallback(uri);
      expect(coordinator.takeUploadReturn(), cold ? true : null);
      expect(coordinator.takeUploadReturn(), isNull);
      expect(portal.isSignedIn, isTrue);
      expect(tokens.pending, isNull);
      expect(browser, hasLength(1));
      expect(starts, isEmpty);
      expect(exchanges.single['purpose'], 'portal_consent');
      expect(exchanges.single['consent_code'], b(14, 32));
      expect(exchanges.single['code_verifier'], saved.upload!.pair.verifier);
      expect(fallbackReports, ['android_key_failed']);
      expect(coordinator.hasMappingGrant, !pending);
      expect(coordinator.status, pending ? AuthStatus.approvalPending : null);
    });
  }

  test('a rejected upload exchange needs a new key and explicit sign-in',
      () async {
    final uri = await startCombined();
    final first = tokens.pending!.upload!;
    rejectUploadCode = true;
    await portal.handleAuthCallback(uri);
    expect(browser, hasLength(1));
    expect(portal.isSignedIn, isFalse);
    expect(coordinator.hasMappingGrant, isFalse);
    expect(coordinator.takeUploadReturn(), isNull);

    rejectUploadCode = false;
    await coordinator.beginUploadSignIn(fromConnect: true);
    final second = tokens.pending!.upload!;
    expect(second.alias, isNot(first.alias));
    expect(second.thumbprint, isNot(first.thumbprint));
    expect(browser, hasLength(2));
    final state = browser.last.queryParameters['state'];
    await portal.handleAuthCallback(
        Uri.parse('${PortalApi.redirectUri}?code=second&state=$state'));
    expect(coordinator.hasMappingGrant, isTrue);
    expect(coordinator.takeUploadReturn(), isNull);
  });

  test('restored signed-in consent returns to Settings just once', () async {
    await unsupported();
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    await restart();
    await callback();
    expect(coordinator.hasMappingGrant, isTrue);
    expect(coordinator.takeUploadReturn(), isFalse);
    expect(coordinator.takeUploadReturn(), isNull);
    expect(browser, hasLength(1));
  });

  test('restored consent cancellation does not reopen a setup screen', () async {
    await unsupported();
    await coordinator.beginConsent(AuthPurpose.portalConsent, fromConnect: true);
    await restart();
    await callback(cancel: true);
    expect(coordinator.takeUploadReturn(), isNull);
    expect(browser, hasLength(1));
  });

  test('combined callback cannot replace a subsequently verified installation',
      () async {
    final uri = await startCombined();
    attestRefusal = null;
    await coordinator.verifyAgain(fresh: true);
    final key = store.state!.requestKeyAlias;
    await portal.handleAuthCallback(uri);
    expect(store.state!.requestKeyAlias, key);
    expect(coordinator.personal, isFalse);
    expect(coordinator.status, isNull);
    expect(exchanges.single['purpose'], 'enroll');
  });

  for (final (signedIn, temporary) in [
    (false, false), (true, false), (false, true), (true, true),
  ]) {
    testWidgets('guided key fallback opens only the chosen step (signed in: $signedIn, temporary: $temporary)',
        (tester) async {
      final app = (await tester.runAsync(() async {
        if (!signedIn) await portal.logout();
        final app = await provider((_, __, ___, ____) async => fail('no drive'));
        attestRefusal = 'unavailable';
        attestDetails = temporary
            ? shortage
            : {'generationFailed': true, 'keystore': 16, 'retry': 1};
        await expectLater(require(), failed);
        await expectLater(coordinator.verifyAgain(), failed);
        return app;
      }))!;
      final key = GlobalKey<NavigatorState>();
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: app, child: MaterialApp(navigatorKey: key, home: const Scaffold())));
      final choice = showInstallationVerification(key.currentState!.overlay!.context,
          const GrantFailure(AuthStatus.androidKeyFailed),
          action: VerificationAction.connect);
      await tester.pumpAndSettle();
      expect(find.textContaining('hardware key attestation'), findsOneWidget);
      expect(find.text('Installation Status'), findsNothing);
      expect(browser, isEmpty);
      expect(find.text('Retry verification'), findsNothing);
      expect(find.byType(Divider), findsNothing);
      expect(find.byType(FilledButton), findsOneWidget);
      expect(tester.getCenter(find.text('Learn more')).dy,
          lessThan(tester.getCenter(find.byType(FilledButton)).dy));
      expect(tester.getCenter(find.text('Go Offline')).dy,
          greaterThan(tester.getCenter(find.byType(FilledButton)).dy));
      await tester.tap(find.widgetWithText(FilledButton,
          signedIn ? 'Request personal uploads' : devUploadSignIn));
      await tester.pumpAndSettle();
      expect(await choice, isNull);
      await tester.runAsync(() => pumpEventQueue());
      await tester.pumpAndSettle();
      expect(browser.single.origin, ServerConfig.portalUrl);
      expect(find.text('Request personal uploads?'), findsNothing);
      if (signedIn) {
        expect(starts, hasLength(1));
        await tester.runAsync(() => callback());
      } else {
        expect(starts, isEmpty);
        expect(browser.single.queryParameters['upload_binding'], hasLength(43));
        final state = browser.single.queryParameters['state'];
        await tester.runAsync(() => portal.handleAuthCallback(Uri.parse(
            '${PortalApi.redirectUri}?error=access_denied&state=$state')));
      }
      await tester.pumpAndSettle();
      expect(browser, hasLength(1));
      expect(find.text('Request personal uploads?'), findsNothing);
      if (signedIn) {
        expect(find.text('Back to Connect'), findsOneWidget);
        expect(find.text('Personal uploads approved'), findsOneWidget);
        expect(find.byTooltip('Upload options'), findsNothing);
        expect(exchanges.last['purpose'], 'portal_consent');
      } else {
        expect(app.isPortalLoggedIn, isFalse);
        expect(exchanges, isEmpty);
        expect(find.text(devUploadSignIn), findsOneWidget);
      }
      expect(app.isConnected, isFalse);
      expect(find.text('Learn more'), findsOneWidget);
    });
  }

  testWidgets('repeated Android generation failures keep both choices visible',
      (tester) async {
    final app = (await tester.runAsync(() async {
      final app = await provider((_, __, ___, ____) async => fail('no drive'));
      attestRefusal = 'unavailable';
      attestDetails = {'generationFailed': true, 'keystore': 16, 'retry': 1};
      await expectLater(require(), failed);
      expect(
          verificationMessage(coordinator.status!,
              androidKeyRetry: coordinator.androidKeyRetry),
          contains('If it fails again'));
      await expectLater(coordinator.verifyAgain(), failed);
      return app;
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    expect(find.text('Request personal uploads'), findsOneWidget);
    expect(find.text('Retry verification'), findsOneWidget);
    expect(find.text('Connection interrupted'), findsNothing);
    expect(starts, isEmpty);
    attestRefusal = null;
    await tester.runAsync(() => coordinator.verifyAgain(fresh: true));
    await tester.pumpAndSettle();
    expect(find.text('Last check passed'), findsOneWidget);
    expect(find.text('Learn more'), findsOneWidget);
    expect(find.text('Request personal uploads'), findsNothing);
    expect(starts, isEmpty);
  });

  test('two Android key shortages offer consent but never grant access', () async {
    attestRefusal = 'unavailable';
    attestDetails = shortage;
    await expectLater(require(), failed);
    expect(coordinator.canConsent, isFalse);
    expect(coordinator.androidKeyRetry, AndroidKeyRetry.firstFailure);
    await expectLater(coordinator.verifyAgain(), failed);
    expect(coordinator.canConsent, isTrue);
    expect(coordinator.hasMappingGrant, isFalse);
    expect(exchanges, isEmpty);
    expect(browser, isEmpty);
    await restart();
    expect(coordinator.canConsent, isTrue);
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    expect(coordinator.hasMappingGrant, isFalse);
    await callback();
    expect(fallbackReports, ['android_keys.16.2.orange.0']);
    expect((await require()).provider, AuthProvider.portal);
  });

  test('shortages survive expired challenges and filter device properties', () async {
    attestRefusal = 'unavailable';
    attestDetails = {...shortage, 'boot': 'private', 'locked': 1};
    await expectLater(require(), failed);
    time += 121;
    await restart();
    await expectLater(coordinator.verifyAgain(fresh: true), failed);
    expect(coordinator.canConsent, isTrue);
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    await callback();
    expect(fallbackReports, ['android_keys.16.2.unknown.unknown']);
  });

  test('unrelated failures interrupt consecutive Android key shortages', () async {
    attestRefusal = 'unavailable';
    for (final details in [
      shortage,
      {...shortage, 'retry': 3},
      shortage,
      {...shortage, 'keystore': 7},
      shortage,
      {'generationFailed': true, 'category': 'provider'},
      shortage,
    ]) {
      attestDetails = details;
      await expectLater(coordinator.verifyAgain(), failed);
      expect(coordinator.canConsent, isFalse);
    }
    attestRefusal = null;
    expect((await coordinator.verifyAgain()).provider, AuthProvider.android);
    expect(coordinator.canConsent, isFalse);
  });

  test('shortages during rotation leave the verified installation intact',
      () async {
    final old = await require();
    build = 'two';
    await restart();
    attestRefusal = 'unavailable';
    attestDetails = shortage;
    for (var i = 0; i < 2; i++) {
      await expectLater(coordinator.verifyAgain(fresh: true), failed);
      expect(coordinator.canConsent, isFalse);
      expect(store.state!.installId, old.installId);
    }
  });

  test('unclassified transient Android errors never offer consent', () async {
    attestRefusal = 'unavailable';
    for (final policy in [2, 3, 4]) {
      attestDetails = {'keystore': 16, 'retry': policy};
      for (var i = 0; i < 2; i++) {
        await expectLater(coordinator.verifyAgain(), failed);
        expect(coordinator.canConsent, isFalse);
      }
    }
  });

  test('one retry replaces an expired unsent Android enrollment', () async {
    attestRefusal = 'unavailable';
    await expectLater(require(), failed);
    final alias = store.state!.requestKeyAlias;
    final op = store.state!.pendingOperation!.id;
    expect(exchanges, isEmpty);
    time += 120;
    await restart();
    attestRefusal = null;
    final grant = await coordinator.verifyAgain(fresh: true);
    expect(grant.keyAlias, isNot(alias));
    expect(exchanges.single['purpose'], 'enroll');
    expect(exchanges.single['operation']['op_id'], isNot(op));
    expect(coordinator.hasMappingGrant, isTrue);
  });

  test('an expired Android enrollment already sent still uses recovery',
      () async {
    respond = (_) => throw TimeoutException('lost reply');
    await expectLater(require(), failed);
    final alias = store.state!.requestKeyAlias;
    time += 120;
    await restart();
    respond = null;
    final grant = await coordinator.verifyAgain(fresh: true);
    expect(grant.keyAlias, alias);
    expect(exchanges.map((e) => e['purpose']), ['enroll', 'recover']);
  });

  testWidgets('Android key failure is distinct from a later server outage',
      (tester) async {
    final app = (await tester.runAsync(() async {
      final app = await provider((_, __, ___, ____) async => fail('no drive'));
      attestRefusal = 'unavailable';
      await expectLater(require(), failed);
      return app;
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    expect(find.text('Android verification unavailable'), findsOneWidget);
    expect(find.textContaining('installation key'), findsOneWidget);
    expect(find.text('Connection interrupted'), findsNothing);
    expect(find.text('Request personal uploads'), findsNothing);
    expect(find.text('Retry verification'), findsOneWidget);
    await tester.runAsync(() async {
      attestRefusal = null;
      respond = (_) => denial(AuthStatus.verificationUnavailable);
      await expectLater(coordinator.verifyAgain(fresh: true), failed);
    });
    await tester.pumpAndSettle();
    expect(find.text('Connection interrupted'), findsOneWidget);
    expect(find.textContaining('installation key'), findsNothing);
  });

  testWidgets('Android key failure keeps offline recording in the dialog',
      (tester) async {
    attestRefusal = 'unavailable';
    attestDetails = {'keystore': 16, 'retry': 4};
    final failure = (await tester.runAsync(() async {
      try {
        await require();
        fail('unexpected grant');
      } on GrantFailure catch (failure) {
        return failure;
      }
    }))!;
    await tester.pumpWidget(MaterialApp(
        home: VerificationDialog(
            failure: failure, action: VerificationAction.connect)));
    expect(find.text('Android verification unavailable'), findsOneWidget);
    expect(find.textContaining('Android update'), findsOneWidget);
    expect(find.text('Go Offline'), findsOneWidget);
    expect(find.text('Retry verification'), findsOneWidget);
    expect(coordinator.canConsent, isFalse);
  });

  testWidgets('Installation Status distinguishes an outage from a block',
      (tester) async {
    final app = (await tester.runAsync(() async {
      await portal.logout();
      final app = await provider((_, __, ___, ____) async => fail('no drive'));
      await require();
      return app;
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    expect(find.text('Last check passed'), findsOneWidget);
    await tester.runAsync(
        () => coordinator.handleStatus(AuthStatus.verificationUnavailable));
    await tester.pumpAndSettle();
    expect(find.text('Connection interrupted'), findsOneWidget);
    expect(find.text('Retry verification'), findsOneWidget);
    expect(find.text('Verified'), findsNothing);
    expect(find.text('Request review by email'), findsNothing);
    expect(find.text('Uploads paused'), findsNothing);
  });

  testWidgets(
      'revoked drive routes to Installation Status and requires reconnect',
      (tester) async {
    var posts = 0;
    final app = (await tester.runAsync(() async {
      final app = await provider((_, __, ___, ____) async {
        posts++;
        return reply({
          'success': true,
          'session_id': 'ZZZ-20261217-0001',
          'zone': {'code': 'ZZZ'},
          'rx_allowed': true,
          'grp_data_app_id': 0x01D0,
          'tx_allowed': true,
          'expires_at': time + 300
        });
      }, connected: true);
      expect(await app.authorizeConnection(ServerConfig.revision.value), true);
      await api.requestAuth(
          reason: 'connect', publicKey: 'ab' * 32, lat: 0, lon: 0);
      await coordinator.handleStatus(AuthStatus.installRevoked);
      return app;
    }))!;
    expect(app.listeningOnly, true);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app,
        child: MaterialApp(
            home: Scaffold(
                body: Consumer<AppStateProvider>(
                    builder: (_, state, __) => listeningControls(state))))));
    expect(find.text('Retry'), findsNothing);
    expect(find.text('Record RX'), findsNothing);
    await tester.tap(find.text('Installation Status'));
    await tester.pumpAndSettle();
    expect(find.byType(InstallationStatusPage), findsOneWidget);
    expect(find.text('Uploads paused'), findsOneWidget);
    expect(find.text('Request review by email'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    await tester.runAsync(() async {
      generation += 2;
      await coordinator.verifyAgain();
    });
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Reconnect to start a new drive'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(find.text('Record RX'), findsNothing);
    expect(api.driveCurrent, false);
    expect(posts, 1);
  });
  for (final reason in [
    'rx_only',
    'zone_full',
    'flood_disabled',
    'user_disabled',
    'offline',
    'full_access'
  ]) {
    testWidgets('Discovery occupies the available controls for $reason',
        (tester) async {
      final slot = reason != 'rx_only' && reason != 'zone_full';
      final app = (await tester.runAsync(() async {
        final app = await provider(
            (_, __, ___, ____) async => http.Response(
                    jsonEncode({
                      'success': true,
                      'session_id': 'ZZZ-20261217-0002',
                      'zone': {'code': 'ZZZ'},
                      if (!slot) 'reason': reason,
                      'rx_allowed': true,
                      'grp_data_app_id': 0x01D0,
                      'tx_allowed': slot,
                      'flood_disabled': reason == 'flood_disabled',
                      if (slot) ...block(1),
                      'expires_at': time + 300
                    }),
                    200,
                    headers: {
                      'date': HttpDate.format(
                          DateTime.fromMillisecondsSinceEpoch(time * 1000,
                              isUtc: true))
                    }),
            connected: true);
        expect(
            await app.authorizeConnection(ServerConfig.revision.value), true);
        await api.requestAuth(
            reason: 'connect', publicKey: 'ab' * 32, lat: 0, lon: 0);
        await Hive.openBox('user_preferences');
        app.updatePreferences(app.preferences.copyWith(
            externalAntennaSet: true,
            autoPowerSet: true,
            offlineMode: reason == 'offline',
            floodTrafficEnabled: reason != 'user_disabled'));
        return app;
      }))!;
      expect(app.listeningOnly, false);
      expect(app.sessionStartAvailability(AutoMode.passive).allowed, true);
      for (final controls in [
        const PingControls(),
        const LandscapePingControls(),
        const CompactPingControls()
      ]) {
        await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
            value: app,
            child: MaterialApp(
                home: Scaffold(body: SizedBox(width: 340, child: controls)))));
        expect(find.text('Record RX'), findsNothing);
        if (ServerConfig.isAlpha) {
          final start = find.widgetWithText(OutlinedButton, 'Start Wardriving');
          expect(tester.widget<OutlinedButton>(start).onPressed, isNotNull);
          expect(find.byIcon(Icons.directions_car), findsOneWidget);
          expect(find.byIcon(Icons.send), findsNothing);
          if (controls is PingControls) {
            expect(find.byType(TextField), findsNothing);
            await tester.tap(find.text('Trace'));
            await tester.pumpAndSettle();
            await tester.enterText(find.byType(TextField), 'AB');
            await tester.pump();
            expect(find.text('Start Trace · AB'), findsOneWidget);
            await tester.tap(find.byType(CloseButton));
            await tester.pumpAndSettle();
          }
          await tester.pump();
          final trace = find.widgetWithIcon(OutlinedButton, Icons.route);
          expect(tester.widget<OutlinedButton>(trace).onPressed, isNotNull);
          continue;
        }
        final discovery = find.ancestor(
            of: find.byIcon(Icons.radar), matching: find.byType(InkWell));
        expect(tester.widget<InkWell>(discovery).onTap, isNotNull);
        final actions = find.byWidgetPredicate((w) =>
            w is PingActionButton ||
            w is LandscapePingIconButton ||
            w is CompactPingActionButton);
        if (reason == 'full_access') {
          expect(actions, findsNWidgets(3));
          expect(tester.getSize(discovery).width, lessThan(340));
        } else {
          expect(actions, findsOneWidget);
          expect(tester.getSize(discovery).width, 340);
          if (controls is CompactPingControls) {
            expect(find.text('Discovery Mode'), findsOneWidget);
          }
        }
      }
      if (ServerConfig.isAlpha) {
        expect(app.targetRepeaterId, isNull, reason: 'Dismiss leaves the target alone');
        expect(find.text('Start Wardriving'), findsOneWidget);
      } else {
        app.setTargetRepeaterId('ab');
        await tester.pump();
        expect(find.byIcon(Icons.route), findsOneWidget);
        expect(find.byIcon(Icons.radar), findsOneWidget);
      }
    });
  }

  for (final cause in ['full', 'second installation']) {
    testWidgets('missing drive deadline offers only Retry for $cause',
        (tester) async {
      var posts = 0;
      final app = (await tester.runAsync(() async {
        String? firstOwner;
        if (cause == 'second installation') {
          final first = _SyntheticApi(MappingAuthorization(() => coordinator,
              send: (_, __, ___, ____) async => reply({
                    'success': true,
                    'session_id': 'ZZZ-20261217-0001',
                    'zone': {'code': 'ZZZ'},
                    'rx_allowed': true,
                    'grp_data_app_id': 0x01D0,
                    'tx_allowed': true,
                    'expires_at': time + 300
                  })));
          await first.requestAuth(
              reason: 'connect', publicKey: 'ab' * 32, lat: 0, lon: 0);
          firstOwner = first.driveOwner;
          expect(firstOwner, isNotNull);
          first.dispose();
          records.clear();
          installId = b(8);
          await restart();
        }
        final app = await provider((grant, __, ___, ____) async {
          posts++;
          expect(grant.installId, installId);
          return reply({
            'success': true,
            'session_id': 'ZZZ-20261217-0002',
            'zone': {'code': 'ZZZ'},
            'reason': 'zone_full',
            'rx_allowed': true,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': false,
            'expires_at': time + 300
          });
        }, connected: true);
        expect(
            await app.authorizeConnection(ServerConfig.revision.value), true);
        await api.requestAuth(
            reason: 'connect', publicKey: 'ab' * 32, lat: 0, lon: 0);
        expect(api.driveOwner, isNotNull);
        expect(api.driveOwner, isNot(firstOwner));
        return app;
      }))!;
      expect(app.listeningOnly, true);
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: app,
          child: const MaterialApp(home: Scaffold(body: PingControls()))));
      expect(find.text('Listening only'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
      expect(find.text('Record RX'), findsNothing);
      expect(find.byIcon(Icons.radar), findsNothing);
      expect(posts, 1);
    });
  }
  test('watch and Siri refuse manual and Passive starts while listening only',
      () async {
    final app = await provider(
        (_, __, ___, ____) async => reply({
              'success': true,
              'session_id': 'ZZZ-20261217-0001',
              'zone': {'code': 'ZZZ'},
              'rx_allowed': true,
              'grp_data_app_id': 0x01D0,
              'tx_allowed': false,
              'expires_at': time + 300
            }),
        connected: true);
    await api.requestAuth(
        reason: 'connect', publicKey: 'ab' * 32, lat: 0, lon: 0);
    expect(app.listeningOnly, true);
    for (final source in ExternalCommandSource.values) {
      for (final kind in [
        ExternalSessionCommandKind.startSession,
        ExternalSessionCommandKind.manualPing
      ]) {
        final admission = app.admitExternalSessionCommand(
            ExternalSessionCommand(
                id: 'fixture',
                source: source,
                kind: kind,
                issuedAt: DateTime.now(),
                mode: 'passive'));
        expect(admission.disposition, ExternalCommandDisposition.refused);
        expect(admission.reason?.rawText, 'Listening only');
      }
    }
  });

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
      app.verificationPrompt = (failure, action, link) async {
        expect(action, VerificationAction.connect);
        return record ? StartChoice.offline : null;
      };
      final proceed =
          await app.authorizeConnection(ServerConfig.revision.value);
      expect(proceed, record);
      expect(app.offlineMode, record);
      if (record) {
        final pending = store.state!.pendingOperation;
        expect(pending, isNotNull);
        final recorder = await provider(
            (_, __, ___, ____) async => fail('offline'),
            connected: true,
            recording: true,
            restore: true);
        await fixtureRx(recorder.recordingQueue, 4);
        expect(await recorder.finishRecording(), true);
        expect(store.state!.pendingOperation, pending);
        expect(offline.sessions.single.source!['opening']?['kind'], 'local');
        expect(offline.sessions.single.source!['stage'], 'sealed');
      }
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
      expect(offline.sessionCount, record ? 1 : 0);
    });
  }

  test('provider reports a refused Clear Queue instead of dropping it',
      () async {
    final dir = await Directory.systemTemp.createTemp('signed-clear-');
    Hive.init(dir.path);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    await personal();
    final app = await provider((_, __, ___, ____) async => reply({
          'success': true,
          'session_id': 'ZZZ-20261217-0001',
          'zone': {'code': 'ZZZ'},
          'grp_data_app_id': 0x01D0,
          'tx_allowed': true,
          'rx_allowed': true,
          'expires_at': time + 300,
          ...block(1)
        }));
    final queue = app.recordingQueue;
    await queue.init();
    expect(await app.authorizeConnection(ServerConfig.revision.value), true);
    expect((await app.createAuthCallback()())?['success'], true);
    await fixtureRx(queue, 61);
    expect(queue.queueSize, 1);
    queue.onBatchClear = (_) async => throw const OfflineSaveException();
    expect(await app.clearQueue(), false);
    expect(queue.queueSize, 1);
    expect(app.errorLogEntries.last.message,
        'The queue is busy. Nothing was cleared. Try again shortly.');
    queue.onBatchClear = null;
    expect(await app.clearQueue(), true);
    expect(queue.queueSize, 0);
  });

  /// A provider with an open signed drive and two rows waiting. [batch]
  /// answers every coverage upload.
  Future<AppStateProvider> openDrive(Future<http.Response> Function() batch,
      {List<int>? uploads, bool verified = false}) async {
    final dir = await Directory.systemTemp.createTemp('signed-end-');
    Hive.init(dir.path);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    if (!verified) await personal();
    final app = await provider((_, route, body, ___) async {
      if (route == 'wardrive' && body['action'] == 'batch') {
        uploads?.add((body['data'] as List).length);
        return batch();
      }
      return reply({
        'success': true,
        'session_id': 'ZZZ-20261217-0001',
        'zone': {'code': 'ZZZ'},
        'grp_data_app_id': 0x01D0,
        'tx_allowed': true,
        'rx_allowed': true,
        'expires_at': time + 300,
        ...block(1)
      });
    }, connected: true);
    final queue = app.recordingQueue;
    await queue.init();
    expect(await app.authorizeConnection(ServerConfig.revision.value), true);
    expect((await app.createAuthCallback()())?['success'], true);
    await fixtureRx(queue, 71);
    await fixtureRx(queue, 72);
    expect(queue.queueSize, 2);
    return app;
  }

  for (final switching in [false, true]) {
    final action = switching ? 'the switch to Offline Mode' : 'Disconnect';
    test('$action with no connectivity saves the queue to Offline Sessions',
        () async {
      final uploads = <int>[];
      final app = await openDrive(
          () async => throw ConnectionNotOpened(
              "Failed host lookup: 'example.invalid'"),
          uploads: uploads);
      if (switching) {
        expect((await app.setOfflineMode(true)).success, true);
        expect(app.offlineMode, true);
      } else {
        // The save a Disconnect tap runs before it releases the session.
        expect(await app.finishOnlineUploads(), true);
      }
      // The save tried the upload, and no connection was ever opened for it.
      expect(uploads, isNotEmpty);
      expect(
          offline.sessions.single.data['pings'].map((row) => row['timestamp']),
          [71, 72]);
      expect(app.recordingQueue.queueSize, 0);
      expect(app.heldUploadCount, 0);
      expect(Hive.box<String>('drive_ended_v1').isEmpty, true);
      expect(app.errorLogEntries.map((entry) => entry.message), [
        'Upload unconfirmed. Saved 2 pending records in '
            'Settings > Data > Offline Sessions. Check the map before retrying.'
      ]);
    });
  }

  test('Disconnect tells the driver what happens to a sent, unanswered upload',
      () async {
    final app = await openDrive(() async => throw TimeoutException('lost'));
    expect(await app.finishOnlineUploads(), true);
    // Both rows were in the request that may have arrived. They are kept,
    // counted for the driver, and in no manual recording.
    expect(offline.sessions, isEmpty);
    expect(app.recordingQueue.queueSize, 0);
    expect(app.heldUploadCount, 2);
    expect(app.errorLogEntries.map((entry) => entry.message), [
      'An upload of 2 records was sent but not confirmed. They are kept on '
          'this phone, outside Offline Sessions, and checked with the server '
          'when this radio and account connect again.'
    ]);
  });

  test('a key rotation removes the unconfirmed upload and tells the driver',
      () async {
    final app = await openDrive(() async => throw TimeoutException('lost'),
        verified: true);
    expect(await app.finishOnlineUploads(), true);
    expect(app.heldUploadCount, 2);
    expect(offline.sessions, isEmpty);
    final kept = Hive.box<String>('drive_ended_v1');
    expect(kept.length, 1);
    // Enrollment schedules a separate Hive sweep. Wait for its observable
    // result so a slow disk cannot race the assertions or directory teardown.
    final cleared = Completer<void>();
    app.addListener(() {
      if (app.heldUploadCount == 0 && !cleared.isCompleted) cleared.complete();
    });
    expect((await coordinator.verifyAgain(rotate: true)).generation, 2);
    await cleared.future.timeout(const Duration(seconds: 5));
    // Nothing is left to wait for, so nothing shows as stuck.
    expect(app.heldUploadCount, 0);
    expect(kept.isEmpty, true);
    expect(offline.sessions, isEmpty);
    expect(app.errorLogEntries.map((entry) => entry.message), [
      'An upload of 2 records was sent but not confirmed. They are kept on '
          'this phone, outside Offline Sessions, and checked with the server '
          'when this radio and account connect again.',
      '2 unconfirmed records were removed. The server can no longer say '
          'whether they arrived: more than 90 days passed, or the account or '
          'the upload key of this app changed.'
    ]);
  });

  test('a session refusal that answers an upload saves its rows and says so',
      () async {
    final app = await openDrive(() async => denial(AuthStatus.sessionRevoked));
    final queue = app.recordingQueue;
    // The handler runs inside the refused upload, as it does in the app.
    api.onSessionError = (reason, message, {subReason}) =>
        app.handleSessionError(reason, message, subReason: subReason);
    await queue.forceUpload();
    expect(offline.sessions.single.data['pings'].map((row) => row['timestamp']),
        [71, 72]);
    expect(queue.queueSize, 0);
    expect(app.heldUploadCount, 0);
    final messages = [...app.errorLogEntries.map((entry) => entry.message)];
    expect(
        messages,
        contains(
            'Saved 2 pending records in Settings > Data > Offline Sessions.'));
    expect(messages, isNot(contains('Could not save pending uploads.')));
    expect(api.sessionId, isNull);
  });

  test('a drive paused by a wrong phone clock tells the driver to check it',
      () async {
    final app = await openDrive(
        () async => http.Response(
            jsonEncode({'success': false, 'reason': 'proof_invalid'}), 403,
            headers: {'date': dated(time + 600)}),
        verified: true);
    await app.recordingQueue.forceUpload();
    expect(coordinator.status, AuthStatus.proofInvalid);
    expect(coordinator.clockOff, true);
    final messages = [...app.errorLogEntries.map((entry) => entry.message)];
    expect(
        messages, contains("Uploads paused. Check the phone's date and time."));
    expect(
        messages,
        isNot(
            contains('Uploads paused. Check Settings > Installation Status.')));
  });

  test('the app answers a refused drive proof with one fresh admission',
      () async {
    final dir = await Directory.systemTemp.createTemp('signed-bound-');
    Hive.init(dir.path);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    await require();
    final calls = <String>[];
    final app = await provider((_, route, body, ___) async {
      if (route == 'wardrive') {
        calls.add('${body['action']} ${body['session_id']}');
        // The first drive stays bound to the key it was admitted under.
        if (body['session_id'] == first) return denial(AuthStatus.proofInvalid);
        return reply({
          'success': true,
          'expires_at': time + 300,
          'grp_data_app_id': 0x01D0,
          'tx_allowed': true,
          'rejected': 0
        });
      }
      calls.add('auth');
      return reply({
        'success': true,
        'session_id':
            'ZZZ-20261217-000${calls.where((call) => call == 'auth').length}',
        'zone': {'code': 'ZZZ'},
        'grp_data_app_id': 0x01D0,
        'tx_allowed': true,
        'rx_allowed': true,
        'expires_at': time + 300,
        ...block(1)
      });
    }, connected: true);
    final queue = app.recordingQueue;
    await queue.init();
    expect(await app.authorizeConnection(ServerConfig.revision.value), true);
    expect((await app.createAuthCallback()())?['success'], true);
    await fixtureRx(queue, 71);
    // The fixture has no radio link to recover over, so it admits the way
    // the connection does.
    api.onSessionExpiredRecovery = () async =>
        (await app.createAuthCallback()())?['success'] == true
            ? SessionRecoveryResult.recovered
            : SessionRecoveryResult.failed;
    await queue.forceUpload();
    expect(calls, ['auth', 'batch $first', 'auth']);
    expect(coordinator.status, isNull);
    expect(api.sessionId, second);
    expect(
        app.errorLogEntries
            .map((entry) => entry.message)
            .where((message) => message.startsWith('Uploads paused')),
        isEmpty);
    // The refused row waits for the server's record of its batch. The old
    // drive refuses that read twice, so the row is sent under the new drive.
    expect(queue.queueSize, 0);
    expect(app.heldUploadCount, 1);
    await queue.forceUpload();
    expect(calls.sublist(3), ['batch $first', 'batch $first', 'batch $second']);
    expect(queue.queueSize, 0);
    expect(app.heldUploadCount, 0);
    expect(coordinator.status, isNull);
    expect(app.errorLogEntries, isEmpty);
  });

  test('a session refusal of a retry tells the driver the upload is kept back',
      () async {
    var requests = 0;
    final app = await openDrive(() async => ++requests == 1
        ? throw TimeoutException('lost')
        : denial(AuthStatus.sessionRevoked));
    final queue = app.recordingQueue;
    api.onSessionError = (reason, message, {subReason}) =>
        app.handleSessionError(reason, message, subReason: subReason);
    await queue.forceUpload();
    expect(app.errorLogEntries, isEmpty);
    await queue.forceUpload();
    expect(requests, 2);
    // The first request may have arrived, so the refusal of its retry says
    // nothing about it. Its rows are in no manual recording.
    expect(offline.sessions, isEmpty);
    expect(queue.queueSize, 0);
    expect(app.heldUploadCount, 2);
    final messages = [...app.errorLogEntries.map((entry) => entry.message)];
    expect(
        messages,
        contains('An upload of 2 records was sent but not confirmed. They are '
            'kept on this phone, outside Offline Sessions, and checked with '
            'the server when this radio and account connect again.'));
    expect(messages, isNot(contains('Could not save pending uploads.')));
    expect(messages.where((message) => message.startsWith('Saved ')), isEmpty);
  });

  test('provider logout after admission prevents connection completion',
      () async {
    await personal();
    final app = await provider((_, __, ___, ____) async => reply({
          'success': true,
          'session_id': 'ZZZ-20261217-0001',
          'zone': {'code': 'ZZZ'},
          'grp_data_app_id': 0x01D0,
          'tx_allowed': true,
          'rx_allowed': true,
          'expires_at': time + 300
        }));
    expect(await app.authorizeConnection(ServerConfig.revision.value), true);
    final result = await app.createAuthCallback()();
    expect(result?['success'], true);
    expect(app.canCompleteConnection, true);
    expect(app.acceptConnectionStep(ConnectionStep.gpsInit), true);
    await portal.logout();
    expect(app.acceptConnectionStep(ConnectionStep.connected), false);
    expect(app.isConnected, false);
  });

  test('Go Online applies regional scope and width before allowing TX',
      () async {
    final connection = _RegionalConnection(() => api.listeningOnly);
    const zone = <String, dynamic>{
      'code': 'ZZZ',
      'wardriving_scope': 'east',
      'flood_disabled': false,
    };
    Map<String, dynamic>? admission;
    final app = await provider(
        (_, __, body, ___) async {
          admission = body;
          return http.Response(
              jsonEncode({
                'success': true,
                'session_id': 'ZZZ-20261217-0003',
                'zone': ServerConfig.isAlpha ? zone : {'code': 'ZZZ'},
                if (ServerConfig.isAlpha) ...{
                  'flood_scope': 'east',
                  'flood_disabled': false,
                  'min_flood_interval': 60,
                },
                'rx_allowed': true,
                'grp_data_app_id': 0x01D0,
                'tx_allowed': true,
                'expires_at': time + 300,
                'scopes': ['#YOW', '#OTHER'],
                'hop_bytes': 2,
                ...block(1),
              }),
              200,
              headers: {
                'date': HttpDate.format(DateTime.fromMillisecondsSinceEpoch(
                    time * 1000,
                    isUtc: true))
              });
        },
        connected: true,
        recording: true,
        connection: connection);
    if (ServerConfig.isAlpha) {
      api.zone = zone;
      await Hive.openBox('user_preferences');
      app.updatePreferences(app.preferences.copyWith(includeScopedFloods: true));
    }
    await withUpdateSource(() async {
      final result = await app.retryOnlineMode();
      expect(result.success, true, reason: result.error);
      await Future<void>.delayed(Duration.zero);
    });
    if (ServerConfig.isAlpha) {
      expect(admission!['request_flood'], isTrue);
      expect(admission!.containsKey('flood_scope'), isFalse);
      expect(app.scopedFloodsActive, isTrue);
      expect(app.scope, '#east');
    } else {
      expect(app.scope, '#YOW');
    }
    expect(connection.blockedDuringScope, isTrue);
    expect(connection.scopeKey, hasLength(16));
    expect(connection.mode, 1);
    expect(app.hopBytes, 2);
    expect(app.listeningOnly, false);
    expect(app.offlineMode, false);
  });

  test('Go Online checks the zone before closing an offline recording',
      () async {
    final app = await provider(
        (_, __, ___, ____) async => fail('no live drive'),
        connected: true,
        recording: true);
    api.inZone = false;
    final result = await app.retryOnlineMode();
    expect(result.success, false);
    expect(result.error, isNotEmpty);
    expect(api.zoneChecks, 1);
    expect(app.offlineMode, true);
    expect(api.sessionId, isNull);
  });

  for (final cancel in [false, true]) {
    test(
        'going online retries the zone check only while current (cancel=$cancel)',
        () async {
      final app = await provider((_, __, ___, ____) async => fail('no drive'),
          connected: true, recording: true);
      api.zoneOutages = 2;
      app.verificationPrompt = (failure, action, _) async {
        expect(action, VerificationAction.checkZone);
        expect(failure.status, AuthStatus.verificationUnavailable);
        if (cancel) app.cancelVerification();
        return api.zoneChecks == 1 ? StartChoice.retry : null;
      };
      final result = await app.retryOnlineMode();
      expect(result.success, false);
      expect(result.error, isNull);
      expect(api.zoneChecks, cancel ? 1 : 2);
      expect(app.offlineMode, true);
      expect(api.sessionId, isNull);
    });
  }

  for (final code in [408, 502, 504]) {
    test('HTTP $code during admission offers a connection retry', () async {
      var sends = 0;
      final app = await provider((_, __, ___, ____) async {
        sends++;
        return reply({'success': false, 'reason': 'gateway_error'}, code);
      });
      final prompts = <AuthStatus>[];
      app.verificationPrompt = (failure, action, _) async {
        expect(action, VerificationAction.connect);
        prompts.add(failure.status);
        return null;
      };
      expect(await app.authorizeConnection(ServerConfig.revision.value), true);
      final result = await app.createAuthCallback()();
      expect(result?['reason'], 'network_error');
      expect(prompts, [AuthStatus.verificationUnavailable]);
      expect(sends, 1);
      expect(api.sessionId, isNull);
    });
  }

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
        app.verificationPrompt = (failure, action, link) async {
          prompts.add(failure);
          expect(action,
              manual ? VerificationAction.upload : VerificationAction.connect);
          expect(link, status == AuthStatus.updateRequired ? androidUpdate : null);
          return null;
        };
        if (manual) {
          await offline.saveSession([
            {'type': 'RX'}
          ], deviceName: 'Radio', devicePublicKey: 'aa' * 32);
          final original = offline.sessions.single;
          final result = await withUpdateSource(
              () => app.uploadOfflineSessionWithAuth(original.filename),
              expectCheck: status == AuthStatus.updateRequired);
          expect(
              result,
              status == AuthStatus.updateRequired
                  ? OfflineUploadResult.updateRequired
                  // The prompt gave the reason. No advert advice follows.
                  : OfflineUploadResult.verificationRefused);
          expect(offline.sessions.single.source, original.source);
        } else {
          expect(
              await app.authorizeConnection(ServerConfig.revision.value), true);
          final result = await withUpdateSource(() => app.createAuthCallback()(),
              expectCheck: status == AuthStatus.updateRequired);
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
      app.verificationPrompt = (failure, action, link) async {
        prompts.add(failure.status);
        expect(action, VerificationAction.goOnline);
        expect(link,
            status == AuthStatus.updateRequired ? androidUpdate : null);
        return null;
      };
      final result = await withUpdateSource(app.retryOnlineMode,
          expectCheck: status == AuthStatus.updateRequired);
      expect(result.success, false);
      expect(prompts, [status], reason: result.error);
      expect(result.error, isNull, reason: 'Avoid a second error dialog');
      expect(sends, 1);
      expect(app.offlineMode, true);
      expect(api.sessionId, isNull);
    });
  }

  for (final timeout in [true, false]) {
    test(
        'interrupted chunk keeps the recording and offers upload retry (timeout=$timeout)',
        () async {
      final app = await provider((grant, route, body, id) async {
        if (body['reason'] == 'connect') {
          return reply({
            'success': true,
            'session_id': 'offline-20261217-0001',
            'offline_mode': true,
            'rx_allowed': true,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': false,
            'expires_at': time + 300
          });
        }
        if (body['action'] == 'offline_chunk') {
          if (timeout) throw TimeoutException('unanswered');
          return reply({'success': false, 'reason': 'gateway_error'}, 502);
        }
        return reply({'success': true});
      });
      await offline.saveSession([
        {'type': 'RX'}
      ], deviceName: 'Radio', devicePublicKey: 'aa' * 32);
      final original = offline.sessions.single;
      final prompts = <AuthStatus>[];
      app.verificationPrompt = (failure, action, _) async {
        expect(action, VerificationAction.upload);
        prompts.add(failure.status);
        return null;
      };
      expect(await app.uploadOfflineSessionWithAuth(original.filename),
          OfflineUploadResult.verificationRefused);
      expect(prompts, [AuthStatus.verificationUnavailable]);
      expect(offline.sessions.single.source, original.source);
      expect(offline.sessions.single.uploaded, false);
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
          'session_id': 'offline-20261217-0001',
          'offline_mode': true,
          'rx_allowed': true,
          'grp_data_app_id': 0x01D0,
          'tx_allowed': false,
          'expires_at': time + 300
        });
      }
      expect(body['session_id'], 'offline-20261217-0001');
      if (route == 'wardrive') {
        expect(body['batch_id'], id);
        expect(body['action'], 'offline_chunk');
        expect(body['data'], isA<String>());
        return reply({
          'success': true,
          'expires_at': time + 300,
          'placement_counts': {'ZZZ': 1},
          'too_far_region': 0,
          'rejected': 0,
          'complete': true
        });
      }
      return reply({'success': true});
    });
    await offline.saveSession([
      {'type': 'RX'}
    ], deviceName: 'Radio', devicePublicKey: 'aa' * 32);
    final original = offline.sessions.single;
    app.verificationPrompt = (failure, action, link) async {
      expect(action, VerificationAction.upload);
      expect(
          failure.retryAfter, greaterThanOrEqualTo(const Duration(seconds: 5)));
      expect(offline.sessions.single.source, original.source);
      expect(actions, ['connect']);
      time += 6;
      return StartChoice.retry;
    };
    expect(await app.uploadOfflineSession(original.filename), true);
    expect(actions, ['connect', 'connect', 'wardrive', 'disconnect']);
    expect(offline.sessions.single.uploaded, true);
    expect(api.sessionId, isNull);
  });

  for (final local in [false, true]) {
    test(
        'expired_partial_restore keeps every position and original proof local=$local',
        () async {
      final chunks = <int>[];
      final admissions = <String>[];
      final owners = <String>[];
      var replaced = false;
      Future<http.Response> send(
          Grant grant, String leg, Map body, String op) async {
        if (body['reason'] == 'disconnect') return reply({'success': true});
        expect(body.containsKey('key'), false);
        if (leg == 'auth') {
          expect(body['public_key'], 'CC' * 32);
          expect(body['ver'], 'APP-1.4.2');
          expect(body['uploader_ver'], isNot('APP-1.4.2'));
          expect(body['power_dbm'], -10);
          expect(body['recording']['opening']['power_dbm'], '-10');
          expect(body['recording']['opening']['kind'],
              local ? 'local' : 'registered');
          expect(jsonEncode(body), isNot(contains('transferId')));
          admissions.add(jsonEncode(body['recording']));
          owners.add(grant.installId);
          return reply({
            'success': true,
            'offline_mode': true,
            'session_id':
                replaced ? 'offline-20261217-0002' : 'offline-20260617-0001',
            'rx_allowed': true,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': false,
            'expires_at': time + 300
          });
        }
        expect(body['batch_id'], op);
        expect(body['action'], 'offline_chunk');
        expect(body['data'],
            offline.sessions.single.source!['bytes'][body['chunk']]);
        chunks.add(body['chunk']);
        if (body['chunk'] == 0) {
          expect(jsonDecode(body['data']).first['type'], 'SCOPES');
          return reply({
            'success': true,
            'expires_at': time + 300,
            'placement_counts': {'AAA': 49},
            'too_far_region': 1,
            'rejected': 0
          });
        }
        if (!replaced) return denial(AuthStatus.sessionExpired);
        return reply({
          'success': true,
          'expires_at': time + 300,
          'complete': true,
          'placement_counts': {'BBB': 1},
          'too_far_region': 0,
          'rejected': 0
        });
      }

      final app = await provider(send, connected: true);
      if (!local) await require();
      await offline.saveSession(
          List.generate(
              51,
              (i) => <String, dynamic>{
                    'type': i == 0
                        ? 'SCOPES'
                        : i == 2
                            ? 'DISC'
                            : 'RX',
                    'seq': i,
                    'timestamp': i + 1,
                    'altitude': 1.234,
                    'heard_repeats': 'Écho'
                  }),
          devicePublicKey: 'cc' * 32,
          deviceName: 'Saved',
          appVersion: 'APP-1.4.2',
          powerLevel: 0.0001);
      final file = offline.sessions.single;
      final bytes = jsonEncode(file.source);
      expect(await app.uploadOfflineSessionWithAuth(file.filename),
          OfflineUploadResult.partialFailure);
      expect(offline.sessions.single.pingCount, 51);
      expect(jsonEncode(offline.sessions.single.source), bytes);
      expect(offline.sessions.single.uploaded, false);
      expect(chunks, [0, 1]);
      records.clear();
      keys.clear();
      installId = b(35);
      time += 180 * 86400;
      due = time + 86400;
      replaced = true;
      await restart();
      final phone = await provider(send, restore: true);
      expect(chunks, [0, 1]);
      expect(await phone.uploadOfflineSessionWithAuth(file.filename),
          OfflineUploadResult.success);
      expect(chunks, [0, 1, 1]);
      expect(owners.first, isNot(owners.last));
      expect(admissions.first, admissions.last);
      final restored = offline.sessions.single;
      expect(jsonEncode(restored.source), bytes);
      expect(restored.placementCounts, {'AAA': 49, 'BBB': 1});
      expect(restored.tooFarRegion, 1);
      expect(restored.uploaded, true);
    });
  }

  test(
      'lost first admission reuses saved statement without old key after expiry',
      () async {
    var calls = 0;
    String? statement;
    Future<http.Response> send(
        Grant grant, String leg, Map body, String op) async {
      calls++;
      final saved = jsonEncode(offline.sessions.single.delivery['binding']);
      expect(jsonEncode(body['recording']['binding']), saved);
      if (calls == 1) {
        statement = saved;
        throw TimeoutException('lost first admission');
      }
      expect(saved, statement);
      expect(op, isNot(body['recording']['binding']['operation']['op_id']));
      return reply({
        'success': true,
        'offline_mode': true,
        'complete': true,
        'placement_counts': {'ZZZ': 1},
        'too_far_region': 0,
        'rejected': 0
      });
    }

    final app = await provider(send);
    app.verificationPrompt = (_, __, ___) async => null;
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'aa' * 32);
    final name = offline.sessions.single.filename;
    expect(await app.uploadOfflineSession(name), false);
    expect(calls, 1);
    records.clear();
    keys.clear();
    installId = b(90);
    time += 180 * 86400;
    due = time + 86400;
    await restart();
    final next = await provider(send, restore: true);
    expect(await next.uploadOfflineSession(name), true);
    expect(calls, 2);
  });

  test('only exact signed receipts acknowledge a recording', () async {
    final responses = [
      {'success': true},
      {
        'success': true,
        'complete': true,
        'expires_at': time + 300,
        'placement_counts': {'AAA': 1},
        'rejected': 0,
        'too_far_region': 0,
        'access_token': 'forbidden'
      },
      {
        'success': true,
        'complete': true,
        'expires_at': time - 1,
        'placement_counts': {},
        'rejected': 0,
        'too_far_region': 0
      },
      {
        'success': true,
        'complete': true,
        'expires_at': time + 300,
        'placement_counts': {'AAA': 2},
        'rejected': 0,
        'too_far_region': 0
      },
      {
        'success': true,
        'complete': true,
        'expires_at': time + 300,
        'placement_counts': {'AAA': 1},
        'rejected': '0',
        'too_far_region': 0
      },
      {
        'success': true,
        'expires_at': time + 300,
        'placement_counts': {'AAA': 1},
        'rejected': 0,
        'too_far_region': 0
      },
    ];
    final app = await provider((_, leg, body, op) async {
      if (body['reason'] == 'disconnect') return reply({'success': true});
      if (leg == 'auth') {
        if (responses.isEmpty) {
          return reply({
            'success': true,
            'offline_mode': true,
            'complete': true,
            'placement_counts': {'AAA': 1},
            'rejected': 0,
            'too_far_region': 0
          });
        }
        return reply({
          'success': true,
          'offline_mode': true,
          'session_id': 'offline-20261217-0001',
          'grp_data_app_id': 0x01D0,
          'tx_allowed': false,
          'rx_allowed': true,
          'expires_at': time + 300
        });
      }
      return reply(responses.removeAt(0));
    });
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final original = offline.sessions.single;
    for (var i = 0; i < 6; i++) {
      expect(await app.uploadOfflineSession(original.filename), false);
      expect(offline.sessions.single.uploaded, false);
      expect(offline.sessions.single.source, original.source);
    }
    expect(await app.uploadOfflineSession(original.filename), true);
  });

  test('registration after unknown device signs its own first operation',
      () async {
    final calls = <String>[];
    final app = await provider((_, leg, body, op) async {
      calls.add(op);
      final binding = body['recording']['binding'];
      expect(binding['operation']['op_id'], op);
      expect(offline.sessions.single.delivery['binding'], binding);
      if (body['reason'] == 'connect') {
        return reply({'success': false, 'reason': 'unknown_device'});
      }
      expect(body['reason'], 'register');
      expect(body['contact_uri'], 'saved-contact');
      expect(body['iata'], 'TEST');
      expect(body.containsKey('public_key'), false);
      return reply({
        'success': true,
        'offline_mode': true,
        'complete': true,
        'placement_counts': {'AAA': 1},
        'rejected': 0,
        'too_far_region': 0
      });
    });
    app.verificationPrompt = (_, __, ___) async => null;
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32, contactUri: 'saved-contact');
    expect(
        await app.uploadOfflineSession(offline.sessions.single.filename), true);
    expect(calls.toSet(), hasLength(2));
  });

  if (ServerConfig.isAlpha) {
    test('an offline receipt after restart updates only the original drive', () async {
      final first = await provider((_, __, ___, ____) async => fail('offline'));
      final at = DateTime.utc(2027, 1, 1);
      NoiseFloorSession drive(String id) => NoiseFloorSession(
          id: id, startTime: at, endTime: at, mode: 'passive',
          activity: {'grid': 100, 'cells': {'a': 2}, 'zoneNames': {'AAA': 'First'}});
      final original = drive('00112233-4455-6677-8899-aabbccddeeff');
      final later = drive('12345678-abcd-ef01-abcd-012345678901');
      first.verificationPrompt = (_, __, ___) async => null;
      await offline.saveSession([
        {'type': 'RX'},
        {'type': 'ADVERT', 'packet': '00', 'drive_ref': original.driveRef}
      ], devicePublicKey: 'ab' * 32);
      final name = offline.sessions.single.filename;
      await restart();
      var chunks = 0;
      final app = await provider((_, leg, body, op) async {
        if (body['reason'] == 'disconnect') return reply({'success': true});
        if (leg == 'auth') {
          return reply({
            'success': true, 'offline_mode': true, 'grp_data_app_id': 0x01D0,
            'tx_allowed': false, 'rx_allowed': true, 'expires_at': time + 300,
            'session_id': 'offline-20261217-0001',
          });
        }
        chunks++;
        expect(jsonDecode(body['data'])[1]['drive_ref'], original.driveRef);
        return reply({
          'success': true, 'complete': true, 'expires_at': time + 300,
          'placement_counts': {'AAA': 1}, 'too_far_region': 0, 'rejected': 0,
          'advert_summary': {'received': 1, 'accepted': 1, 'duplicates': 0,
            'rejected': 0, 'errors': 0},
          'regional_discoveries': [
            {'drive_ref': original.driveRef, 'region': 'AAA', 'count': 1},
            {'drive_ref': later.driveRef, 'region': 'AAA', 'count': 2},
          ],
        });
      }, restore: true);
      final sample = buildStoreCaptureSample(newest: at, repeaters: []);
      sample.sessions..clear()..addAll([later, original]);
      app.applyStoreCaptureSample(sample);
      expect(await app.uploadOfflineSession(name), isTrue);
      expect(chunks, 1);
      expect(original.activity!['regions']['AAA'], {'name': 'First', 'count': 1});
      expect(later.activity!.containsKey('regions'), isFalse);
      expect(original.coverage!.totals, {2: 1});
    });
  }

  test('saved adverts retry processing failures and require matching totals',
      () async {
    var chunks = 0;
    final app = await provider((_, leg, body, op) async {
      if (body['reason'] == 'disconnect') return reply({'success': true});
      if (leg == 'auth') {
        return reply({
          'success': true,
          'offline_mode': true,
          'grp_data_app_id': 0x01D0,
          'tx_allowed': false,
          'rx_allowed': true,
          'expires_at': time + 300,
          'session_id': 'offline-20261217-0001',
        });
      }
      chunks++;
      if (chunks == 1) {
        return http.Response('', 503, headers: {'retry-after': '5'});
      }
      expect(jsonDecode(body['data']), offline.sessions.single.data['pings']);
      return reply({
        'success': true,
        'complete': true,
        'expires_at': time + 300,
        'placement_counts': {'AAA': 1},
        'too_far_region': 0,
        'rejected': 0,
        if (chunks > 2)
          'advert_summary': {
            'received': 1,
            'accepted': 1,
            'duplicates': 0,
            'rejected': 0,
            'errors': 0
          }
      });
    });
    await offline.saveSession([
      {'type': 'RX'},
      {'type': 'ADVERT', 'packet': '00'}
    ], devicePublicKey: 'ab' * 32);
    final name = offline.sessions.single.filename;
    expect(await app.uploadOfflineSession(name), false);
    expect(chunks, 1);
    expect(offline.sessions.single.uploaded, false);
    time += 6;
    expect(await app.uploadOfflineSession(name), false);
    expect(chunks, 2);
    expect(await app.uploadOfflineSession(name), true);
    expect(chunks, 3);
  });

  test('missing first key is local recovery, never a new legacy file',
      () async {
    final app =
        await provider((_, __, ___, ____) async => fail('no mapping send'));
    app.verificationPrompt = (_, __, ___) async => null;
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final file = offline.sessions.single;
    keys.remove(file.source!['alias']);
    expect(await app.uploadOfflineSessionWithAuth(file.filename),
        OfflineUploadResult.localOnly);
    expect(offline.sessions.single.source, file.source);
    expect(store.state!.pendingOperation, isNull);
    expect(coordinator.keyMissing, false);
  });

  test('interrupted native final uses original bytes after enrollment',
      () async {
    await provider((_, __, ___, ____) async => fail('no mapping send'));
    interruptFinal = true;
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final draft = offline.sessions.single;
    expect(draft.source!['stage'], 'final');
    interruptFinal = false;
    await require();
    await restart();
    final next = mobile();
    await next.init();
    final sealed = await next.finishRecording(next.sessions.single);
    expect(sealed.source!['stage'], 'sealed');
    for (final key in ['opening', 'alias', 'manifest_hash', 'final', 'bytes']) {
      expect(sealed.source![key], draft.source![key]);
    }
  });

  test('uncommitted expired statement needs rejection before a fresh binding',
      () async {
    final bindings = <String>[];
    final app = await provider((_, __, body, op) async {
      final statement = body['recording']['binding'];
      bindings.add(jsonEncode(statement));
      if (bindings.length == 1) throw TimeoutException('lost');
      if (bindings.length == 2) return denial(AuthStatus.proofInvalid);
      expect(statement['operation']['op_id'], op);
      return reply({
        'success': true,
        'offline_mode': true,
        'complete': true,
        'placement_counts': {'ZZZ': 1},
        'too_far_region': 0,
        'rejected': 0
      });
    });
    app.verificationPrompt = (_, __, ___) async => null;
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final name = offline.sessions.single.filename;
    expect(await app.uploadOfflineSession(name), false);
    time += 121;
    expect(await app.uploadOfflineSession(name), false);
    expect(bindings[0], bindings[1]);
    await coordinator.verifyAgain();
    expect(await app.uploadOfflineSession(name), true);
    expect(bindings.last, isNot(bindings.first));
  });

  test('a restored drive needs its saved statement even if the alias survives',
      () async {
    var sends = 0;
    final app = await provider((_, __, ___, ____) async {
      sends++;
      throw TimeoutException('lost');
    });
    app.verificationPrompt = (_, __, ___) async => null;
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final name = offline.sessions.single.filename;
    expect(await app.uploadOfflineSession(name), false);
    final rows = (await recordingDisk.read())!;
    final record = jsonDecode(rows.last);
    record.remove('deliveryV1');
    rows.last = jsonEncode(record);
    await recordingDisk.write(rows);
    final next = await provider(
        (_, __, ___, ____) async => fail('missing proof'),
        restore: true);
    expect(await next.uploadOfflineSessionWithAuth(name),
        OfflineUploadResult.localOnly);
    expect(sends, 1);
  });

  test('lost preferences after successful save cannot lose the drive',
      () async {
    await provider((_, __, ___, ____) async => fail('offline'));
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final saved = offline.sessions.single;
    SharedPreferences.setMockInitialValues({});
    await provider((_, __, ___, ____) async => fail('offline'), restore: true);
    expect(offline.sessions.single.source, saved.source);
  });

  test('unreadable recording journal keeps its files and does not stop startup',
      () async {
    await provider((_, __, ___, ____) async => fail('offline'));
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final copies = [
      for (final name in ['recordings', 'mirror'])
        File('${recordingsDir.path}/$name')
    ];
    // A newer container, then damage to both copies. Neither may be parsed
    // as rows, replaced by an empty list or allowed to end startup.
    final newer = jsonEncode(
        {'format': 2, 'generation': 9, 'rows': [], 'legacy_transfers': []});
    for (final damaged in [
      '${authDigest(utf8.encode(newer))}\n$newer',
      'damaged'
    ]) {
      for (final copy in copies) {
        await copy.writeAsString(damaged, flush: true);
      }
      final app = await provider((_, __, ___, ____) async => fail('offline'),
          restore: true, open: false);
      await app.openSavedDrives();
      expect(app.offlineSessions, isEmpty);
      expect(app.errorLogEntries.last.message, contains('Saved drives'));
      await expectLater(
          offline.saveSession([
            {'type': 'RX'}
          ], devicePublicKey: 'ab' * 32),
          throwsA(isA<OfflineSaveException>()));
      for (final copy in copies) {
        expect(await copy.readAsString(), damaged);
      }
    }
  });

  for (final httpStatus in [429, 503]) {
    test('binding challenge backoff survives restart HTTP $httpStatus',
        () async {
      final app =
          await provider((_, __, ___, ____) async => fail('no dispatch'));
      app.verificationPrompt = (_, __, ___) async => null;
      await offline.saveSession([
        {'type': 'RX'}
      ], devicePublicKey: 'ab' * 32);
      await require();
      var prompts = 0;
      app.verificationPrompt =
          (_, __, ___) async => prompts++ == 0 ? StartChoice.retry : null;
      challengeReply =
          http.Response('', httpStatus, headers: {'retry-after': '90'});
      expect(await app.uploadOfflineSession(offline.sessions.single.filename),
          false);
      expect(coordinator.retryAfter,
          greaterThanOrEqualTo(const Duration(seconds: 90)));
      expect(store.state!.pendingOperation, isNull);
      expect(prompts, 1);
      await restart();
      expect(coordinator.retryAfter,
          greaterThanOrEqualTo(const Duration(seconds: 90)));
      await expectLater(require(), throwsA(isA<GrantFailure>()));
    });
  }
  test('process_killed_mid_chunk restarts after dispatch and after receipt',
      () async {
    var dispatches = 0, credits = 0;
    String? first;
    final accepted = <String>{};
    Future<http.Response> peer(
        Grant g, String route, Map body, String op) async {
      if (body['reason'] == 'disconnect') return reply({'success': true});
      if (route == 'auth') {
        return reply({
          'success': true,
          'offline_mode': true,
          'session_id': 'offline-20261217-0001',
          'grp_data_app_id': 0x01D0,
          'tx_allowed': false,
          'rx_allowed': true,
          'expires_at': time + 300
        });
      }
      final wire = jsonEncode([op, body]);
      first ??= wire;
      expect(wire, first);
      expect((await recordingDisk.read())!.last, contains(op));
      dispatches++;
      if (accepted.add(wire)) credits++;
      if (dispatches == 1) throw TimeoutException('lost commit reply');
      return reply({
        'success': true,
        'expires_at': time + 300,
        'complete': true,
        'placement_counts': {'AAA': 1},
        'too_far_region': 0,
        'rejected': 0
      });
    }

    final app = await provider(peer);
    app.verificationPrompt = (_, __, ___) async => null;
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final file = offline.sessions.single;
    final digest = (await RecordingManifest.seal(file)).digest;
    expect(await app.uploadOfflineSession(file.filename), false);
    expect(dispatches, 1);
    time += 5;
    await restart();
    final retry = await provider(peer, restore: true);
    recordingDisk.interruptBefore = (row) => row['uploaded'] == true;
    expect(await retry.uploadOfflineSessionWithAuth(file.filename),
        OfflineUploadResult.storageError);
    expect(dispatches, 2);
    time += 5;
    await restart();
    final again = await provider(peer, restore: true);
    expect(
        (await RecordingManifest.seal(offline.sessions.single)).digest, digest);
    expect(await again.uploadOfflineSession(file.filename), true);
    expect(dispatches, 3);
    expect(credits, 1);
    expect(offline.sessions.single.source, file.source);
  });

  test('interrupted receipts reconcile across three boots and fresh sessions',
      () async {
    var admissions = 0;
    final requests = <int>[];
    final operations = <String>{};
    final accepted = <int, String>{};
    Future<http.Response> sender(
        Grant grant, String route, Map body, String operation) async {
      if (body['reason'] == 'disconnect') return reply({'success': true});
      if (route == 'auth') {
        admissions++;
        if (accepted.length == 2) {
          return reply({
            'success': true,
            'offline_mode': true,
            'complete': true,
            'placement_counts': {'AAA': 51},
            'too_far_region': 0,
            'rejected': 0
          });
        }
        return reply({
          'success': true,
          'offline_mode': true,
          'session_id': 'offline-20261217-000$admissions',
          'grp_data_app_id': 0x01D0,
          'tx_allowed': false,
          'rx_allowed': true,
          'expires_at': time + 300
        });
      }
      expect(body['session_id'], 'offline-20261217-000$admissions');
      expect(operations.add(operation), true);
      final index = body['chunk'] as int;
      final data = body['data'] as String;
      requests.add(index);
      expect(accepted.putIfAbsent(index, () => data), data);
      if (admissions == 1) throw TimeoutException('lost acknowledgement');
      return reply({
        'success': true,
        'expires_at': time + 300,
        if (accepted.length == 2) 'complete': true,
        'placement_counts': {'AAA': (jsonDecode(data) as List).length},
        'too_far_region': 0,
        'rejected': 0
      });
    }

    final app = await provider(sender);
    app.verificationPrompt = (_, __, ___) async => null;
    await offline.saveSession(
        List.generate(51, (i) => {'type': 'RX', 'seq': i}),
        devicePublicKey: 'ab' * 32);
    final file = offline.sessions.single;
    expect(await app.uploadOfflineSession(file.filename), false);
    await restart();
    time += 300;
    final next = await provider(sender, restore: true);
    recordingDisk.interruptBefore = (row) => row['uploaded'] == true;
    expect(await next.uploadOfflineSessionWithAuth(file.filename),
        OfflineUploadResult.storageError);
    expect(offline.sessions.single.delivery['receipts'].keys, ['0']);
    await restart();
    time += 300;
    final last = await provider(sender, restore: true);
    expect(await last.uploadOfflineSession(file.filename), true);
    expect(requests, [0, 0, 1]);
    expect(accepted.length, 2);
    expect(offline.sessions.single.placementCounts, {'AAA': 51});
    expect(offline.sessions.single.source, file.source);
  });

  test(
      'first admission stopped before dispatch uses the persisted signed operation',
      () async {
    var calls = 0;
    late String frozen;
    Future<http.Response> peer(
        Grant grant, String route, Map body, String op) async {
      calls++;
      final proof = body['recording'];
      final binding = proof['binding'];
      final operation = binding['operation'];
      final challenge = binding['challenge'];
      if (op != operation['op_id'] ||
          challenge['expires_at'] <= time ||
          challenge['install_id_or_empty'] != grant.installId ||
          challenge['generation'] != grant.generation ||
          challenge['requested_scope'] != 'mapping' ||
          operation['manifest_hash'] != body['manifest_hash'] ||
          operation['recording_id'] != body['recording_id'] ||
          operation['recording_key_thumbprint'] !=
              PublicJwk.fromJson(proof['jwk']).thumbprint ||
          grant.provider.wire != challenge['provider'] ||
          binding['request_key_thumbprint'] !=
              PublicJwk.fromJson(keys[grant.keyAlias]!.cast()).thumbprint) {
        return denial(AuthStatus.proofInvalid);
      }
      final evidence = authControlBytes({
        ...Map<String, Object>.from(challenge),
        'operation_hash': authDigest(authControlBytes(operation)),
        'request_key_thumbprint': binding['request_key_thumbprint'],
      });
      final control = RecordingManifest.finalControl(
          proof['opening'], (proof['chunks'] as List).cast<RecordingFields>());
      if (!FixtureSigner.valid(proof['jwk'], evidence, binding['signature']) ||
          !FixtureSigner.valid(proof['jwk'], authControlBytes(proof['opening']),
              proof['opening_signature']) ||
          !FixtureSigner.valid(
              proof['jwk'], authControlBytes(control), proof['signature']) ||
          body['manifest_hash'] != authDigest(authControlBytes(control)) ||
          jsonEncode(body) != frozen) {
        return denial(AuthStatus.proofInvalid);
      }
      return reply({
        'success': true,
        'offline_mode': true,
        'complete': true,
        'placement_counts': {'AAA': 1},
        'too_far_region': 0,
        'rejected': 0
      });
    }

    final app = await provider(peer);
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final name = offline.sessions.single.filename;
    recordingDisk.interruptAfter =
        (row) => row['deliveryV1']?['admission'] != null;
    expect(await app.uploadOfflineSessionWithAuth(name),
        OfflineUploadResult.storageError);
    expect(calls, 0);
    frozen = jsonDecode((await recordingDisk.read())!.last)['deliveryV1']
        ['admission']['body'];
    time += 11;
    await restart();
    final retry = await provider(peer, restore: true);
    expect(await retry.uploadOfflineSession(name), true);
    expect(calls, 1);
  });

  test('changed timestamp retries the exact uncertain first operation',
      () async {
    final sent = <String>[];
    Future<http.Response> peer(
        Grant grant, String leg, Map body, String op) async {
      sent.add(jsonEncode([op, body]));
      if (sent.length == 1) throw TimeoutException('uncommitted');
      if (body['recording']['binding']['operation']['op_id'] != op) {
        return denial(AuthStatus.proofInvalid);
      }
      return reply({
        'success': true,
        'offline_mode': true,
        'complete': true,
        'placement_counts': {'ZZZ': 1},
        'too_far_region': 0,
        'rejected': 0
      });
    }

    final app = await provider(peer);
    app.verificationPrompt = (_, __, ___) async => null;
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final name = offline.sessions.single.filename;
    expect(await app.uploadOfflineSession(name), false);
    time += 12;
    await restart();
    final retry = await provider(peer, restore: true);
    retry.verificationPrompt = (_, __, ___) async => null;
    expect(await retry.uploadOfflineSession(name), true);
    expect(sent[0], sent[1]);
  });

  // The server refuses an admission whose coordinates are more than a
  // minute behind its clock, before the signed handler sees the request.
  http.Response? clockGate(Map body) =>
      time - (body['coords']['timestamp'] as int) > 60
          ? reply({'success': false, 'reason': 'clock_skew'}, 403)
          : null;

  for (final committed in [false, true]) {
    test(
        'a first admission replayed past the clock gate keeps its operation committed=$committed',
        () async {
      final sent = <(String, Map)>[];
      var refused = 0;
      Future<http.Response> peer(
          Grant grant, String leg, Map body, String op) async {
        final gate = clockGate(body);
        if (gate != null) {
          refused++;
          return gate;
        }
        sent.add((op, jsonDecode(jsonEncode(body)) as Map));
        if (sent.length == 1) throw TimeoutException('unanswered');
        final statement = body['recording']['binding']['operation']['op_id'];
        if (committed) {
          // The first arrival was recorded. Its operation accepts only the
          // same bytes. Another operation finds the receipt by statement.
          if (op == sent[0].$1) {
            return jsonEncode(body) == jsonEncode(sent[0].$2)
                ? reply({'success': false, 'reason': 'unexpected'}, 500)
                : denial(AuthStatus.operationConflict);
          }
          if (statement != sent[0].$1) return denial(AuthStatus.proofInvalid);
        } else if (statement != op) {
          return denial(AuthStatus.proofInvalid);
        }
        return reply({
          'success': true,
          'offline_mode': true,
          'complete': true,
          'placement_counts': {'ZZZ': 1},
          'too_far_region': 0,
          'rejected': 0
        });
      }

      final app = await provider(peer);
      app.verificationPrompt = (_, __, ___) async => null;
      await offline.saveSession([
        {'type': 'RX'}
      ], devicePublicKey: 'ab' * 32);
      final name = offline.sessions.single.filename;
      expect(await app.uploadOfflineSession(name), false);
      time += 70;
      await restart();
      final retry = await provider(peer, restore: true);
      retry.verificationPrompt = (_, __, ___) async => null;
      expect(await retry.uploadOfflineSession(name), true);
      // The stale coordinates never go out again, so the gate never trips.
      expect(refused, 0);
      expect(sent.length, committed ? 3 : 2);
      expect(sent[1].$1, sent[0].$1);
      expect(sent[1].$2['coords']['timestamp'], time);
      expect(
          {...sent[1].$2}..remove('coords'), {...sent[0].$2}..remove('coords'));
      if (committed) {
        expect(sent[2].$1, isNot(sent[0].$1));
        expect(sent[2].$2['recording'], sent[0].$2['recording']);
        expect(sent[2].$2['coords']['timestamp'], time);
      }
    });
  }

  test('a first admission replayed inside the clock gate is byte identical',
      () async {
    final sent = <String>[];
    var refused = 0;
    Future<http.Response> peer(
        Grant grant, String leg, Map body, String op) async {
      if (clockGate(body) case final gate?) {
        refused++;
        return gate;
      }
      sent.add(jsonEncode([op, body]));
      if (sent.length == 1) throw TimeoutException('unanswered');
      return reply({
        'success': true,
        'offline_mode': true,
        'complete': true,
        'placement_counts': {'ZZZ': 1},
        'too_far_region': 0,
        'rejected': 0
      });
    }

    final app = await provider(peer);
    app.verificationPrompt = (_, __, ___) async => null;
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final name = offline.sessions.single.filename;
    expect(await app.uploadOfflineSession(name), false);
    time += 40;
    await restart();
    final retry = await provider(peer, restore: true);
    retry.verificationPrompt = (_, __, ___) async => null;
    expect(await retry.uploadOfflineSession(name), true);
    expect(refused, 0);
    expect(sent[1], sent[0]);
  });

  for (final terminal in [true, false]) {
    test(
        'a maintenance notice on a ${terminal ? "terminal" : "chunk"} reply keeps the receipt',
        () async {
      const notice = {
        'maintenance': true,
        'maintenance_message': 'Back soon',
        'maintenance_url': 'https://status.example.invalid/'
      };
      Future<http.Response> peer(
          Grant grant, String leg, Map body, String op) async {
        if (body['reason'] == 'disconnect') return reply({'success': true});
        if (leg == 'auth') {
          return reply(terminal
              ? {
                  'success': true,
                  'offline_mode': true,
                  'complete': true,
                  'placement_counts': {'ZZZ': 1},
                  'too_far_region': 0,
                  'rejected': 0,
                  ...notice
                }
              : {
                  'success': true,
                  'offline_mode': true,
                  'session_id': 'offline-20261217-0001',
                  'grp_data_app_id': 0x01D0,
                  'tx_allowed': false,
                  'rx_allowed': true,
                  'expires_at': time + 300
                });
        }
        return reply({
          'success': true,
          'expires_at': time + 300,
          'complete': true,
          'placement_counts': {'ZZZ': 1},
          'too_far_region': 0,
          'rejected': 0,
          ...notice
        });
      }

      final app = await provider(peer);
      app.verificationPrompt = (_, __, ___) async => null;
      await offline.saveSession([
        {'type': 'RX'}
      ], devicePublicKey: 'ab' * 32);
      final name = offline.sessions.single.filename;
      expect(await app.uploadOfflineSession(name), true);
      expect(offline.sessions.single.placementCounts, {'ZZZ': 1});
      expect(app.maintenanceMode, true);
      expect(app.maintenanceMessage, 'Back soon');
    });
  }

  test('a malformed maintenance notice is not taken as a receipt', () async {
    final app = await provider((_, __, ___, ____) async => reply({
          'success': true,
          'offline_mode': true,
          'complete': true,
          'placement_counts': {'ZZZ': 1},
          'too_far_region': 0,
          'rejected': 0,
          'maintenance': 'yes'
        }));
    app.verificationPrompt = (_, __, ___) async => null;
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    expect(await app.uploadOfflineSession(offline.sessions.single.filename),
        false);
    expect(offline.sessions.single.placementCounts, isNot({'ZZZ': 1}));
    expect(app.maintenanceMode, false);
  });

  test('failed binding checkpoint sends nothing until Retry save and Upload',
      () async {
    SharedPreferences.setMockInitialValues({});
    var sends = 0;
    final app = await provider((_, __, body, op) async {
      sends++;
      expect(offline.sessions.single.delivery['binding'],
          body['recording']['binding']);
      return reply({
        'success': true,
        'offline_mode': true,
        'complete': true,
        'placement_counts': {'AAA': 1},
        'too_far_region': 0,
        'rejected': 0
      });
    }, restore: true);
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    final file = offline.sessions.single;
    recordingDisk.refuse = true;
    expect(await app.uploadOfflineSessionWithAuth(file.filename),
        OfflineUploadResult.storageError);
    expect(sends, 0);
    recordingDisk.refuse = false;
    await offline.retryPendingSave();
    expect(sends, 0);
    expect(await app.uploadOfflineSession(file.filename), true);
    expect(sends, 1);
  });

  test('a previous failed snapshot cannot acknowledge a different buffer',
      () async {
    SharedPreferences.setMockInitialValues({});
    final app = await provider((_, __, ___, ____) async => fail('offline'),
        connected: true, recording: true, restore: true);
    await fixtureRx(app.recordingQueue, 1);
    final old = offline.sessions.single;
    recordingDisk.refuse = true;
    await expectLater(
        offline.updateCurrentSession([
          ...app.recordingQueue.getOfflinePingsSnapshot(),
          {'type': 'DISC'}
        ], devicePublicKey: old.devicePublicKey),
        throwsA(isA<OfflineSaveException>()));
    expect(await app.finishRecording(), false);
    expect(app.recordingQueue.offlinePingCount, 1);
  });

  test('malformed recording admission cannot claim a live session', () async {
    final app = await provider((_, __, ___, ____) async => reply({
          'success': true,
          'offline_mode': true,
          'session_id': 'ZZZ-20261217-0001',
          'rx_allowed': true,
          'grp_data_app_id': 0x01D0,
          'tx_allowed': false,
          'expires_at': time + 300
        }));
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32);
    expect(await app.uploadOfflineSession(offline.sessions.single.filename),
        false);
    expect(api.installation!.ownerFor('ZZZ-20261217-0001', 'ab' * 32), isNull);
  });

  test('provider checkpoints the first RX and seals only at Stop', () async {
    final app = await provider((_, __, ___, ____) async => fail('offline'),
        connected: true, recording: true);
    await fixtureRx(app.recordingQueue, 1);
    final snapshot = offline.sessions.single;
    expect(snapshot.source!['stage'], 'capturing');
    await fixtureRx(app.recordingQueue, 2);
    expect(await app.finishRecording(), true);
    final saved = offline.sessions.single;
    expect(saved.source!['stage'], 'sealed');
    expect(saved.source!['opening'], snapshot.source!['opening']);
    expect(saved.pingCount, 2);
    expect(exchanges, isEmpty);
  });

  test(
      'first_launch_no_network and reconnect_only keep the local proof until Upload',
      () async {
    var uploads = 0;
    final app = await provider((grant, route, body, id) async {
      uploads++;
      expect(route, 'auth');
      final binding = body['recording']['binding'];
      expect(binding['challenge']['requested_scope'], 'mapping');
      expect(binding['operation']['op_id'], id);
      expect(offline.sessions.single.delivery['binding'], binding);
      expect(store.state!.pendingOperation, isNull);
      return reply({
        'success': true,
        'offline_mode': true,
        'complete': true,
        'placement_counts': {'AAA': 1},
        'too_far_region': 0,
        'rejected': 0
      });
    });
    await offline.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'ab' * 32, appVersion: 'APP-1.4.2');
    final file = offline.sessions.single;
    expect(file.source!['stage'], 'sealed');
    expect(file.source!['opening']['kind'], 'local');
    expect(exchanges, isEmpty);
    await require();
    expect(uploads, 0);
    expect(await app.uploadOfflineSessionWithAuth(file.filename),
        OfflineUploadResult.success);
    expect(uploads, 1);
    expect(offline.sessions.single.placementCounts, {'AAA': 1});
    expect(api.sessionId, isNull);
  });

  if (ServerConfig.isAlpha) {
    test('optional Alpha publication leaves an active drive connected', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const id = 'ZZZ-20261217-0001';
      final app = await provider((_, __, ___, ____) async => reply({
            'success': true,
            'session_id': id,
            'zone': {'code': 'ZZZ'},
            'grp_data_app_id': 0x01D0,
            'tx_allowed': true,
            'rx_allowed': true,
            'expires_at': time + 300
          }));
      app.verificationPrompt = (_, __, ___) async => fail('no prompt');
      expect(await app.authorizeConnection(ServerConfig.revision.value), true);
      expect((await app.createAuthCallback()())?['success'], true);
      final response = Completer<http.Response>();
      var checks = 0;
      await http.runWithClient(() async {
        expect(app.acceptConnectionStep(ConnectionStep.connected), true);
        expect(app.alphaUpdate, isNull);
        response.complete(reply({
          'android': {
            'version': '1.6.0',
            'build_epoch': 1999999999,
            'url': alphaApk,
          }
        }));
        await Future<void>.delayed(Duration.zero);
        expect(app.alphaUpdate?.label, 'Download Alpha APK');
        expect(app.acceptConnectionStep(ConnectionStep.connected), true);
        expect(checks, 1);
      }, () => MockClient((request) {
        checks++;
        return response.future;
      }));
      expect(app.appUpdateRequirement, isNull);
      expect(app.isConnected, true);
      expect(api.sessionId, id);
    });

    for (final target in [TargetPlatform.android, TargetPlatform.iOS]) {
      test('Alpha keeps the saved drive on refusal and retries once on Dev ($target)',
          () async {
        debugDefaultTargetPlatformOverride = target;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        platform = target == TargetPlatform.android
            ? AuthPlatform.android
            : AuthPlatform.ios;
        await restart();
        var attempts = 0;
        Future<http.Response> send(Grant grant, String route,
            Map<String, dynamic> body, String id) async {
          expect(store.server, ServerEnvironment.dev);
          expect(route, 'auth');
          if (++attempts == 1) return denial(AuthStatus.updateRequired);
          return reply({
            'success': true,
            'offline_mode': true,
            'complete': true,
            'placement_counts': {'AAA': 1},
            'too_far_region': 0,
            'rejected': 0
          });
        }

        final app = await provider(send);
        await require();
        app.installerStoreReader = () async => fail('no store fallback');
        app.verificationPrompt = (_, __, ___) async => fail('duplicate prompt');
        await offline.saveSession([
          {'type': 'RX'}
        ], deviceName: 'Radio', devicePublicKey: 'aa' * 32);
        final original = offline.sessions.single;
        final updates = <AppUpdateRequirement>[];
        final url = target == TargetPlatform.android ? alphaApk : alphaFlight;
        final result = await withUpdateSource(() =>
            app.uploadOfflineSessionWithAuth(original.filename,
                onUpdateRequired: updates.add));
        expect(result, OfflineUploadResult.updateRequired);
        expect(updates.single.link?.uri.toString(), url);
        expect(offline.sessions.single.source, original.source);
        expect(attempts, 1);
        // Only an updated installation can resume this held recording.
        build = 'two';
        await restart();
        final updated = await provider(send, restore: true);
        expect(attempts, 1);
        expect(await updated.uploadOfflineSessionWithAuth(original.filename),
            OfflineUploadResult.success);
        expect(attempts, 2);
        expect(offline.sessions.single.placementCounts, {'AAA': 1});
      });
    }
  }

  test('a saved update takes the channel route exactly once', () async {
    final app = await provider(
        (_, __, ___, ____) async => denial(AuthStatus.updateRequired));
    await offline.saveSession([
      {'type': 'RX'}
    ], deviceName: 'Radio', devicePublicKey: 'aa' * 32);
    final original = offline.sessions.single;
    final updates = <AppUpdateRequirement>[];
    app.verificationPrompt = (_, __, ___) async => fail('duplicate prompt');
    final result = await withUpdateSource(
        () => app.uploadOfflineSessionWithAuth(original.filename,
            onUpdateRequired: updates.add),
        published: false);
    expect(result, OfflineUploadResult.updateRequired);
    // A missing Alpha publication never sends the user to a public store.
    expect(updates.single.link, ServerConfig.isAlpha ? null : StoreLinks.playStore);
    expect(offline.sessions.single.source, original.source);
  });

  for (final cancel in [false, true]) {
    test('late admission offline choice after cancel=$cancel', () async {
      final app = await provider((_, __, ___, ____) async =>
          denial(AuthStatus.verificationUnavailable));
      final presented = Completer<void>(), choice = Completer<StartChoice>();
      app.verificationPrompt = (_, action, __) async {
        expect(action, VerificationAction.connect);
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
          'session_id':
              payload['offline_mode'] == true ? 'saved' : 'ZZZ-20261217-0001',
          'zone': {'code': 'ZZZ'},
          'grp_data_app_id': 0x01D0,
          'tx_allowed': true,
          'rx_allowed': true,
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
    app.verificationPrompt = (failure, action, _) async {
      prompts.add(failure.status);
      expect(action, VerificationAction.connect);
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
      return reply({
        'success': true,
        'session_id': 'ZZZ-20261217-0001',
        'zone': {'code': 'ZZZ'},
        'grp_data_app_id': 0x01D0,
        'tx_allowed': true,
        'rx_allowed': true,
        'expires_at': time + 300
      });
    });
    expect(await app.authorizeConnection(ServerConfig.revision.value), true);
    var prompts = 0;
    app.verificationPrompt = (failure, action, _) async {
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
    expect(api.sessionId, 'ZZZ-20261217-0001');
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
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    await tester.pumpAndSettle();
    final action = find.text(devUploadReauth);
    expect(action, findsOneWidget);
    expect(find.textContaining(ServerConfig.isAlpha
        ? 'Install a newer MeshMapper Alpha'
        : 'Update MeshMapper'), findsOneWidget);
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
    expect(find.text(devUploadReauth), findsNothing);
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
          value: app,
          child: const MaterialApp(home: InstallationStatusPage())));
      await tester.pumpAndSettle();
      final action = find.text(devUploadReauth);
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
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    await tester.pumpAndSettle();
    final change = find.text('Change upload account to @second');
    expect(change, findsOneWidget);
    expect(find.text(devUploadReauth), findsOneWidget);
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

  for (final entry in {
    'bootloader_unlocked': 'bootloader is unlocked',
    'os_unrecognized': 'signing key for this version of Android',
    'boot_unsupported': 'supported boot state',
    'app_signer_unrecognized': 'key that signed this copy',
    'unexpected detail': 'This installation could not be verified',
  }.entries) {
    testWidgets('Installation Status explains ${entry.key}', (tester) async {
      final app = (await tester.runAsync(() async {
        respond = (_) => http.Response(
            denial(AuthStatus.verificationUnsupported).body, 403,
            headers: {'x-mm-verification-detail': entry.key});
        await expectLater(require(), failed);
        return provider((_, __, ___, ____) async => fail('no drive'));
      }))!;
      await tester.pumpWidget(ChangeNotifierProvider.value(
          value: app,
          child: const MaterialApp(home: InstallationStatusPage())));
      await tester.pumpAndSettle();
      expect(find.textContaining(entry.value), findsOneWidget);
      expect(find.textContaining(entry.key), findsNothing);
      expect(find.text('Request personal uploads'), findsOneWidget);
      expect(starts, isEmpty);
    });
  }

  test('older replies cannot inherit another check’s explanation', () async {
    FlutterSecureStorage.setMockInitialValues({
      'verification_detail_${store.server.name}':
          'check.other:bootloader_unlocked',
    });
    await unsupported();
    await restart();
    await Future<void>.delayed(Duration.zero);
    expect(coordinator.status, AuthStatus.verificationUnsupported);
    expect(coordinator.verificationDetail, isNull);
  });

  test('automatic failure detail survives restart and clears on approval',
      () async {
    FlutterSecureStorage.setMockInitialValues({});
    respond = (_) => http.Response(
        denial(AuthStatus.verificationUnsupported).body, 403,
        headers: {'x-mm-verification-detail': 'bootloader_unlocked'});
    await expectLater(require(), failed);
    expect(coordinator.verificationDetail, VerificationDetail.bootloader);
    await restart();
    await Future<void>.delayed(Duration.zero);
    expect(coordinator.verificationDetail, VerificationDetail.bootloader);
    respond = null;
    await coordinator.beginConsent(AuthPurpose.portalConsent);
    await callback();
    expect((await require()).provider, AuthProvider.portal);
    expect(coordinator.verificationDetail, isNull);
  });

  testWidgets('approved uploads show the owner and keep maintenance in a menu',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final app = (await tester.runAsync(() async {
      await personal();
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    await tester.pumpAndSettle();
    expect(find.text('Personal uploads approved'), findsOneWidget);
    expect(find.textContaining('@first'), findsOneWidget);
    expect(find.text('Learn more'), findsOneWidget);
    expect(find.text('Check now'), findsNothing);
    expect(find.text('Try automatic verification'), findsNothing);
    expect(find.text('Replace installation key'), findsNothing);
    expect(find.text('Rotate installation key'), findsNothing);

    final opened = browser.length;
    await tester.tap(find.byTooltip('Upload options'));
    await tester.pumpAndSettle();
    expect(find.text('Check upload access'), findsOneWidget);
    expect(find.text('Try automatic verification'), findsOneWidget);
    await tester.tap(find.text('Replace installation key'));
    await tester.pumpAndSettle();
    expect(find.text('Replace this installation key?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(browser, hasLength(opened));
    expect(coordinator.hasMappingGrant, isTrue);

    await tester.tap(find.byTooltip('Upload options'));
    await tester.pumpAndSettle();
    // Run the network action outside the widget clock. MenuItemButton
    // normally dispatches this callback from a post-frame handler.
    final check = tester.widget<MenuItemButton>(
        find.widgetWithText(MenuItemButton, 'Check upload access'));
    await tester.runAsync(() async {
      check.onPressed!();
      await pumpEventQueue();
    });
    await tester.pumpAndSettle();
    expect(exchanges.last['purpose'], 'renew');
    expect(browser, hasLength(opened));
  });

  testWidgets('unsupported automatic retry keeps existing personal approval',
      (tester) async {
    final app = (await tester.runAsync(() async {
      // Start with portal approval so rotation uses the second fixture key.
      personalBuild = true;
      await restart();
      await coordinator.beginConsent(AuthPurpose.portalConsent);
      await callback();
      expect((await require()).provider, AuthProvider.portal);
      respond = (_) => http.Response(
          denial(AuthStatus.verificationUnsupported).body, 403,
          headers: {'x-mm-verification-detail': 'bootloader_unlocked'});
      await expectLater(coordinator.verifyAgain(rotate: true), failed);
      expect(exchanges.last['purpose'], 'rotate');
      expect(installationStatus(coordinator), 'Personal uploads approved');
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    await tester.pumpAndSettle();
    expect(find.textContaining('bootloader is unlocked'), findsOneWidget);
    expect(find.textContaining('approval still applies'), findsOneWidget);
    expect(find.text('Request personal uploads'), findsNothing);
    expect(find.text('Check now'), findsOneWidget);
  });

  test('a verification hint cannot soften a rejection', () async {
    respond = (_) => http.Response(denial(AuthStatus.proofInvalid).body, 403,
        headers: {'x-mm-verification-detail': 'bootloader_unlocked'});
    await expectLater(require(), failed);
    expect(coordinator.status, AuthStatus.proofInvalid);
    expect(coordinator.verificationDetail, isNull);
    expect(coordinator.canConsent, isFalse);
  });

  testWidgets(
      'Installation Status explains "cannot attest" and leaves the request to the driver',
      (tester) async {
    final app = (await tester.runAsync(() async {
      attestRefusal = 'unsupported';
      await expectLater(require(), failed);
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    await tester.pumpAndSettle();
    expect(find.textContaining('cannot be verified automatically'),
        findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    final request = find.text('Request personal uploads');
    expect(request, findsOneWidget);
    await tester.ensureVisible(request);
    await tester.tap(request);
    await tester.pumpAndSettle();
    expect(find.text('Request personal uploads?'), findsOneWidget);
    expect(find.textContaining('Signed in as @first'), findsOneWidget);
    expect(find.textContaining('You can remove access at any time'), findsOneWidget);
    expect(find.text('Continue in browser'), findsOneWidget);
    // Nothing is asked of the server until the driver confirms.
    expect(starts, isEmpty);
    expect(exchanges, isEmpty);
  });

  testWidgets('Installation Status names the phone clock after such a refusal',
      (tester) async {
    final app = (await tester.runAsync(() async {
      final grant = await require();
      await coordinator.handleStatus(AuthStatus.proofInvalid,
          forGrant: grant, clockOff: true);
      return provider((_, __, ___, ____) async => fail('no drive'));
    }))!;
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    await tester.pumpAndSettle();
    expect(
        find.textContaining("Check the phone's date and time"), findsOneWidget);
    expect(find.textContaining('Verification failed'), findsNothing);
    expect(find.text('Try again'), findsOneWidget);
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
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    await tester.pumpAndSettle();
    expect(find.text(devUploadReauth), findsOneWidget);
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
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    await tester.pumpAndSettle();
    expect(find.text(devUploadReauth), findsOneWidget);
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
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    await tester.pumpAndSettle();
    final button = find.text(devUploadReauth);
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
        value: app, child: const MaterialApp(home: InstallationStatusPage())));
    await tester.pumpAndSettle();
    expect(find.text(devUploadReauth), findsNothing);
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
      {super.profileRequests,
      required super.bluetooth,
      required super.connection,
      required super.sessions,
      required super.auth,
      required _SyntheticApi api,
      required super.position,
      required super.connected,
      required super.timeout,
      required super.recording})
      : _api = api,
        super.forAuthorizationTests(api: api) {
    grants!.portal.onAccountChanged = notifyListeners;
  }

  final _SyntheticApi _api;

  @override
  String get zoneCode => super.zoneCode ?? 'TEST';
  @override
  Future<void> checkZoneStatus() async {
    if (_api.zone != null) await super.checkZoneStatus();
  }
}

/// This synthetic peer has already advertised support on /status.
class _MappingApi extends ApiService {
  _MappingApi(
      {super.installation,
      super.elapsed,
      super.reservations,
      super.client,
      bool Function()? capable})
      : super(mappingCapable: capable ?? (() => true));
}

class _SyntheticApi extends _MappingApi {
  bool inZone = true;
  Map<String, dynamic>? zone;
  int zoneOutages = 0;
  int zoneChecks = 0;

  @override
  Future<Map<String, dynamic>?> checkZoneStatus(
      {required double lat,
      required double lon,
      required double accuracyMeters,
      required String appVersion,
      String? radioFreq}) async {
    zoneChecks++;
    if (zoneChecks <= zoneOutages) return null;
    return {
      'success': true,
      'in_zone': inZone,
      if (zone != null) 'zone': {...zone!},
    };
  }

  @override
  Future<List<Repeater>> fetchRepeaters(String iata) async => [];

  @override
  Future<BorderAnswer?> fetchBorderPolygons({
    required double lat,
    required double lon,
    required String appVersion,
  }) async => null;

  _SyntheticApi(MappingAuthorization auth)
      : super(
            installation: auth,
            reservations: TagReservations(
                load: (_) async => null, save: (_, __) async {}),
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
  bool get isScopeLeaseActive => false;
  @override
  bool get hasScopeReplyDebt => false;
  @override
  String get devicePublicKey => 'ab' * 32;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RegionalConnection extends _Connection {
  _RegionalConnection(this.listeningOnly);
  final bool Function() listeningOnly;
  bool? blockedDuringScope;

  @override
  DeviceQueryResponse get deviceInfo => const DeviceQueryResponse(
      protocolVersion: 13,
      manufacturer: 'Fixture',
      pathHashMode: 0,
      clientRepeat: false);
  Uint8List? scopeKey;
  int? mode;
  @override
  Future<void> setFloodScope(Uint8List key) async {
    blockedDuringScope = listeningOnly();
    scopeKey = key;
  }

  @override
  Future<bool> applyWardrivingScope(Uint8List key) async {
    blockedDuringScope = listeningOnly();
    scopeKey = key;
    return true;
  }

  @override
  Future<bool> applyPathWidth(int bytes, bool Function() current) async {
    if (!current() || !listeningOnly()) return false;
    mode = bytes - 1;
    return true;
  }

  @override
  Future<void> setPathHashMode(int width) async {
    mode = width;
  }
}

/// What the server does with a signed coverage batch, live and after its
/// session has ended, as the protocol document states it under "Replay
/// after the session has ended". A committed batch keeps its recorded
/// result. After the session ends, the exact bytes read that result back
/// and anything else is refused: with the generic reason on a closed
/// session, with a conflict or the expiry reason on one that only timed out.
class _BatchPeer {
  _BatchPeer(this.clock);
  final int Function() clock;
  final closed = <String>{};
  final lapsed = <String>{};
  final _ended = <String, int>{};
  final _results = <String, (String, int)>{};
  int commits = 0;

  /// How many of the next batch's transmissions fail their tag check.
  int rejects = 0;

  void close(String session) {
    closed.add(session);
    _ended.putIfAbsent(session, clock);
  }

  void lapse(String session) {
    lapsed.add(session);
    _ended.putIfAbsent(session, clock);
  }

  void auth(Map<String, dynamic> body) {
    if (body['reason'] == 'disconnect') close(body['session_id'] as String);
  }

  Map<String, Object?> _result(int rejected, int expires, bool tx) => {
        'success': true,
        'rejected': rejected,
        if (rejected > 0) 'rejected_reason': 'wire_tag_mismatch',
        'expires_at': expires,
        'grp_data_app_id': 0x01D0,
        'tx_allowed': tx,
      };

  http.Response post(Map<String, dynamic> body, String operation) {
    final session = body['session_id'] as String;
    final text = jsonEncode(body);
    final done = _results[operation];
    if (body['batch_id'] != operation) return denial(AuthStatus.proofInvalid);
    if (closed.contains(session) || lapsed.contains(session)) {
      if (done != null && done.$1 == text) {
        // A read of the stored result. It changes nothing and issues no tags.
        return reply(_result(done.$2, _ended[session]!, false));
      }
      if (closed.contains(session)) return denial(AuthStatus.proofInvalid);
      return done != null
          ? denial(AuthStatus.operationConflict)
          : denial(AuthStatus.sessionExpired);
    }
    if (done != null) {
      return done.$1 == text
          ? reply(_result(done.$2, clock() + 300, true))
          : denial(AuthStatus.operationConflict);
    }
    commits++;
    _results[operation] = (text, rejects);
    return reply(_result(rejects, clock() + 300, true));
  }
}

class _Wire {
  final sent = <(String, String)>[];

  /// 'request' loses a request before it arrives, 'reply' loses the answer
  /// on the way back, 'offline' fails before any connection is opened.
  String? lose;

  /// Thrown for every batch request, as a failure on an open connection.
  Object? fail;

  /// Answers instead of the peer when it returns a response.
  http.Response? Function(Map<String, dynamic> body, String operation)? answer;

  /// Completes once the peer has processed a request. [hold] then keeps
  /// its reply on the wire.
  Completer<void>? posted;
  Completer<void>? hold;
}
