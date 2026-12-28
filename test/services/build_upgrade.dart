// Run with tool/test_build_upgrade.sh. Each invocation simulates one upgrade.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/app_auth/auth_store.dart';
import 'package:mesh_mapper/services/app_auth/grant_coordinator.dart';
import 'package:mesh_mapper/services/app_auth/mapping_authorization.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/app_auth/native_keys.dart';
import 'package:mesh_mapper/services/app_auth/recording_journal.dart';
import 'package:mesh_mapper/services/offline_session_service.dart';
import 'package:mesh_mapper/services/portal_account_service.dart';
import 'package:mesh_mapper/services/portal_token_store.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/server_settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final target in [TargetPlatform.android, TargetPlatform.iOS]) {
    registerUpgrade(target);
  }
}

void registerUpgrade(TargetPlatform target) {
  const build = String.fromEnvironment('MESH_MAPPER_BUILD');
  test('$build restores and replays only its own server data on ${target.name}',
      () async {
    addTearDown(ServerConfig.resetForTest);
    debugDefaultTargetPlatformOverride = target;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final phone =
        Directory("${Platform.environment['MM_TEST_PHONE']!}/${target.name}");
    await phone.create(recursive: true);
    final previous = int.parse(Platform.environment['MM_PREVIOUS_ROW']!);
    final next = int.parse(Platform.environment['MM_NEXT_ROW']!);
    final first = previous == 0;
    const alpha = build == 'alpha';
    const own = alpha ? ServerEnvironment.dev : ServerEnvironment.live;
    const other = alpha ? ServerEnvironment.live : ServerEnvironment.dev;
    expect(ServerConfig.serverLocked, build != 'dev');
    expect(ServerConfig.environment, own);
    Hive.init(phone.path);
    addTearDown(Hive.close);

    // An existing developer preference must never steer a distributed build.
    final prefs = await Hive.openBox(ServerSettingsStore.preferencesBoxName);
    final settings = ServerSettingsStore();
    if (build == 'dev') {
      // The last Stable run left an internal Dev choice in place.
      expect(
          (await settings.applyAtStartup()).environment, ServerEnvironment.dev);
      expect(ServerConfig.isDev, isTrue);
      return;
    }
    await prefs.put('preferences', {'developerModeEnabled': true});
    await prefs.put(ServerSettingsStore.settingsKey, {
      'version': 1,
      'environment': other.name,
      'legacy_key_removed': true,
    });
    expect((await settings.applyAtStartup()).environment, own);
    await settings.saveLockedDeveloperMode(prefs, true);
    await settings.saveLockedDeveloperMode(prefs, false);
    expect(prefs.get('preferences')['developerModeEnabled'], isTrue);
    expect(
        prefs.get(ServerSettingsStore.settingsKey)['environment'], other.name);
    ServerConfig.use(other);
    expect(ServerConfig.environment, own);
    expect(ServerConfig.revision.value, 0);

    // Preserve the simulated OS keychain between independent test processes.
    final keys = await Hive.openBox<String>('test_keychain');
    FlutterSecureStorage.setMockInitialValues(
        keys.toMap().cast<String, String>());
    final store = SecureTokenStore();
    final token = (alpha ? 'D' : 'L') * 64;
    if (first) {
      expect(await store.readToken(), isNull);
      await store.writeToken(token);
    }
    var offline = true;
    final hosts = <String>[];
    final portal = PortalAccountService(
        store: store,
        client: MockClient((request) async {
          hosts.add(request.url.host);
          expect(request.url.host, 'portal.${own.domain}');
          expect(request.headers['X-MM-App-Token'], token);
          if (offline) throw const SocketException('Offline');
          return http.Response(
              jsonEncode({
                'ok': true,
                'user': {'id': 7, 'username': own.name},
                'pubkeys': [],
              }),
              200);
        }));
    addTearDown(portal.dispose);
    await portal.init();
    expect(await portal.refreshMe(force: true), isFalse);
    expect(portal.isSignedIn, isTrue);
    expect(portal.uploadAccount, isNull);
    expect(await store.readToken(), token);
    offline = false;
    expect(await portal.refreshMe(force: true), isTrue);
    expect(hosts, List.filled(2, 'portal.${own.domain}'));
    expect(portal.account?.username, own.name);
    await keys.clear();
    await keys.putAll(await const FlutterSecureStorage().readAll());

    SharedPreferences.setMockInitialValues({});
    final recordings = OfflineSessionService.mobile(() => null,
        journal: RecordingJournal(phone));
    await recordings.init();
    if (first) {
      expect(recordings.sessions, isEmpty);
      await recordings.saveSession([
        {'type': 'RX', 'timestamp': next}
      ], devicePublicKey: 'ab' * 32);
    }
    final files = await Hive.openBox<String>('test_filenames');
    await files.put(own.name, recordings.sessions.single.filename);
    final foreign = files.get(other.name);
    if (foreign != null) {
      expect(recordings.sessionForUpload(foreign), isNull);
      await recordings.deleteSession(foreign);
    }
    final restored = recordings.sessionForUpload(files.get(own.name)!)!;
    expect(restored.server, own.recordTag);
    expect(restored.data['pings'].single['timestamp'], alpha ? 201 : 101);

    // Keep the radio, installation ID and session ID identical. Only the
    // server audience can distinguish the two mobile queue owners.
    final installation = await AuthStore.open(ServerConfig.siteUrl,
        storage: _Storage(await Hive.openBox<String>('test_installations')));
    addTearDown(installation.close);
    final apple = target == TargetPlatform.iOS;
    final provider = apple ? AuthProvider.apple : AuthProvider.android;
    if (first) {
      expect(installation.state, isNull);
      await installation.replace(InstallationState(
        requestKeyAlias:
            NativeKeyAlias.reserve(own.audience, NativeKeyKind.request),
        provider: provider,
        appleKeyAlias: apple
            ? NativeKeyAlias.reserve(own.audience, NativeKeyKind.apple)
            : null,
        appleKeyId: apple ? base64.encode(List.filled(32, 2)) : null,
        installId: authBase64Url(List.filled(16, 1)),
        generation: 1,
      ));
    }
    expect(installation.state!.provider, provider);
    expect(
        NativeKeyAlias.parse(installation.state!.requestKeyAlias).server, own);
    if (apple) {
      expect(
          NativeKeyAlias.parse(installation.state!.appleKeyAlias!).server, own);
    }
    final auth = _Coordinator(_Grant(installation));
    final sent = <int>[];
    final gateway =
        MappingAuthorization(() => auth, send: (grant, route, body, _) async {
      expect(grant.audience, own.audience);
      expect(grant.provider, provider);
      if (route == 'wardrive') sent.add(body['data'].single['timestamp']);
      return http.Response(
          jsonEncode({
            'success': true,
            'grp_data_app_id': 0x01D0,
            'tx_allowed': false,
            'expires_at': auth.nowSeconds + 300,
            'rejected': 0,
            if (route == 'auth') ...{
              'session_id': 'ZZZ-20261217-0005',
              'zone': {'code': 'ZZZ'},
              'rx_allowed': true,
            },
          }),
          200);
    });
    final api = ApiService(
        installation: gateway,
        mappingCapable: () => true,
        client: MockClient((_) async => fail('Unsigned request')));
    addTearDown(api.dispose);
    final queue = ApiQueueService(apiService: api);
    addTearDown(queue.dispose);
    await queue.init();
    await api.requestAuth(
        reason: 'connect', publicKey: 'ab' * 32, lat: 0, lon: 0);
    expect(queue.testBox, isNotNull);
    expect(queue.queueSize, first ? 0 : 1);
    await queue.forceUpload();
    expect(sent, [if (!first) previous]);
    expect(queue.queueSize, 0);
    await queue.enqueueRx(
        latitude: 0,
        longitude: 0,
        timestamp: next,
        heardRepeats: 'FF(5.25)',
        repeaterId: 'FF',
        externalAntenna: false);
    await queue.disconnectSnapshot();
    expect(queue.testBox!.length, 1);
  });
}

class _Storage implements AuthStorage {
  _Storage(this.records);
  final Box<String> records;
  @override
  Future<String?> read(ServerEnvironment server) async =>
      records.get(server.name);
  @override
  Future<void> replace(ServerEnvironment server,
      {required String? expected, required String record}) async {
    expect(records.get(server.name), expected);
    await records.put(server.name, record);
  }
}

class _Grant extends Fake implements Grant, AuthGrant {
  _Grant(this.store);
  final AuthStore store;
  @override
  String get audience => store.server.audience;
  @override
  String get installId => store.state!.installId!;
  @override
  int get generation => store.state!.generation;
  @override
  AuthProvider get provider => store.state!.provider;
  @override
  AuthGrant get credentials => this;
  @override
  String? get approvalId => null;
}

class _Coordinator extends Fake implements GrantCoordinator {
  _Coordinator(this.grant);
  final Grant grant;
  @override
  Null get enrollment => null;
  @override
  bool get current => true;
  @override
  int get authorityEpoch => 0;
  @override
  int get nowSeconds => DateTime.now().millisecondsSinceEpoch ~/ 1000;
  @override
  Future<Grant> requireGrant(AuthScope scope) async => grant;
  @override
  bool sameOwner(Grant value) => value == grant;
  @override
  bool usable(Grant value) => sameOwner(value);
  @override
  void Function()? onMappingRecovery(Grant grant) => null;
}
