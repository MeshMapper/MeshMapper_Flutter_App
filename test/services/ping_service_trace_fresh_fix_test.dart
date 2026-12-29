import 'package:mesh_mapper/services/meshcore/mapping_datagram.dart';
import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:mesh_mapper/models/connection_state.dart';
import 'package:mesh_mapper/models/device_model.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/countdown_timer_service.dart';
import 'package:mesh_mapper/services/fix_altitude.dart';
import 'package:mesh_mapper/services/gps_service.dart';
import 'package:mesh_mapper/services/app_auth/drive_deadline.dart';
import 'package:mesh_mapper/services/meshcore/connection.dart';
import 'package:mesh_mapper/services/ping_service.dart';
import 'package:mesh_mapper/services/wakelock_service.dart';

/// A trace send must take a fresh GPS fix like TX and discovery do. On iOS in
/// the background the position stream is quiet, so the fresh fix each ping
/// takes is the only sample that feeds the airborne latch; a trace session
/// that reads the cached position would never be ended by the block.

class _FakeGps implements GpsService {
  @override
  FixAltitude fixAltitudeOf(Position position) => const FixAltitude.unknown();

  Position? position;
  Position? fresh;
  int freshCalls = 0;
  final List<Position> activityMarks = [];

  @override
  GpsStatus get status => GpsStatus.locked;

  @override
  Position? get lastPosition => position;

  @override
  Future<Position?> getFreshPosition(
      {Duration timeout = const Duration(seconds: 3)}) {
    freshCalls++;
    return Future.value(fresh ?? position);
  }

  @override
  bool isAccuracyAcceptableForPing(Position position) => true;

  @override
  bool get isAirborne => false;

  @override
  bool canPingAtPosition(Position position) => true;

  @override
  double get configuredMinDistance => 25.0;

  @override
  void markPingPosition(Position position) {}

  @override
  void markActivityPosition(Position position) => activityMarks.add(position);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('GpsService.${invocation.memberName}');
}

class _FakeConnection implements MeshCoreConnection {
  @override
  ConnectionStep get currentStep => ConnectionStep.connected;

  @override
  DeviceModel? get deviceModel => null;

  @override
  int? get lastNoiseFloor => null;

  @override
  MappingCodec get mappingCodec => MappingCodec.fixture;

  @override
  Stream<({Uint8List raw, double snr, int rssi})> get controlDataStream =>
      const Stream.empty();

  @override
  Stream<Uint8List> get traceDataStream => replies.stream;
  final replies = StreamController<Uint8List>.broadcast();
  final posted = <String>[];

  final targets = <List<int>>[];

  @override
  Future<Uint8List> sendTracePath(Uint8List repeaterIdBytes,
          {int hopBytes = 1}) {
    targets.add(repeaterIdBytes);
    return Future.value(Uint8List(4));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('MeshCoreConnection.${invocation.memberName}');
}

class _FakeApiQueue implements ApiQueueService {
  _FakeApiQueue(this.posted);
  final List<String> posted;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #enqueueTrace) {
      posted.add(invocation.namedArguments[#repeaterId] as String);
    }
    if (invocation.memberName.toString().contains('enqueue')) {
      return Future<void>.value();
    }
    throw UnimplementedError('ApiQueueService.${invocation.memberName}');
  }
}

class _FakeWakelock implements WakelockService {
  @override
  bool get isEnabled => false;

  @override
  Future<void> enable() async {}

  @override
  Future<void> disable() async {}

  @override
  Future<void> dispose() async {}
}

Position _pos(double lat, double lon, {int ageSeconds = 0}) => Position(
      latitude: lat,
      longitude: lon,
      timestamp: DateTime.now().subtract(Duration(seconds: ageSeconds)),
      accuracy: 5.0,
      altitude: 0.0,
      altitudeAccuracy: 1.0,
      heading: 0.0,
      headingAccuracy: 1.0,
      speed: 0.0,
      speedAccuracy: 1.0,
    );

PingService _buildService(_FakeGps gps, _FakeConnection conn,
        {int Function() now = elapsedMilliseconds}) => PingService(
      wardrivingClock: now,
      radioPermit: (_) => RadioPermit(() => true),
      gpsService: gps,
      connection: conn,
      apiQueue: _FakeApiQueue(conn.posted),
      wakelockService: _FakeWakelock(),
      cooldownTimer: CooldownTimer(),
      manualPingCooldownTimer: ManualPingCooldownTimer(),
      rxWindowTimer: RxWindowTimer(),
      discoveryWindowTimer: DiscoveryWindowTimer(),
      deviceId: 'TEST',
    );

void main() {
  test('switch preserves in-flight attribution and waits for the scheduled slot', () {
    fakeAsync((time) {
      final gps = _FakeGps()..position = _pos(45, -75);
      final radio = _FakeConnection();
      final ping = _buildService(gps, radio,
          now: () => time.elapsed.inMilliseconds)
        ..traceHopBytes = 2
        ..setAutoPingInterval(15000);
      expect(ping.switchTraceTarget('AB00'), isFalse);
      ping.enableAutoPing(targetedMode: true, targetRepeaterId: 'AB00');
      time.elapse(const Duration(seconds: 1));
      expect(ping.switchTraceTarget('11'), isFalse);
      expect(ping.switchTraceTarget('ZZZZ'), isFalse);
      expect(ping.switchTraceTarget('CAFE'), isTrue);
      radio.replies.add(Uint8List.fromList(
          [0, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0xab, 0, 12, 24]));
      gps.fresh = _pos(45.1, -75.1);
      time.elapse(const Duration(seconds: 18));
      expect(radio.posted, ['AB00']);
      expect(radio.targets, hasLength(1));
      time.elapse(const Duration(seconds: 1));
      expect(radio.targets, [[0xab, 0], [0xca, 0xfe]]);
      ping.dispose();
      radio.replies.close();
    });
  });

  test('transfer preserves the Trace target and remaining interval', () {
    fakeAsync((time) {
      final gps = _FakeGps()..position = _pos(45, -75);
      final radio = _FakeConnection();
      final ping = _buildService(gps, radio,
          now: () => time.elapsed.inMilliseconds)
        ..wardrivingMinimumSeconds = (() => null)
        ..traceHopBytes = 4
        ..setAutoPingInterval(15000);
      const target = '12345678';
      ping.enableAutoPing(targetedMode: true, targetRepeaterId: target);
      time.elapse(const Duration(seconds: 8));
      ping.forceDisableAutoPing(crossingBorder: true);
      time.elapse(const Duration(seconds: 2));
      gps.fresh = _pos(45.1, -75.1);
      ping.enableAutoPing(targetedMode: true, targetRepeaterId: target,
          restore: true);
      time.elapse(const Duration(seconds: 9));
      expect(radio.targets, hasLength(1));
      time.elapse(const Duration(seconds: 1));
      expect(radio.targets, [
        [0x12, 0x34, 0x56, 0x78],
        [0x12, 0x34, 0x56, 0x78],
      ]);
      ping.dispose();
    });
  });

  test('a trace skips stale coordinates and retries with the next fix', () {
    fakeAsync((async) {
      final gps = _FakeGps()..position = _pos(45, -75, ageSeconds: 54);
      final ping = _buildService(gps, _FakeConnection());
      ping.enableAutoPing(targetedMode: true, targetRepeaterId: '4e');
      async.flushMicrotasks();
      expect(gps.activityMarks, isEmpty);
      expect(ping.pingInProgress, isFalse);

      gps.fresh = _pos(45.1, -75.1);
      async.elapse(const Duration(seconds: 30));
      expect(gps.activityMarks, [gps.fresh]);
      ping.dispose();
    });
  });

  test('a trace send takes a fresh fix and traces from it', () {
    fakeAsync((async) {
      final cached = _pos(45.0, -75.0);
      final fresh = _pos(45.1, -75.1);
      final gps = _FakeGps()
        ..position = cached
        ..fresh = fresh;
      final conn = _FakeConnection();
      final ping = _buildService(gps, conn);

      ping.enableAutoPing(targetedMode: true, targetRepeaterId: '4e');
      async.flushMicrotasks();

      expect(gps.freshCalls, 1,
          reason: 'the trace must ask the hardware for a fresh fix');
      expect(gps.activityMarks, [fresh],
          reason:
              'the trace must be stamped with the fresh fix, not the cache');
      ping.dispose();
    });
  });
}
