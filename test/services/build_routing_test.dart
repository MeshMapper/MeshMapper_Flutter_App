import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/services/debug_file_logger.dart';
import 'package:mesh_mapper/services/debug_submit_service.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/server_probe.dart';
import 'package:mesh_mapper/services/server_settings_store.dart';

void main() {
  const build =
      String.fromEnvironment('MESH_MAPPER_BUILD', defaultValue: 'dev');
  const alpha = build == 'alpha';
  const own = alpha ? ServerEnvironment.dev : ServerEnvironment.live;
  const other = alpha ? ServerEnvironment.live : ServerEnvironment.dev;
  late Directory dir;
  late List<Uri> calls;
  late http.Client client;
  late DebugSubmitService service;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('routing-');
    calls = [];
    client = MockClient.streaming((request, body) async {
      calls.add(request.url);
      await body.drain<void>();
      final response = {
        'success': true,
        'issue_number': 1,
        'issue_url': 'https://example.test/issues/1',
        'upload_url':
            '${own.audience}/debug/submitdebug.php/upload/?session_id=test',
        'session_id': 'test',
        'expires_at': 0,
        'upload_token': 'sample',
        'hash_match': true,
      };
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(response))), 200);
    });
    service = DebugSubmitService(
        client: client, apiKey: 'test', retryDelayUnit: Duration.zero);
  });

  tearDown(() async {
    client.close();
    await Hive.close();
    await dir.delete(recursive: true);
  });

  test('$build keeps older unmarked logs local and leaves foreign files alone',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => dir.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<File> log(String prefix, int timestamp) =>
        File('${dir.path}/${prefix}meshmapper-debug-$timestamp.txt')
            .writeAsString('sample');
    final legacy = await log('', 1700000000);
    final foreign = await log('${other.name}-', 1700000002);
    final local = await log('${own.name}-', 1700000001);
    final visible = await DebugFileLogger.listLogFiles(includeLegacy: true);
    expect(visible.map((file) => file.path),
        [local.path, legacy.path]);
    final selectable = await DebugFileLogger.listUploadableLogFiles();
    expect(selectable.single.path, local.path);
    await DebugFileLogger.deleteAll();
    expect(await foreign.readAsString(), 'sample');
    expect(await local.exists(), isFalse);
    expect(await legacy.exists(), isFalse);
  });

  test('$build selects the expected account, API and map before startup', () {
    expect(ServerConfig.buildTargetMarker, 'MM-BUILD-TARGET:$build');
    expect(ServerConfig.serverLocked, build != 'dev');
    expect(ServerConfig.portalHost, 'portal.${own.domain}');
    expect(ServerConfig.wardriveApiUrl('status'),
        '${own.audience}/wardrive-api.php/status');
    expect(ServerConfig.regionHost('SEA'), 'sea.${own.domain}');
  });

  if (build != 'dev') {
    test('$build tolerates unreadable choices and never probes or switches',
        () async {
      Hive.init(dir.path);
      final box = await Hive.openBox(ServerSettingsStore.preferencesBoxName);
      await box.put(ServerSettingsStore.settingsKey, 'malformed');
      final store = ServerSettingsStore();
      expect((await store.applyAtStartup()).environment, own);
      await box.put('preferences', {'developerModeEnabled': true});
      await store.saveLockedDeveloperMode(box, true);
      await store.saveLockedDeveloperMode(box, false);
      expect(box.get(ServerSettingsStore.lockedModeKey), isFalse);
      expect(box.get('preferences')['developerModeEnabled'], isTrue);
      expect(box.get(ServerSettingsStore.settingsKey), 'malformed');
      await expectLater(
          store.save(box, const ServerSettings(dev: !alpha)), throwsStateError);
      ServerConfig.use(other);
      await probeDevServer(
          client: client,
          lat: 0,
          lon: 0,
          accuracyMeters: 2,
          appVersion: 'test');
      expect(calls, isEmpty);
      expect(ServerConfig.environment, own);
    });
  }

  test(
      '$build allows only its own standalone logs and isolates ticket requests',
      () async {
    Future<bool> upload(File f) => service.uploadDebugFileOnly(
        file: f,
        deviceId: 'test',
        publicKey: 'test',
        appVersion: 'test',
        devicePlatform: 'test');
    Future<File> log(String prefix) =>
        File('${dir.path}/${prefix}meshmapper-debug-1700000000.txt')
            .writeAsString('sample');
    final local = await log('${own.name}-');
    expect(await upload(await log('')), isFalse);
    expect(await upload(await log('${other.name}-')), isFalse);
    if (build != 'dev') {
      expect(
          await service.uploadFile(
              uploadUrl:
                  '${other.audience}/debug/submitdebug.php/upload/?session_id=test',
              file: local),
          isFalse);
    }
    expect(calls, isEmpty);
    final ticket = await service.createTicket(
        title: 'test', body: 'test', platform: 'test', ticketType: 'test');
    if (alpha) {
      expect(ticket, isNull);
      final report = await service.submitBugReport(
          title: 'test',
          body: 'test',
          platform: 'test',
          ticketType: 'test',
          deviceId: 'test',
          publicKey: 'test',
          appVersion: 'test',
          devicePlatform: 'test',
          debugFiles: [local]);
      expect(report.success, isFalse);
      expect(calls, isEmpty);
    } else {
      expect(ticket, isNotNull);
      expect(calls.single.path, endsWith('/create-ticket'));
    }
    calls.clear();
    expect(await upload(local), isTrue);
    expect(calls.map((url) => url.origin), everyElement(own.audience));
    expect(calls.map((url) => url.path), [
      endsWith('/request-upload'),
      endsWith('/upload/'),
      endsWith('/upload-complete')
    ]);
  });
}
