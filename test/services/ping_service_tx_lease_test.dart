import 'package:mesh_mapper/services/app_auth/drive_deadline.dart';
import 'package:mesh_mapper/services/app_auth/tag_reservations.dart';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:mesh_mapper/models/connection_state.dart';
import 'package:mesh_mapper/models/ping_data.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/countdown_timer_service.dart';
import 'package:mesh_mapper/services/fix_altitude.dart';
import 'package:mesh_mapper/services/gps_service.dart';
import 'package:mesh_mapper/services/meshcore/mapping_datagram.dart';
import 'package:mesh_mapper/services/meshcore/packet_metadata.dart';
import 'package:mesh_mapper/services/meshcore/protocol_constants.dart';
import 'package:mesh_mapper/services/meshcore/tx_tracker.dart';
import 'package:mesh_mapper/services/ping_service.dart';
import 'package:mesh_mapper/services/wakelock_service.dart';

import 'meshcore/scope_test_support.dart';

/// A TX that queues behind a scope lease must not spend its echo window
/// waiting. The real PingService, connection, lease and TxTracker run
/// together: the lease holds the write gate for 3.5 s, and an echo that
/// arrives 2 s after the TX actually went out must still count.

class _FakeGps implements GpsService {
  @override
  FixAltitude fixAltitudeOf(Position position) => FixAltitude.known(
      meters: 84.0, reference: AltitudeReference.msl, accuracy: 6.0);

  final Position position = Position(
    latitude: 45.0,
    longitude: -75.0,
    timestamp: DateTime.now(),
    accuracy: 5.0,
    altitude: 0.0,
    altitudeAccuracy: 1.0,
    heading: 0.0,
    headingAccuracy: 1.0,
    speed: 0.0,
    speedAccuracy: 1.0,
  );

  @override
  GpsStatus get status => GpsStatus.locked;

  @override
  Position? get lastPosition => position;

  @override
  bool isAccuracyAcceptableForPing(Position position) => true;

  @override
  bool get isAirborne => false;

  @override
  void markPingPosition(Position position) {}

  @override
  void markActivityPosition(Position position) {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('GpsService.${invocation.memberName}');
}

class _FakeApiQueue implements ApiQueueService {
  final List<String> txHeard = [];
  final List<String> rxHeard = [];
  final List<(double?, String?, double?)> txAltitude = [];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #enqueueTx) {
      txHeard.add(invocation.namedArguments[#heardRepeats] as String);
      txAltitude.add((
        invocation.namedArguments[#altitude] as double?,
        invocation.namedArguments[#altitudeRef] as String?,
        invocation.namedArguments[#altitudeAccuracy] as double?,
      ));
      return Future<void>.value();
    }
    if (invocation.memberName == #enqueueRx) {
      rxHeard.add(invocation.namedArguments[#heardRepeats] as String);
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

PacketMetadata _echo(Uint8List group) => PacketMetadata.fromRawPacket(
    raw: Uint8List.fromList([0x19, 1, 0x4e, ...group]), snr: 5, rssi: -80);

void main() {
  test('expiry behind a radio lease cancels the actual write', () {
    onScopeClock(PollingScopeRadio.new, (async, radio, conn) {
      conn.fixtureCodec = MappingCodec.fixture;
      conn.connect((_) async => null);
      async.elapse(const Duration(seconds: 5));
      final lease = grant(async, conn)!;
      var allowed = true;
      final permit = RadioPermit(() => allowed);
      var held = false;
      permit
          .dispatch(() => conn.sendPing(
              MappingCodec.fixture.encode('2YVNPAr5OIw', 1),
              hopBytes: 1))
          .catchError((Object e) {
        held = e is TransmissionPaused;
      });
      async.flushMicrotasks();
      allowed = false;
      lease.release();
      async.flushMicrotasks();
      expect(radio.count(CommandCodes.sendRawPacket), 0);
      expect(held, true);
    });
  });

  test(
      'force teardown settles the final reservation before a held scope lease opens',
      () {
    onScopeClock(PollingScopeRadio.new, (async, radio, conn) {
      conn.fixtureCodec = MappingCodec.fixture;
      conn.connect((_) async => null);
      async.elapse(const Duration(seconds: 5));
      final lease = grant(async, conn)!;
      final ping = PingService(
        radioPermit: (_) => RadioPermit(() => true),
        gpsService: _FakeGps(),
        connection: conn,
        apiQueue: _FakeApiQueue(),
        wakelockService: _FakeWakelock(),
        cooldownTimer: CooldownTimer(),
        manualPingCooldownTimer: ManualPingCooldownTimer(),
        rxWindowTimer: RxWindowTimer(),
        discoveryWindowTimer: DiscoveryWindowTimer(),
        deviceId: 'TEST',
      );
      final events = <String>[];
      ping.getSessionId = () => 'ZZZ-20261217-0001';
      ping.reserveTag = (_, __) async {
        events.add('reserved');
        return const IssuedTag(2047, '2YVNPAr5OIw');
      };
      ping.finishTag = (_, counter, heard) async {
        expect(heard, isNull);
        events.add('settled $counter');
      };
      ping.onSessionLimitReached = () async {
        events.add('ended');
      };
      ping.sendTxPing();
      async.flushMicrotasks();
      expect(events, ['reserved']);
      ping.waitForTxWindow().then((_) {
        events.add('joined');
      });
      ping.forceDisableAutoPing();
      async.flushMicrotasks();
      expect(events, ['reserved', 'settled 2047', 'ended', 'joined']);
      lease.release();
      async.flushMicrotasks();
      expect(radio.count(CommandCodes.sendRawPacket), 0);
      expect(events.length, 4);
      ping.dispose();
    });
  });

  test(
      'three-byte TX keeps received echo widths and separates forwarded replies',
      () {
    onScopeClock(PollingScopeRadio.new, (async, radio, conn) {
      conn.fixtureCodec = MappingCodec.fixture;
      conn.connect((_) async => null);
      async.elapse(const Duration(seconds: 5));
      expect(conn.mappingCodec, isNotNull);

      final tracker = TxTracker()..carpeaterKeys = ['CD' * 32];
      final queue = _FakeApiQueue();
      final ping = PingService(
        radioPermit: (_) => RadioPermit(() => true),
        gpsService: _FakeGps(),
        connection: conn,
        apiQueue: queue,
        wakelockService: _FakeWakelock(),
        cooldownTimer: CooldownTimer(),
        manualPingCooldownTimer: ManualPingCooldownTimer(),
        rxWindowTimer: RxWindowTimer(),
        discoveryWindowTimer: DiscoveryWindowTimer(),
        deviceId: 'TEST',
        txTracker: tracker,
        hopBytes: 3,
      )
        ..getSessionId = (() => 'PAR-20260611-0013')
        ..reserveTag = ((_, __) async => const IssuedTag(1, '2YVNPAr5OIw'));
      ping.sendTxPing(manual: true);
      async.flushMicrotasks();
      radio.emit([ResponseCodes.ok]);
      async.flushMicrotasks();
      expect(radio.count(CommandCodes.sendRawPacket), 1);
      void receive(int width, List<int> path) {
        final descriptor = ((width - 1) << 6) | (path.length ~/ width);
        tracker.handlePacket(PacketMetadata.fromRawPacket(
            raw: Uint8List.fromList(
                [0x19, descriptor, ...path, ...tracker.sentPayload!]),
            snr: 5,
            rssi: -80));
        async.flushMicrotasks();
      }

      receive(1, [0]);
      receive(2, [0, 0x4e]);
      receive(3, [0, 0x4e, 0x91]);
      receive(2, [0xcd, 0xcd, 0, 0x2a]); // Personal CARpeater
      receive(2, [0xab, 0xcd, 0, 0x3b]); // Multi-hop
      async.elapse(const Duration(seconds: 6));
      expect(queue.txHeard, ['00(5.00),004E(5.00),004E91(5.00),002A(null)']);
      expect(queue.rxHeard, ['003B(5.00)']);
      expect(radio.count(CommandCodes.sendRawPacket), 1);
      ping.dispose();
    });
  });

  test('a TX parked behind a lease starts its echo window when it goes out',
      () {
    onScopeClock(PollingScopeRadio.new, (async, radio, conn) {
      conn.fixtureCodec = MappingCodec.fixture;
      conn.connect((_) async => null);
      async.elapse(const Duration(seconds: 5));
      expect(conn.mappingCodec, isNotNull);

      final tracker = TxTracker();
      final queue = _FakeApiQueue();
      final ping = PingService(
        radioPermit: (_) => RadioPermit(() => true),
        gpsService: _FakeGps(),
        connection: conn,
        apiQueue: queue,
        wakelockService: _FakeWakelock(),
        cooldownTimer: CooldownTimer(),
        manualPingCooldownTimer: ManualPingCooldownTimer(),
        rxWindowTimer: RxWindowTimer(),
        discoveryWindowTimer: DiscoveryWindowTimer(),
        deviceId: 'TEST',
        txTracker: tracker,
      )
        ..getSessionId = (() => 'PAR-20260611-0013')
        ..reserveTag = ((_, __) async => const IssuedTag(1, '2YVNPAr5OIw'));
      TxPing? recorded;
      ping.onTxPing = (txPing) => recorded = txPing;

      final lease = grant(async, conn)!;
      var sent = false;
      ping.sendTxPing(manual: true).then((ok) => sent = ok);
      async.elapse(const Duration(milliseconds: 3500));
      expect(radio.count(CommandCodes.sendRawPacket), 0,
          reason: 'the TX is still parked behind the lease');

      lease.release();
      async.flushMicrotasks();
      expect(radio.count(CommandCodes.sendRawPacket), 1);
      final wentOut = clock.now();
      radio.emit([ResponseCodes.ok]);
      async.flushMicrotasks();
      expect(sent, isTrue);
      expect(recorded?.timestamp, wentOut,
          reason: 'the ping is recorded at the moment it went out');

      async.elapse(const Duration(seconds: 2));
      expect(tracker.isListening, isTrue,
          reason: 'the echo window runs from the send, not from the wait');
      TxEchoResult? result;
      tracker.handlePacket(_echo(tracker.sentPayload!)).then((r) => result = r);
      async.flushMicrotasks();
      expect(result, TxEchoResult.directEcho);
      expect(recorded!.heardRepeaters.single.repeaterId, '4E');

      async.elapse(const Duration(seconds: 4));
      expect(queue.txHeard, ['4E(5.00)']);
      expect(queue.txAltitude, [(84.0, 'msl', 6.0)],
          reason: 'the labelled altitude rides the TX enqueue');
      ping.dispose();
    });
  });
}
