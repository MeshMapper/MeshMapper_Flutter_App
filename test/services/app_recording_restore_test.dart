import 'dart:convert';
import 'dart:io';

import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/app_auth/recording_manifest.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:mesh_mapper/models/api_queue_item.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/offline_session_export.dart';
import 'package:mesh_mapper/services/offline_session_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'recording_disk.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final old = OfflineSession(
      filename: 'old.json',
      server: ServerConfig.isAlpha ? ServerConfig.devDomain : null,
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

  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('recordings-');
    Hive.init(dir.path);
  });
  tearDown(() async {
    ServerConfig.useLive();
    await Hive.close();
    await dir.delete(recursive: true);
  });
  OfflineSessionService mobile() =>
      OfflineSessionService.mobile(() => null, journal: RecordingDisk(dir));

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
      if (kind == 'local') {
        expect(
            FixtureSigner.valid(file['jwk'], authControlBytes(file['opening']),
                file['opening_signature']),
            true);
        expect(
            FixtureSigner.valid(
                file['jwk'], authControlBytes(control), file['signature']),
            true);
        expect(
            FixtureSigner.valid(file['jwk'], utf8.encode(example['statement']),
                file['binding']['signature']),
            true);
      }
    }
    expect(() => RecordingManifest.rows(r'[{"type":"RX","ty\u0070e":"TX"}]'),
        throwsFormatException);
  });

  for (final after in [false, true]) {
    test(
        'forced_upgrade_twice remains atomic when interrupted after commit=$after',
        () async {
      Future<OfflineSessionService> restart() async {
        final app = mobile();
        await app.init();
        return app;
      }

      final raw = [
        jsonEncode(old.toJson()),
        jsonEncode({
          ...old.toJson(),
          'server': ServerConfig.isAlpha ? null : ServerConfig.devDomain,
          'filename': 'other.json',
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
      SharedPreferences.setMockInitialValues({'offline_sessions': raw});
      // Force an OS write failure either before the first rename, or after
      // the first rename but before replacing the prior backup copy.
      final block =
          Directory('${dir.path}/${after ? 'mirror' : 'recordings'}.next');
      await block.create();
      await expectLater(restart(), throwsA(isA<OfflineSaveException>()));
      expect(
          (await SharedPreferences.getInstance())
              .getStringList('offline_sessions'),
          raw);
      final firstFile = File('${dir.path}/recordings');
      expect(await firstFile.exists(), after);
      final committed = after
          ? jsonDecode(jsonDecode(
                  (await firstFile.readAsString()).split('\n').last)['rows']
              [1])['recordingV1']
          : null;
      await block.delete();
      final saved = await restart();
      expect(
          (await SharedPreferences.getInstance())
              .getStringList('offline_sessions'),
          ['{"offline_format":1}']);
      final first = await RecordingManifest.seal(saved.getSession('old.json')!);
      expect(first.kind, 'legacy');
      expect(first.opening['ver'], 'UNKNOWN');
      if (after) expect(first.file, committed);
      expect(saved.getSession('partial.json')!.source, isNull);
      expect(saved.sessionCount, 2);
      ServerConfig.useDev();
      expect(first.opening['audience'],
          ServerConfig.isAlpha ? 'https://dev.meshmapper.net' : 'https://meshmapper.net');
      final latest = await restart();
      if (ServerConfig.isAlpha) {
        expect(saved.getSession('other.json'), isNull);
        expect(latest.getSession('other.json'), isNull);
        final stored = (await RecordingDisk(dir).read())!
            .where((row) => row.contains('"other.json"'))
            .map(jsonDecode);
        final live = stored.singleWhere((row) => row['filename'] == 'other.json');
        expect(live['server'], isNull);
        expect(live['placementCounts'], {'OLD': 3});
        expect(live['recordingV1']['opening']['audience'], 'https://meshmapper.net');
      } else {
        final dev = saved.sessions.single;
        final second = await RecordingManifest.seal(dev);
        expect(dev.placementCounts, {'OLD': 3});
        expect(second.positions, 2);
        expect(second.opening['ver'], 'APP-1.4.2');
        expect(second.opening['audience'], ServerConfig.siteUrl);
        expect(latest.sessions.single.source, second.file);
      }
      ServerConfig.useLive();
      expect(latest.getSession('old.json')!.source, first.file);
      final disk = RecordingDisk(dir);
      final rows = (await disk.read())!;
      expect(rows, containsAll(raw.skip(2)));
      await disk.write([
        ...rows,
        jsonEncode({...old.toJson(), 'filename': 'late.json'})
      ]);
      expect((await restart()).getSession('late.json')!.source, isNull);
      await firstFile.writeAsString('damaged', flush: true);
      expect((await restart()).getSession('old.json')!.source, first.file);
      expect(await firstFile.readAsString(),
          await File('${dir.path}/mirror').readAsString());
    });
  }

  test('locked credentials retain an export without minting legacy evidence',
      () async {
    SharedPreferences.setMockInitialValues({});
    final saved = mobile();
    await saved.init();
    await saved.saveSession([
      {'type': 'RX'}
    ], devicePublicKey: 'AB' * 32);
    final restarted = mobile();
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

  test('mobile recordings reject destructive prefix edits', () async {
    SharedPreferences.setMockInitialValues({
      'offline_sessions': [jsonEncode(old.toJson())]
    });
    final service = mobile();
    await service.init();
    await expectLater(service.removeProcessedPings(old.filename, 1),
        throwsA(isA<OfflineSessionChanged>()));
    final after = mobile();
    await after.init();
    expect(after.sessions.single.data, old.data);
  });

  test('unfamiliar format fences migration without blocking old drives',
      () async {
    final future = jsonEncode({'offline_format': 2, 'future': true});
    SharedPreferences.setMockInitialValues({
      'offline_sessions': [future, jsonEncode(old.toJson())]
    });
    final service = mobile();
    await service.init();
    expect(service.sessions.single.data, old.data);
    expect(service.sessions.single.migrated, false);
    await service.saveSession([
      {'type': 'RX'}
    ]);
    expect(service.sessionCount, 2);
    expect(await RecordingDisk(dir).read(), contains(future));
  });

  test(
      'a later preference file cannot replace or be erased by a committed journal',
      () async {
    SharedPreferences.setMockInitialValues({
      'offline_sessions': [jsonEncode(old.toJson())]
    });
    final first = mobile();
    await first.init();
    final later = [
      '{"offline_format":9}',
      jsonEncode({...old.toJson(), 'filename': 'other.json'})
    ];
    SharedPreferences.setMockInitialValues({'offline_sessions': later});
    final next = mobile();
    await next.init();
    expect(next.sessions.single.source, first.sessions.single.source);
    expect(
        (await SharedPreferences.getInstance())
            .getStringList('offline_sessions'),
        later);
  });

  test('preferences replaced during the first flush survive cleanup', () async {
    SharedPreferences.setMockInitialValues({
      'offline_sessions': [jsonEncode(old.toJson())]
    });
    final later = [
      jsonEncode({...old.toJson(), 'filename': 'later.json'})
    ];
    final disk = RecordingDisk(dir)
      ..interruptAfter = (_) {
        SharedPreferences.setMockInitialValues({'offline_sessions': later});
        return false;
      };
    final first = OfflineSessionService.mobile(() => null, journal: disk);
    await first.init();
    expect(first.sessions.single.filename, old.filename);
    expect(
        (await SharedPreferences.getInstance())
            .getStringList('offline_sessions'),
        later);
  });

  test('an ambiguous escaped format marker fences legacy classification',
      () async {
    const opaque = r'{"offline_\u0066ormat":7,"offline_\u0066ormat":8}';
    SharedPreferences.setMockInitialValues({
      'offline_sessions': [opaque, jsonEncode(old.toJson())]
    });
    final app = mobile();
    await app.init();
    expect(app.sessions.single.migrated, false);
    expect(app.sessions.single.localOnly, true);
    expect(await RecordingDisk(dir).read(), contains(opaque));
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
