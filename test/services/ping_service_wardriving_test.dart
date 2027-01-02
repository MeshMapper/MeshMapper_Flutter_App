import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:mesh_mapper/models/connection_state.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/app_auth/drive_deadline.dart';
import 'package:mesh_mapper/services/app_auth/tag_reservations.dart';
import 'package:mesh_mapper/services/countdown_timer_service.dart';
import 'package:mesh_mapper/services/fix_altitude.dart';
import 'package:mesh_mapper/services/gps_service.dart';
import 'package:mesh_mapper/services/meshcore/connection.dart';
import 'package:mesh_mapper/services/meshcore/mapping_datagram.dart';
import 'package:mesh_mapper/services/ping_service.dart';
import 'package:mesh_mapper/services/recent_coverage_service.dart';
import 'package:mesh_mapper/services/wakelock_service.dart';
import 'package:mesh_mapper/services/wardriving_schedule.dart';

class _Gps extends Fake implements GpsService {
  double lat = 45;
  @override
  Position get lastPosition => Position(
      latitude: lat,
      longitude: -75,
      accuracy: 2,
      timestamp: DateTime.now(),
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0);
  @override
  Future<Position> getFreshPosition({Duration? timeout}) async {
    lat += .001;
    return lastPosition;
  }

  @override
  GpsStatus get status => GpsStatus.locked;
  @override
  bool get isAirborne => false;
  @override
  bool isAccuracyAcceptableForPing(Position position) => true;
  @override
  bool canPingAtPosition(Position position) => true;
  @override
  double get configuredMinDistance => 25;
  @override
  void markActivityPosition(Position position) {}
  @override
  void markPingPosition(Position position) {}
  @override
  FixAltitude fixAltitudeOf(Position position) => const FixAltitude.unknown();
}

class _Radio extends Fake implements MeshCoreConnection {
  _Radio(this.time);
  final FakeAsync time;
  final sweeps = <int>[];
  final floods = <int>[];
  Completer<void>? writeGate;
  final sizes = <int>[];
  @override
  ConnectionStep get currentStep => ConnectionStep.connected;
  @override
  int? get lastNoiseFloor => null;
  @override
  MappingCodec get mappingCodec => MappingCodec.fixture;
  @override
  Stream<({Uint8List raw, double snr, int rssi})> get controlDataStream =>
      const Stream.empty();
  @override
  Future<({Uint8List tag, DateTime sentAt})> sendDiscoveryRequest() async {
    RadioPermit.current!.submitting();
    sweeps.add(time.elapsed.inSeconds);
    return (tag: Uint8List(4), sentAt: DateTime.now());
  }

  @override
  Future<void> sendPing(MappingDatagram packet, {required int hopBytes}) async {
    await writeGate?.future;
    RadioPermit.current!.submitting();
    floods.add(time.elapsed.inSeconds);
    // One tag plus header fits in two blocks. A coordinate suffix would not.
    sizes.add(packet.group.length);
  }
}

class _Wake extends Fake implements WakelockService {
  @override
  Future<void> enable() async {}
  @override
  Future<void> disable() async {}
  @override
  Future<void> dispose() async {}
}

class _Queue extends Fake implements ApiQueueService {}

void main() {
  void drive(void Function(FakeAsync, _Radio, PingService) body,
      {int? minimum = 60,
      Duration? reconnectAt,
      Duration? manualAt,
      String destination = 'YOW'}) {
    fakeAsync((time) {
      final radio = _Radio(time);
      final timing = WardrivingTiming();
      PingService connect({bool restore = false}) {
        final ping = PingService(
          wardrivingTiming: timing,
          wardrivingClock: () => time.elapsed.inMilliseconds,
          radioPermit: (_) => RadioPermit(() => true),
          gpsService: _Gps(),
          connection: radio,
          apiQueue: _Queue(),
          wakelockService: _Wake(),
          cooldownTimer: CooldownTimer(),
          manualPingCooldownTimer: ManualPingCooldownTimer(),
          rxWindowTimer: RxWindowTimer(),
          discoveryWindowTimer: DiscoveryWindowTimer(),
          deviceId: 'TEST',
        );
        ping.wardrivingMember = () => restore ? destination : 'YOW';
        ping.wardrivingMinimumSeconds = () => minimum;
        ping.getPowerLevel = () => 1;
        ping.getSessionId = () => 'AAA-20261228-0001';
        ping.getBroadcastCoords = () => true;
        ping.reserveTag = (_, __) async => const IssuedTag(1, '2YVNPAr5OIw');
        ping.finishTag = (_, __, ___) async {};
        ping.enableAutoPing(passiveMode: true, restore: restore);
        time.flushMicrotasks();
        return ping;
      }

      var ping = connect();
      if (reconnectAt != null) {
        if (manualAt != null) {
          time.elapse(manualAt);
          ping.sendTxPing();
        }
        time.elapse(reconnectAt - time.elapsed);
        ping.dispose();
        time.flushMicrotasks();
        ping = connect(restore: true);
      }
      body(time, radio, ping);
      ping.dispose();
      time.flushMicrotasks();
    });
  }

  test('replacing a transport keeps the radio cooldown and both offsets', () {
    drive((time, radio, ping) {
      expect(ping.getRemainingManualCooldownSeconds(), 10);
      expect(radio.sweeps, [0]);
      time.elapse(const Duration(seconds: 8));
      expect(ping.wardrivingManualReady, isFalse);
      ping.sendTxPing();
      time.elapse(const Duration(seconds: 50));
      expect(radio.sweeps, [0, 30, 60]);
      expect(radio.floods, [15, 75]);
    }, reconnectAt: const Duration(seconds: 20));
  });

  test('a reconnect keeps the slot replaced by a manual send', () {
    drive((time, radio, ping) {
      time.elapse(const Duration(seconds: 92));
      expect(radio.sweeps, [0, 30, 60, 90, 120]);
      expect(radio.floods, [15, 40, 135]);
    },
        manualAt: const Duration(seconds: 40),
        reconnectAt: const Duration(seconds: 47));
  });

  test('a different member gets its own slots after a reconnect', () {
    drive((time, radio, ping) {
      time.elapse(const Duration(seconds: 92));
      expect(radio.sweeps, [0, 30, 60, 90, 120]);
      expect(radio.floods, [15, 40, 75, 135]);
    },
        manualAt: const Duration(seconds: 40),
        reconnectAt: const Duration(seconds: 47),
        destination: 'YGK');
  });

  test('Discovery is independent of a flood slot', () {
    drive((time, radio, ping) {
      time.elapse(const Duration(seconds: 61));
      expect(radio.sweeps, [0, 30, 60]);
      expect(radio.floods, isEmpty);
      expect(ping.wardrivingManualReady, isFalse);
    }, minimum: null);
  });

  test('default interval delivers timed floods without a coordinate suffix',
      () {
    drive((time, radio, ping) {
      time.elapse(const Duration(seconds: 137));
      expect(radio.sweeps, [0, 30, 60, 90, 120]);
      expect(radio.floods, [15, 75, 135]);
      expect(radio.sizes, [35, 35, 35]);
      ping.disableAutoPing();
      time.elapse(const Duration(seconds: 16));
      expect(ping.autoPingEnabled, isFalse);
      expect(radio.sweeps.last, 120);
    });
  });

  test('too late for manual ping leaves Discovery and the next flood intact',
      () {
    drive((time, radio, ping) {
      time.elapse(const Duration(seconds: 56));
      expect(ping.wardrivingManualReady, isFalse);
      ping.sendTxPing();
      time.elapse(const Duration(seconds: 21));
      expect(radio.sweeps, [0, 30, 60]);
      expect(radio.floods, [15, 75]);
    });
  });

  test('Stop keeps the active Discovery reply window and cancels the next slot',
      () {
    drive((time, radio, ping) {
      time.elapse(const Duration(seconds: 1));
      ping.disableAutoPing();
      time.flushMicrotasks();
      expect(ping.pendingDisable, isTrue);
      expect(ping.isDiscoveryListening, isTrue);
      time.elapse(const Duration(seconds: 30));
      expect(ping.autoPingEnabled, isFalse);
      expect(radio.sweeps, [0]);
      expect(radio.floods, isEmpty);
    });
  });

  test('shared radio holds both clock origins and the manual cooldown', () {
    drive((time, radio, ping) {
      time.elapse(const Duration(seconds: 20));
      expect(radio.floods, [15]);
      expect(ping.getRemainingManualCooldownSeconds(), 10);
      ping.sendTxPing();
      time.elapse(const Duration(seconds: 10));
      expect(ping.wardrivingManualReady, isFalse);
      time.elapse(const Duration(seconds: 40));
      expect(ping.wardrivingManualReady, isTrue);
      ping.sendTxPing();
      time.elapse(const Duration(seconds: 70));
      expect(radio.sweeps, [0, 30, 60, 90, 120]);
      expect(radio.floods, [15, 70, 135]);
      ping.disableAutoPing();
      time.elapse(const Duration(seconds: 100));
      expect(radio.sweeps.length, 5);
      expect(radio.floods.length, 3);
    });
  });

  test('lost permission cancels a queued write without shifting Discovery', () {
    drive((time, radio, ping) {
      radio.writeGate = Completer<void>();
      time.elapse(const Duration(seconds: 16));
      ping.wardrivingMinimumSeconds = () => null;
      ping.refreshWardrivingPermission();
      radio.writeGate!.complete();
      time.elapse(const Duration(seconds: 44));
      expect(radio.floods, isEmpty);
      expect(ping.isInManualCooldown(), isFalse);
      ping.wardrivingMinimumSeconds = () => 120;
      ping.refreshWardrivingPermission();
      time.elapse(const Duration(seconds: 76));
      expect(radio.floods, [135]);
      expect(radio.sweeps, [0, 30, 60, 90, 120]);
    });
  });

  test('a visible transfer preserves both offsets and actual cooldown', () {
    drive((time, radio, ping) {
      time.elapse(const Duration(seconds: 21));
      ping.forceDisableAutoPing(crossingBorder: true);
      time.elapse(const Duration(seconds: 2));
      ping.wardrivingMinimumSeconds = () => 120;
      ping.enableAutoPing(passiveMode: true, restore: true);
      time.flushMicrotasks();
      expect(ping.getRemainingManualCooldownSeconds(), 7);
      time.elapse(const Duration(seconds: 53));
      expect(radio.sweeps, [0, 30, 60]);
      expect(radio.floods, [15]);
      // Admission at the next border misses 90 and 105. No catch-up.
      ping.forceDisableAutoPing(crossingBorder: true);
      time.elapse(const Duration(seconds: 34));
      ping.wardrivingMinimumSeconds = () => 30;
      ping.enableAutoPing(passiveMode: true, restore: true);
      time.elapse(const Duration(seconds: 27));
      expect(radio.sweeps, [0, 30, 60, 120]);
      expect(radio.floods, [15, 135]);
    }, minimum: 30);
  });

  test('a held flood releases once without moving the next Discovery', () {
    drive((time, radio, ping) {
      ping.checkRecentCoverage = (_, __, kind) => kind == BankedPingType.tx
          ? RecentCoverage.covered
          : RecentCoverage.clear;
      time.elapse(const Duration(seconds: 17));
      expect(ping.bankedPing, BankedPingType.tx);
      ping.checkRecentCoverage = (_, __, ___) => RecentCoverage.clear;
      expect(ping.maybeSendBankedPing(_Gps().lastPosition), isTrue);
      time.elapse(const Duration(seconds: 15));
      expect(radio.floods, [17]);
      expect(radio.sweeps, [0, 30]);
    });
  });
}
