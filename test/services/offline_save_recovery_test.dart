import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/offline_session_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Exercise the false return as well as a platform exception.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _Disk extends InMemorySharedPreferencesStore {
  _Disk() : super.empty();
  bool reject = false;
  bool fail = false;
  Completer<void>? hold;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    await hold?.future;
    if (fail) throw StateError('storage unavailable');
    if (reject) return false;
    return super.setValue(type, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late OfflineSessionService service;
  late _Disk disk;
  final rx = <String, dynamic>{'type': 'RX', 'lat': 47};
  final advert = <String, dynamic>{'type': 'ADVERT', 'packet': 'example'};

  Future<void> restart() async {
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesStorePlatform.instance = disk;
    service = OfflineSessionService();
    await service.init();
  }

  setUp(() async {
    disk = _Disk();
    await restart();
  });

  for (final throws in [true, false]) {
    group(throws ? 'write throws' : 'write returns false', () {
      void refuse() {
        disk.fail = throws;
        disk.reject = !throws;
      }

      void recover() {
        disk.fail = false;
        disk.reject = false;
      }

      test('failed auto-save leaves the committed session intact', () async {
        await service.updateCurrentSession([rx]);
        refuse();
        await expectLater(service.updateCurrentSession([rx, advert]),
            throwsA(isA<OfflineSaveException>()));
        expect(service.sessions.single.pingCount, 1);
        expect(service.hasPendingSave, isFalse);
        recover();
        await service.updateCurrentSession([rx, advert]);
        await restart();
        expect(service.sessions.single.recordSummary, '1 ping • 1 advert');
      });

      test('failed final save can be retried without duplicating a drive',
          () async {
        await service.updateCurrentSession([rx], deviceName: 'Original radio');
        final filename = service.sessions.single.filename;
        refuse();
        await expectLater(
            service.updateCurrentSession([rx, advert], retainOnFailure: true),
            throwsA(isA<OfflineSaveException>()));
        service.finalizeCurrentSession();
        expect(service.hasPendingSave, isTrue);
        expect(service.sessionForUpload(filename), isNull);
        expect(service.getSession(filename)!.pingCount, 1);
        await expectLater(
            service.retryPendingSave(), throwsA(isA<OfflineSaveException>()));
        recover();
        await service.retryPendingSave();
        expect(service.hasPendingSave, isFalse);
        await restart();
        expect(service.sessions.single.filename, filename);
        expect(service.sessions.single.deviceName, 'Original radio');
        expect(service.sessions.single.pingCount, 2);
      });

      test('disconnected live drive is retained with its credentials',
          () async {
        refuse();
        await expectLater(
            service.saveSession([rx],
                devicePublicKey: 'ab' * 32, retainOnFailure: true),
            throwsA(isA<OfflineSaveException>()));
        expect(service.sessionCount, 0);
        expect(service.hasPendingSave, isTrue);
        recover();
        await service.saveSession([advert]);
        await restart();
        expect(service.sessionCount, 2);
        expect(service.sessions.map((s) => s.devicePublicKey),
            contains('ab' * 32));
        expect(service.sessions.map((s) => s.filename).toSet().length, 2);
      });

      test(
          'partial progress and final acknowledgement survive retry and restart',
          () async {
        await service.saveSession([rx, rx, advert]);
        final filename = service.sessions.single.filename;
        refuse();
        await expectLater(
            service.removeProcessedPings(filename, 2,
                placementCounts: {'TEST': 1}, tooFarRegion: 1),
            throwsA(isA<OfflineSaveException>()));
        expect(service.sessions.single.pingCount, 3);
        expect(service.hasPendingSave, isTrue);
        recover();
        await service.retryPendingSave();
        await restart();
        expect(service.sessions.single.recordSummary, '1 advert');
        expect(service.sessions.single.placementCounts, {'TEST': 1});
        expect(service.sessions.single.tooFarRegion, 1);
        refuse();
        await expectLater(service.markAsUploaded(filename),
            throwsA(isA<OfflineSaveException>()));
        expect(service.sessions.single.uploaded, isFalse);
        recover();
        await service.retryPendingSave();
        await restart();
        expect(service.sessions.single.uploaded, isTrue);
        expect(service.sessions.single.placementCounts, {'TEST': 1});
        expect(service.sessions.single.tooFarRegion, 1);
        expect(service.sessions.single.recordSummary, '2 pings • 1 advert');
      });

      test('failed reorder leaves the original order for retry', () async {
        await service.saveSession([advert, rx]);
        final name = service.sessions.single.filename;
        refuse();
        await expectLater(service.replacePings(name, [rx, advert]),
            throwsA(isA<OfflineSaveException>()));
        expect(service.getSession(name)!.data['pings'], [advert, rx]);
        expect(service.hasPendingSave, isFalse);
        await restart();
        expect(service.getSession(name)!.data['pings'], [advert, rx]);
      });
    });
  }

  test('an overlapping pause and final save commit once under the same name',
      () async {
    disk.hold = Completer<void>();
    final pause = service.updateCurrentSession([rx]);
    final stop = service.updateCurrentSession([rx, advert]);
    await Future<void>.delayed(Duration.zero);
    expect(service.sessions, isEmpty);
    disk.hold!.complete();
    await Future.wait([pause, stop]);
    await restart();
    expect(service.sessions.single.pingCount, 2);
  });

  for (final withAdvert in [false, true]) {
    test('hold uploads until the final snapshot commits, advert=$withAdvert',
        () async {
      await service.saveSession([rx]);
      final older = service.sessions.single.filename;
      final first = [rx, if (withAdvert) advert];
      final last = <String, dynamic>{'type': 'RX', 'lat': 46};
      await service.updateCurrentSession(first);
      final name = service.sessions.first.filename;
      final stale = service.sessions.first;
      expect(service.sessionForUpload(name), isNull);
      expect(service.sessionForUpload(older), isNotNull);

      disk.hold = Completer<void>();
      final save = service.updateCurrentSession([...first, last]);
      await Future<void>.delayed(Duration.zero);
      expect(service.sessionForUpload(name), isNull);
      expect(service.isRecording(name), isTrue);
      disk.hold!.complete();
      await save;
      expect(service.sessionForUpload(name), isNull);
      service.finalizeCurrentSession();

      final complete = service.sessionForUpload(name)!;
      expect(complete.data['pings'], [...first, last]);
      final changed = throwsA(isA<OfflineSessionChanged>());
      await expectLater(
          service.replacePings(name, first, expected: stale), changed);
      await expectLater(
          service.removeProcessedPings(name, 1, expected: stale), changed);
      await expectLater(service.markAsUploaded(name, expected: stale), changed);
      await expectLater(service.deleteSession(name, expected: stale), changed);
      expect(service.sessionForUpload(name), same(complete));

      final ordered = [rx, last, if (withAdvert) advert];
      final ready =
          await service.replacePings(name, ordered, expected: complete);
      expect(ready, isNotNull);
      await service.markAsUploaded(name, expected: ready);
      await restart();
      expect(service.getSession(name)!.data['pings'], ordered);
      expect(service.sessionForUpload(name), isNull);
      expect(service.getSession(name)!.recordSummary,
          withAdvert ? '2 pings • 1 advert' : '2 pings');
    });
  }

  test('a reused filename cannot receive the old upload acknowledgement',
      () async {
    await service.saveSession([rx]);
    final original = service.sessions.single;
    await service.deleteSession(original.filename);
    await service.saveSession([advert]);
    expect(service.sessions.single.filename, original.filename);
    await expectLater(
      service.markAsUploaded(original.filename, expected: original),
      throwsA(isA<OfflineSessionChanged>()),
    );
    await restart();
    expect(service.sessions.single.uploaded, isFalse);
    expect(service.sessions.single.data['pings'], [advert]);
  });

  test('only acknowledge the saved prefix, never a later drive', () async {
    final api = ApiService();
    final queue = ApiQueueService(apiService: api)..offlineMode = true;
    addTearDown(queue.dispose);
    Future<void> enqueue(int timestamp) => queue.enqueueRx(
        latitude: 45,
        longitude: -75,
        heardRepeats: '4e(12.25)',
        timestamp: timestamp,
        repeaterId: '4e',
        externalAntenna: false);
    await enqueue(1);
    final first = queue.getOfflinePingsSnapshot();
    await enqueue(2);
    queue.acknowledgeOfflinePings(first);
    expect(queue.offlinePingCount, 1);
    queue.acknowledgeOfflinePings(first);
    expect(queue.offlinePingCount, 1);
  });
}
