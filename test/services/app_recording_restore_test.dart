import 'dart:convert';
import 'dart:io';

import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/app_auth/recording_manifest.dart';
import 'package:mesh_mapper/services/server_config.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:mesh_mapper/models/api_queue_item.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/offline_session_export.dart';
import 'package:mesh_mapper/services/offline_session_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Disk extends InMemorySharedPreferencesStore {
  _Disk() : super.empty();
  bool failBefore = false;
  bool failAfter = false;
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (failBefore) return false;
    final written = await super.setValue(type, key, value);
    return written && !failAfter;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final old = OfflineSession(
      filename: 'old.json',
      createdAt: DateTime.utc(2026),
      pingCount: 2,
      data: {
        'pings': [
          {'type': 'RX'},
          {'type': 'DISC'}
        ]
      },
      devicePublicKey: 'AB' * 32,
      deviceName: 'Old');

  tearDown(ServerConfig.useLive);

  test('frozen controls use the original UTF-8 array bytes and LF boundaries',
      () {
    final data =
        jsonDecode(File('test/fixtures/app_auth/v1.json').readAsStringSync())[
            'recordings'];
    final raws = data['chunk_bytes'] as List;
    for (final kind in ['local', 'registered', 'legacy']) {
      final example = data[kind];
      final file = example['recording'];
      final chunks = (file['chunks'] as List).cast<RecordingFields>();
      for (var i = 0; i < raws.length; i++) {
        expect(chunks[i]['chunk_hash'], authDigest(utf8.encode(raws[i])));
        expect(
            RecordingManifest.rows(raws[i]), hasLength(chunks[i]['positions']));
      }
      final control = RecordingManifest.finalControl(file['opening'], chunks);
      expect(utf8.decode(authControlBytes(control)), example['final_json']);
      expect(authDigest(authControlBytes(control)), example['manifest_hash']);
    }
    expect(() => RecordingManifest.rows(r'[{"type":"RX","ty\u0070e":"TX"}]'),
        throwsFormatException);
  });

  for (final after in [false, true]) {
    test(
        'forced_upgrade_twice remains atomic when interrupted after commit=$after',
        () async {
      final disk = _Disk();
      Future<OfflineSessionService> restart() async {
        SharedPreferences.setMockInitialValues({});
        SharedPreferencesStorePlatform.instance = disk;
        final app = OfflineSessionService.mobile(() => null);
        await app.init();
        return app;
      }

      final raw = [
        jsonEncode({...old.toJson()}..remove('server')),
        jsonEncode({
          ...old.toJson(),
          'server': ServerConfig.devDomain,
          'filename': 'dev.json',
          'appVersion': 'APP-1.4.2',
          'data': {...old.data, 'processed_coverage': 3},
          'placementCounts': {'OLD': 3}
        }),
        jsonEncode({
          ...old.toJson(),
          'filename': 'partial.json',
          'recordingV1': null,
          'signature': 'damaged'
        }),
        jsonEncode({...old.toJson(), 'server': 'DEV', 'unrecognized': true}),
        '{damaged',
      ];
      await disk.setValue('StringList', 'flutter.offline_sessions', raw);
      disk.failBefore = !after;
      disk.failAfter = after;
      await expectLater(restart(), throwsA(isA<OfflineSaveException>()));
      final interim = (await disk.getAll())['flutter.offline_sessions'] as List;
      if (!after) expect(interim, raw);
      final committed = after ? jsonDecode(interim[1])['recordingV1'] : null;
      disk.failBefore = disk.failAfter = false;
      final saved = await restart();
      final first = await RecordingManifest.seal(saved.getSession('old.json')!);
      expect(first.kind, 'legacy');
      expect(first.opening['ver'], 'UNKNOWN');
      if (after) expect(first.file, committed);
      expect(saved.getSession('partial.json')!.source, isNull);
      expect(saved.sessionCount, 2);
      ServerConfig.useDev();
      final dev = saved.sessions.single;
      final second = await RecordingManifest.seal(dev);
      expect(dev.placementCounts, {'OLD': 3});
      expect(second.positions, 2);
      expect(second.opening['ver'], 'APP-1.4.2');
      expect(second.opening['audience'], ServerConfig.siteUrl);
      final latest = await restart();
      expect(latest.sessions.single.source, second.file);
      ServerConfig.useLive();
      expect(latest.getSession('old.json')!.source, first.file);
      final rows = (await disk.getAll())['flutter.offline_sessions'] as List;
      expect(rows, containsAll(raw.skip(2)));
      await disk.setValue('StringList', 'flutter.offline_sessions', [
        ...rows,
        jsonEncode({...old.toJson(), 'filename': 'late.json'})
      ]);
      expect((await restart()).getSession('late.json')!.source, isNull);
    });
  }

  test('locked credentials retain an export without minting legacy evidence',
      () async {
    SharedPreferences.setMockInitialValues({});
    final saved = OfflineSessionService.mobile(() => null);
    await saved.init();
    await saved.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'AB' * 32);
    final restarted = OfflineSessionService.mobile(() => null);
    await restarted.init();
    expect(restarted.sessions.single.migrated, false);
    expect(restarted.sessions.single.source!['alias'], isNull);
    await expectLater(RecordingManifest.seal(restarted.sessions.single),
        throwsFormatException);
    expect(offlineSessionJson(restarted.sessions.single.data), contains('RX'));
  });

  test('startup isolates old ownerless queue without clearing it', () async {
    final dir = await Directory.systemTemp.createTemp('reopen-');
    Hive.init(dir.path);
    if (!Hive.isAdapterRegistered(3)) {
      Hive.registerAdapter(ApiQueueItemAdapter());
    }
    final source = await Hive.openBox<ApiQueueItem>('api_queue');
    await source.add(ApiQueueItem(
        type: 'RX',
        latitude: 1,
        longitude: 1,
        timestamp: DateTime.utc(2026),
        heardRepeats: 'AB',
        canUploadAfter: 0,
        externalAntenna: false));
    await source.close();
    final queue = ApiQueueService(apiService: ApiService());
    addTearDown(() async {
      await Hive.close();
      queue.dispose();
      await dir.delete(recursive: true);
    });
    await queue.init();
    expect((await Hive.openBox<ApiQueueItem>('api_queue')).length, 1);
    expect(queue.queueSize, 0);
  });

  test('process_killed_mid_chunk retains the complete source', () async {
    SharedPreferences.setMockInitialValues({
      'offline_sessions': [jsonEncode(old.toJson())]
    });
    final service = OfflineSessionService.mobile(() => null);
    await service.init();
    await expectLater(service.removeProcessedPings(old.filename, 1),
        throwsA(isA<OfflineSessionChanged>()));
    final after = OfflineSessionService.mobile(() => null);
    await after.init();
    expect(after.sessions.single.data, old.data);
  });

  test('unrelated saves preserve opaque and malformed entries verbatim',
      () async {
    final opaque =
        jsonEncode({...old.toJson(), 'server': 'unknown', 'newer': 1});
    SharedPreferences.setMockInitialValues({
      'offline_sessions': [opaque, '{bad']
    });
    final service = OfflineSessionService();
    await service.init();
    await service.saveSession([
      {'type': 'RX'}
    ]);
    final prefs = await SharedPreferences.getInstance();
    expect(
        prefs.getStringList('offline_sessions'), containsAll([opaque, '{bad']));
  });

  test('data export excludes upload state and key material', () {
    expect(
        jsonDecode(offlineSessionJson({
          'pings': [
            {'type': 'RX', 'access_token': 'x'}
          ],
          'binding': {},
          'transferId': 'id',
          'processed_coverage': 12
        })),
        {
          'pings': [
            {'type': 'RX'}
          ]
        });
  });
}
