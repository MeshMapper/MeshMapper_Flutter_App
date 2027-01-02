import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:mesh_mapper/models/noise_floor_session.dart';
import 'package:mesh_mapper/models/log_entry.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/activity_details.dart';
import 'package:mesh_mapper/models/scope_log_entry.dart';
import 'package:mesh_mapper/models/scope_marker.dart';
import 'package:mesh_mapper/services/noise_floor_session_store.dart';

/// The History tab's recording session lived only in memory until the mode
/// stopped, so an app killed mid-drive lost the whole entry (graph, ping
/// markers, view on map). It is now checkpointed while it runs, and a
/// checkpoint left open by a kill is closed at the next launch.
void main() {
  late Directory directory;
  const boxName = 'noise_floor_sessions';

  // Registered once: Hive.resetAdapters() also drops Hive's own DateTime
  // adapter, which these models need.
  setUpAll(() {
    Hive.registerAdapter(NoiseFloorSampleAdapter());
    Hive.registerAdapter(PingEventTypeAdapter());
    Hive.registerAdapter(MarkerRepeaterInfoAdapter());
    Hive.registerAdapter(PingEventMarkerAdapter());
    Hive.registerAdapter(NoiseFloorSessionAdapter());
  });

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('nf-sessions-');
    Hive.init(directory.path);
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  final t0 = DateTime(2026, 11, 8, 9);

  test('Discovery misses stay Discovery in Alpha, even with DROP enabled',
      () {
    final missed = discoveryHistoryType(success: false, reportDrop: true);
    expect(historyActivityLabel(missed), ServerConfig.isAlpha ? 'Discovery' : 'Flood');
    expect(discoveryHistoryType(success: false, reportDrop: false),
        PingEventType.discFail);
    expect(discoveryHistoryType(success: true, reportDrop: true),
        PingEventType.discSuccess);
  });

  test('History preserves room replies and missed Trace targets after restart',
      () async {
    final box = await Hive.openBox<NoiseFloorSession>(boxName);
    final room = DiscoveredNodeEntry(
        repeaterId: 'AB', nodeType: 'ROOM', localSnr: -2, localRssi: -95,
        remoteSnr: 0, pubkeyHex: 'AB' * 32);
    final drive = NoiseFloorSession(
        id: 'fixture', mode: 'passive', startTime: t0, endTime: t0,
        markers: [
          PingEventMarker(timestamp: t0, noiseFloor: -112, latitude: 45,
              longitude: -75, type: PingEventType.discSuccess,
              repeaters: [MarkerRepeaterInfo.fromDiscovery(room),
                MarkerRepeaterInfo(repeaterId: 'CC', snr: 8, rssi: -80)]),
          PingEventMarker(timestamp: t0, noiseFloor: -112, latitude: 45,
              longitude: -75, type: PingEventType.traceFail, traceTarget: 'BE'),
        ]);
    await box.put(drive.id, drive);
    await box.close();
    final reopened = await Hive.openBox<NoiseFloorSession>(boxName);
    final markers = reopened.values.single.markers;
    final nodes = markers.first.repeaters!;
    expect(nodes.first.asDiscovery.nodeTypeLabel, '(RM)');
    expect(nodes.first.asDiscovery.hasRemoteSnr, isTrue);
    expect(nodes.first.asDiscovery.remoteSnr, 0);
    expect(nodes.last.asDiscovery.hasRemoteSnr, isFalse);
    expect(nodes.last.asDiscovery.nodeTypeLabel, isEmpty);
    expect(markers.last.traceTarget, 'BE');
    expect(markers.last.repeaters, isNull);
  });

  test('a later receipt after a restart updates only its retained drive', () async {
    final box = await Hive.openBox<NoiseFloorSession>(boxName);
    final drive = NoiseFloorSession(
        id: '00112233-4455-6677-8899-aabbccddeeff',
        mode: 'passive', startTime: t0, endTime: t0,
        activity: {'grid': 100, 'cells': {'yow/1/2': 2}, 'answered': 4});
    await box.put(drive.id, drive);
    await box.close();
    final reopened = await Hive.openBox<NoiseFloorSession>(boxName);
    final loaded = (await loadStoredNoiseFloorSessions(reopened)).single;
    expect(loaded.confirm((drive: drive.driveRef!, region: 'YOW',
        name: 'Ottawa', count: 1)), isTrue);
    await reopened.put(loaded.id, loaded);
    await reopened.close();
    final saved = (await Hive.openBox<NoiseFloorSession>(boxName)).values.single;
    expect(saved.activity!['regions']['YOW']['count'], 1);
    expect(saved.activity!['answered'], 4);
    expect(saved.coverage!.totals, {2: 1});
  });

  NoiseFloorSession session(String id, DateTime start,
          {DateTime? end, int samples = 0}) =>
      NoiseFloorSession(
        id: id,
        startTime: start,
        endTime: end,
        mode: 'passive',
        samples: [
          for (var i = 0; i < samples; i++)
            NoiseFloorSample(
                timestamp: start.add(Duration(seconds: 5 * i)),
                noiseFloor: -110),
        ],
      );

  Future<Box<NoiseFloorSession>> open() =>
      Hive.openBox<NoiseFloorSession>(boxName);

  /// What a kill does: the process goes away without ending the session.
  Future<Box<NoiseFloorSession>> killAndRelaunch() async {
    await Hive.close();
    return open();
  }

  test('restart keeps late activity and coverage without a new noise sample', () async {
    final box = await open();
    final drive = NoiseFloorSession(
      id: '1234',
      mode: 'passive',
      startTime: DateTime.fromMillisecondsSinceEpoch(1),
      activity: {'grid': 100, 'sent': 1, 'cells': {'yow/1/2': 0}},
    );
    final checkpoint = NoiseFloorCheckpoint();
    await checkpoint.write(box, drive);
    drive.activity!['sent'] = 2;
    drive.activity!['cells']['yow/1/2'] = 2;
    await checkpoint.write(box, drive);
    final after =
        (await loadStoredNoiseFloorSessions(await killAndRelaunch())).single;
    expect(after.endTime!.millisecondsSinceEpoch, drive.activity!['checkpointMs']);
    expect(after.activity!['sent'], 2);
    expect(after.coverage!.totals, {2: 1});
  });

  ScopeMarker request(int seconds) => ScopeMarker(
      sentAt: t0.add(Duration(seconds: seconds, microseconds: 123)),
      latitude: 45.1,
      longitude: -75.2,
      repeaterId: 'AABBCC',
      discoveryRssi: -91,
      discoverySnr: 3.5);

  ScopeLogEntry outcome(ScopeMarker marker, ScopeLogOutcome result) =>
      ScopeLogEntry(
        timestamp: marker.sentAt.add(const Duration(seconds: 2)),
        latitude: 45,
        longitude: -75,
        repeaterId: marker.repeaterId,
        pubkeyHex: 'AB' * 32,
        outcome: result,
        scopes: result == ScopeLogOutcome.noResponse ? null : ['yow', 'onqc'],
      );

  test(
      'scope-only changes checkpoint independently and reopen on the right drive',
      () async {
    var box = await open();
    final live = session('drive', t0);
    final checkpoint = NoiseFloorCheckpoint();
    expect(await checkpoint.write(box, live), isTrue);
    final reply = request(2);
    reply.finish(outcome(reply, ScopeLogOutcome.answered),
        signal: (snr: 8.25, rssi: -82));
    live.recordScope(reply);
    expect(await checkpoint.write(box, live), isTrue);
    final timeout = request(10);
    timeout.finish(outcome(timeout, ScopeLogOutcome.noResponse));
    live.recordScope(timeout);
    expect(await checkpoint.write(box, live), isTrue);
    expect(await checkpoint.write(box, live), isFalse);
    box = await killAndRelaunch();
    final drive = (await loadStoredNoiseFloorSessions(box)).single;
    expect(drive.markers, isEmpty);
    final pins = drive.scopeRecords.map(ScopeMarker.fromHistory).toList();
    expect(pins, hasLength(2));
    expect(pins.first.pending, isFalse);
    expect(pins.first.sentAt, reply.sentAt);
    expect(pins.first.latitude, 45.1);
    expect(pins.first.longitude, -75.2);
    expect(pins.first.result!.latitude, 45);
    expect(pins.first.result!.scopes, ['yow', 'onqc']);
    expect(pins.first.result!.pubkeyHex, reply.result!.pubkeyHex);
    expect(pins.first.replySignal, reply.replySignal);
    expect(pins.last.timedOut, isTrue);
    expect(pins.last.replySignal, isNull);
    expect(pins.last.discoverySnr, 3.5);
    expect(pins.last.discoveryRssi, -91);
    expect(drive.endTime, timeout.result!.timestamp);
  });

  test('only finalized map results belong to the drive that sent them',
      () async {
    var box = await open();
    final live = session('a', t0);
    final pending = request(1);
    live.recordScope(pending);
    pending.finish(null);
    live.recordScope(pending);
    final error = request(3);
    error.finish(outcome(error, ScopeLogOutcome.radioError));
    live.recordScope(error);
    final withheld = request(6);
    withheld.finish(outcome(withheld, ScopeLogOutcome.withheldHourlyCap));
    live.recordScope(withheld);
    live.endTime = t0.add(const Duration(seconds: 10));
    final late = request(9);
    late.finish(outcome(late, ScopeLogOutcome.noResponse));
    live.recordScope(late);
    await saveEndedNoiseFloorSession(box, [], live);
    await saveEndedNoiseFloorSession(
        box, [], session('b', live.endTime!, end: live.endTime));
    box = await killAndRelaunch();
    expect(box.get('b')!.scopeRecords, isEmpty);
    final pin = ScopeMarker.fromHistory(box.get('a')!.scopeRecords.single);
    expect(pin.result!.outcome, ScopeLogOutcome.withheldHourlyCap);
    expect(pin.result!.scopes, ['yow', 'onqc']);
    expect(pin.replySignal, isNull);
  });

  group('checkpoint, kill, relaunch', () {
    test('the session comes back closed at its last sample', () async {
      var box = await open();
      final live = session('live', t0, samples: 3);
      live.markers.add(PingEventMarker(
          timestamp: t0.add(const Duration(seconds: 7)),
          type: PingEventType.discSuccess,
          noiseFloor: -108,
          latitude: 45,
          longitude: -75));
      final checkpoint = NoiseFloorCheckpoint();
      expect(await checkpoint.write(box, live), isTrue);
      live.samples.add(NoiseFloorSample(
          timestamp: t0.add(const Duration(minutes: 4)), noiseFloor: -105));
      expect(await checkpoint.write(box, live), isTrue);

      box = await killAndRelaunch();
      final stored = await loadStoredNoiseFloorSessions(box);

      expect(stored, hasLength(1));
      expect(stored.single.id, 'live');
      expect(stored.single.isActive, isFalse);
      expect(stored.single.endTime, t0.add(const Duration(minutes: 4)));
      expect(stored.single.samples, hasLength(4));
      expect(stored.single.markers.single.latitude, 45);

      // The close is written back, so a later launch reads it closed too.
      box = await killAndRelaunch();
      expect(box.get('live')!.endTime, t0.add(const Duration(minutes: 4)));
    });

    test('a marker later than the last sample sets the end', () {
      final s = session('s', t0, samples: 2)
        ..markers.add(PingEventMarker(
            timestamp: t0.add(const Duration(minutes: 1)),
            type: PingEventType.txFail,
            noiseFloor: -100));
      expect(interruptedNoiseFloorSessionEnd(s),
          t0.add(const Duration(minutes: 1)));
    });

    test('a session with nothing recorded ends at its start', () {
      expect(interruptedNoiseFloorSessionEnd(session('s', t0)), t0);
    });

    test('closed sessions load unchanged, newest first', () async {
      final box = await open();
      await box.put('old', session('old', t0, end: t0, samples: 1));
      await box.put(
          'new',
          session('new', t0.add(const Duration(hours: 1)),
              end: t0.add(const Duration(hours: 2)), samples: 1));
      final stored = await loadStoredNoiseFloorSessions(box);
      expect(stored.map((s) => s.id), ['new', 'old']);
      expect(stored.first.endTime, t0.add(const Duration(hours: 2)));
    });

    test('a recovered session past the cap drops the oldest', () async {
      var box = await open();
      for (var i = 0; i < maxStoredNoiseFloorSessions; i++) {
        final start = t0.add(Duration(hours: i));
        await box.put('s$i', session('s$i', start, end: start, samples: 1));
      }
      await NoiseFloorCheckpoint().write(
          box, session('live', t0.add(const Duration(days: 1)), samples: 2));

      box = await killAndRelaunch();
      final stored = await loadStoredNoiseFloorSessions(box);

      expect(stored, hasLength(maxStoredNoiseFloorSessions));
      expect(stored.first.id, 'live');
      expect(stored.map((s) => s.id), isNot(contains('s0')));
      expect(box.length, maxStoredNoiseFloorSessions);
      expect(box.containsKey('s0'), isFalse);
    });
  });

  group('checkpoint writes', () {
    test('nothing new since the last write skips it', () async {
      final box = await open();
      final live = session('live', t0, samples: 2);
      final checkpoint = NoiseFloorCheckpoint();
      expect(await checkpoint.write(box, live), isTrue);
      expect(await checkpoint.write(box, live), isFalse);
      live.markers.add(PingEventMarker(
          timestamp: t0, type: PingEventType.rx, noiseFloor: -110));
      expect(await checkpoint.write(box, live), isTrue);
    });

    test('an ended session is never checkpointed', () async {
      final box = await open();
      final ended = session('done', t0, end: t0, samples: 2);
      expect(await NoiseFloorCheckpoint().write(box, ended), isFalse);
      expect(box.isEmpty, isTrue);
    });

    test('no box writes nothing', () async {
      expect(
          await NoiseFloorCheckpoint().write(null, session('s', t0)), isFalse);
    });
  });

  group('ending a session', () {
    test('a session never checkpointed is stored as before', () async {
      final box = await open();
      final stored = <NoiseFloorSession>[];
      final live = session('live', t0, samples: 2)
        ..endTime = t0.add(const Duration(minutes: 1));
      await saveEndedNoiseFloorSession(box, stored, live);
      expect(stored.map((s) => s.id), ['live']);
      expect(box.get('live')!.endTime, t0.add(const Duration(minutes: 1)));
    });

    test('a checkpointed session is stored once, not twice', () async {
      final box = await open();
      final stored = <NoiseFloorSession>[];
      final live = session('live', t0, samples: 2);
      await NoiseFloorCheckpoint().write(box, live);
      live.endTime = t0.add(const Duration(minutes: 1));
      await saveEndedNoiseFloorSession(box, stored, live);
      expect(stored, hasLength(1));
      expect(box.length, 1);
      expect(box.get('live')!.endTime, t0.add(const Duration(minutes: 1)));
    });

    test('the cap of 10 holds with a checkpoint in the box', () async {
      final box = await open();
      final stored = <NoiseFloorSession>[];
      for (var i = maxStoredNoiseFloorSessions - 1; i >= 0; i--) {
        final start = t0.add(Duration(hours: i));
        final s = session('s$i', start, end: start, samples: 1);
        await box.put(s.id, s);
        stored.add(s);
      }
      final live = session('live', t0.add(const Duration(days: 1)));
      await NoiseFloorCheckpoint().write(box, live);
      expect(box.length, maxStoredNoiseFloorSessions + 1);

      live.endTime = live.startTime.add(const Duration(minutes: 5));
      await saveEndedNoiseFloorSession(box, stored, live);

      expect(stored, hasLength(maxStoredNoiseFloorSessions));
      expect(stored.first.id, 'live');
      expect(stored.map((s) => s.id), isNot(contains('s0')));
      expect(box.length, maxStoredNoiseFloorSessions);
      expect(box.containsKey('s0'), isFalse);
    });

    test('with no box the list still updates', () async {
      final stored = <NoiseFloorSession>[];
      final live = session('live', t0)..endTime = t0;
      await saveEndedNoiseFloorSession(null, stored, live);
      expect(stored.single.id, 'live');
    });
  });
}
