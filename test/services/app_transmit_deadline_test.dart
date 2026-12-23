import 'package:mesh_mapper/services/meshcore/mapping_datagram.dart';
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:mesh_mapper/models/connection_state.dart';
import 'package:mesh_mapper/models/device_model.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/app_auth/drive_deadline.dart';
import 'package:mesh_mapper/services/app_auth/tag_reservations.dart';
import 'package:mesh_mapper/services/countdown_timer_service.dart';
import 'package:mesh_mapper/services/fix_altitude.dart';
import 'package:mesh_mapper/services/gps_service.dart';
import 'package:mesh_mapper/services/meshcore/connection.dart';
import 'package:mesh_mapper/services/ping_service.dart';
import 'package:mesh_mapper/services/recent_coverage_service.dart';
import 'package:mesh_mapper/services/wakelock_service.dart';

import 'drive_fixtures.dart';

class _FakeGps implements GpsService {
  @override
  FixAltitude fixAltitudeOf(Position position) => const FixAltitude.unknown();

  Position? position;
  int freshCalls = 0;

  /// Held open by the test to keep a ping parked on its fresh fix, so
  /// `_pingInProgress` stays latched (standing in for a ping still listening).
  Completer<void>? freshPositionGate;

  @override
  GpsStatus get status => GpsStatus.locked;

  @override
  Position? get lastPosition => position;

  @override
  bool get isAirborne => false;

  @override
  bool isAccuracyAcceptableForPing(Position position) => true;

  @override
  bool canPingAtPosition(Position position) => true;

  @override
  double get configuredMinDistance => 25.0;

  @override
  void markActivityPosition(Position position) {}

  Position? lastMarked;
  @override
  void markPingPosition(Position position) => lastMarked = position;

  @override
  Future<Position?> getFreshPosition(
      {Duration timeout = const Duration(seconds: 3)}) async {
    freshCalls++;
    final gate = freshPositionGate;
    if (gate != null) await gate.future;
    return position;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('GpsService.${invocation.memberName}');
}

class _FakeConnection implements MeshCoreConnection {
  final messages = <String>[];
  Completer<void>? parked;
  Completer<void>? submitted;
  Future<void> write(MappingDatagram value) async {
    if (parked != null) await parked!.future;
    RadioPermit.current!.submitting();
    messages.add(MappingCodec.fixture.accepts(value.group) ? 'data' : 'bad');
    if (submitted != null) await submitted!.future;
  }

  int discoveryTransmits = 0;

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
  Stream<Uint8List> get traceDataStream => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #sendDiscoveryRequest) {
      discoveryTransmits++;
      return Future.value(
          (tag: Uint8List.fromList([1, 2, 3, 4]), sentAt: DateTime.now()));
    }
    if (invocation.memberName == #sendTracePath) {
      messages.add('trace');
      return Future.value(Uint8List(4));
    }
    if (invocation.memberName == #sendPing) {
      return write(invocation.positionalArguments.first as MappingDatagram);
    }
    throw UnimplementedError('MeshCoreConnection.${invocation.memberName}');
  }
}

class _FakeApiQueue implements ApiQueueService {
  @override
  String Function()? get autoModeGetter => () => 'active';
  @override
  String? Function()? get radioConfigGetter => () => 'preset';
  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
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

Position _pos({double lat = 0, double lon = 0}) => Position(
      latitude: lat,
      longitude: lon,
      timestamp: DateTime.now(),
      accuracy: 5.0,
      altitude: 0.0,
      altitudeAccuracy: 1.0,
      heading: 0.0,
      headingAccuracy: 1.0,
      speed: 0.0,
      speedAccuracy: 1.0,
    );

PingService _build(
    _FakeGps gps, _FakeConnection conn, DiscoveryWindowTimer discoveryWindow,
    {RadioPermit Function(RadioAction)? permit}) {
  final service = PingService(
    radioPermit: permit ?? (_) => RadioPermit(() => true),
    gpsService: gps,
    connection: conn,
    apiQueue: _FakeApiQueue(),
    wakelockService: _FakeWakelock(),
    cooldownTimer: CooldownTimer(),
    manualPingCooldownTimer: ManualPingCooldownTimer(),
    rxWindowTimer: RxWindowTimer(),
    discoveryWindowTimer: discoveryWindow,
    deviceId: 'TEST',
  )..checkRecentCoverage = (lat, lon, kind) => RecentCoverage.clear;
  service.getSessionId = () => sid;
  return service;
}

PingService parkedPing(Completer<void> gate) => _build(
    _FakeGps()..position = _pos(),
    _FakeConnection()..parked = gate,
    DiscoveryWindowTimer());

const sid = 'ZZZ-20261217-0001';
void main() {
  testWidgets(
      'Stop remains effective after its backstop and a later manual request is independent',
      (tester) async {
    final radio = _FakeConnection();
    radio.parked = Completer<void>();
    final gps = _FakeGps()..position = _pos();
    final ping = _build(gps, radio, DiscoveryWindowTimer());
    var consumed = 0;
    final outcomes = <(int, String?)>[];
    ping.reserveTag = (_, __) async {
      consumed++;
      return IssuedTag(consumed, token(consumed));
    };
    ping.finishTag = (_, counter, heard) async {
      outcomes.add((counter, heard));
    };
    unawaited(ping.enableAutoPing());
    await tester.pump();
    expect(ping.resumeAfterDrop, true);
    await ping.disableAutoPing();
    expect(ping.pendingDisable, true);
    expect(ping.resumeAfterDrop, false);
    await tester.pump(const Duration(seconds: 13));
    expect(ping.resumeAfterDrop, false);
    radio.parked!.complete();
    await tester.pump();
    expect(radio.messages, isEmpty);
    expect(outcomes, [(1, null)]);
    await tester.pump(const Duration(seconds: 6));
    expect(await ping.sendTxPing(), true);
    expect(radio.messages, ['data']);
    ping.dispose();
  });
  testWidgets('ambiguous radio failure retains pacing and one capture',
      (tester) async {
    final radio = _FakeConnection()..submitted = Completer<void>();
    final gps = _FakeGps()..position = _pos();
    final ping = _build(gps, radio, DiscoveryWindowTimer());
    final outcomes = <(int, String?)>[];
    ping.reserveTag = (_, __) async => IssuedTag(1, token(1));
    ping.finishTag = (_, counter, heard) async {
      outcomes.add((counter, heard));
    };
    final send = ping.sendTxPing();
    await tester.pump();
    radio.submitted!.completeError(Exception('lost reply'));
    await tester.pump();
    expect(await send, true);
    expect(gps.lastMarked, gps.position);
    expect(ping.isInManualCooldown(), true);
    await tester.pump(const Duration(seconds: 8));
    expect(await ping.sendTxPing(), false);
    expect(radio.messages, ['data']);
    expect(outcomes, [(1, 'None')]);
    ping.dispose();
  });

  for (final refusal in [true, false]) {
    testWidgets(
        'interrupted submitted command is bounded, definitive refusal=$refusal',
        (tester) async {
      final radio = _FakeConnection()..submitted = Completer<void>();
      final ping =
          _build(_FakeGps()..position = _pos(), radio, DiscoveryWindowTimer());
      final outcomes = <(int, String?)>[];
      ping.reserveTag = (_, __) async => IssuedTag(1, token(1));
      ping.finishTag = (_, counter, heard) async {
        outcomes.add((counter, heard));
      };
      final send = ping.sendTxPing();
      await tester.pump();
      expect(radio.messages, ['data']);
      var stopped = false;
      final stop = ping.forceDisableAutoPing().then((_) {
        stopped = true;
      });
      await tester.pump();
      expect(stopped, false);
      if (refusal) radio.submitted!.completeError(const TransmissionPaused());
      await tester.pump(const Duration(seconds: 3));
      expect(stopped, true);
      await stop;
      expect(await send, false);
      expect(outcomes, [(1, refusal ? null : 'None')]);
      if (!refusal) radio.submitted!.complete();
      await tester.pump();
      expect(outcomes.length, 1);
      ping.dispose();
    });
  }
  for (final n in [1, 2047]) {
    testWidgets(
        'force teardown settles parked preflight $n before the lease opens',
        (tester) async {
      final gate = Completer<void>();
      final ping = parkedPing(gate);
      final outcomes = <(int, String?)>[];
      var ended = 0;
      ping.reserveTag = (_, __) async => IssuedTag(n, token(n));
      ping.finishTag = (_, counter, heard) async {
        outcomes.add((counter, heard));
      };
      ping.onSessionLimitReached = () async {
        ended++;
      };
      final send = ping.sendTxPing();
      await tester.pump();
      await ping.forceDisableAutoPing();
      await ping.waitForTxWindow();
      expect(outcomes, [(n, null)]);
      expect(ended, n == 2047 ? 1 : 0);
      gate.complete();
      await tester.pump();
      expect(await send, false);
      expect(outcomes, [(n, null)]);
      expect(ended, n == 2047 ? 1 : 0);
      ping.dispose();
    });
    testWidgets('interrupted echo window settles reservation $n',
        (tester) async {
      final radio = _FakeConnection();
      final ping =
          _build(_FakeGps()..position = _pos(), radio, DiscoveryWindowTimer());
      final settled = <int>[];
      var ended = 0;
      ping.reserveTag = (_, __) async => IssuedTag(n, token(n));
      ping.finishTag = (_, counter, heard) async {
        if (heard != null) settled.add(counter);
      };
      ping.onSessionLimitReached = () async {
        ended++;
      };
      expect(await ping.sendTxPing(), true);
      await ping.forceDisableAutoPing();
      await tester.pump();
      expect(settled, [n]);
      expect(ended, n == 2047 ? 1 : 0);
      ping.dispose();
    });
  }
  testWidgets(
      'a privacy change while queued spends one tag with no radio write',
      (tester) async {
    final gate = Completer<void>();
    final radio = _FakeConnection()..parked = gate;
    final ping = _build(_FakeGps()..position = _pos(lat: 45.42, lon: -75.69),
        radio, DiscoveryWindowTimer());
    var broadcast = true;
    final outcomes = <(int, String?)>[];
    ping.getBroadcastCoords = () => broadcast;
    ping.reserveTag = (_, capture) async {
      final tag = IssuedTag(1, token(1));
      final item = capture(tag);
      expect(item.wireTag, token(1));
      expect(item.pingCounter, 1);
      return tag;
    };
    ping.finishTag = (_, n, heard) async {
      outcomes.add((n, heard));
    };
    final result = ping.sendTxPing();
    await tester.pump();
    broadcast = false;
    gate.complete();
    await tester.pump();
    expect(await result, false);
    expect(radio.messages, isEmpty);
    expect(outcomes, [(1, null)]);
    expect(ping.pingInProgress, false);
    ping.dispose();
  });

  testWidgets('a session ID alone cannot mint a tag', (tester) async {
    final radio = _FakeConnection();
    final ping =
        _build(_FakeGps()..position = _pos(), radio, DiscoveryWindowTimer());

    await ping.sendTxPing(manual: true);
    expect(radio.messages, isEmpty);
    ping.dispose();
  });
  testWidgets('Passive discovery waits for recovery', (tester) async {
    final radio = _FakeConnection();
    final ping =
        _build(_FakeGps()..position = _pos(), radio, DiscoveryWindowTimer());

    ping.setSessionRecoveryInProgress(true);
    await ping.enableAutoPing(passiveMode: true);
    await tester.pump();
    expect(radio.discoveryTransmits, 0);
    ping.dispose();
  });

  testWidgets(
      'wake during the journal flush consumes the tag but cancels the radio',
      (tester) async {
    final radio = _FakeConnection();
    var expired = false;
    final ping = _build(
        _FakeGps()..position = _pos(), radio, DiscoveryWindowTimer(),
        permit: (_) => RadioPermit(() => !expired));
    final gate = Completer<void>();
    Map? durable;
    final journal = TagReservations(
        load: (_) async => durable,
        save: (_, data) async {
          durable = data;
          if (data['used'] == 1 && data['pending'] != null) await gate.future;
        });
    await journal.admit('own', sid, block(1));
    ping.reserveTag = (id, capture) => journal.consume(id, ping: capture);
    ping.finishTag = (id, n, heard) async {
      expect(heard, isNull);
      await journal.finish(id, n, null);
    };
    final sending = ping.sendTxPing();
    await tester.pump();
    expect(durable!['used'], 1);
    expect(durable!['pending'].wireTag, token(1));
    expect(durable!['pending'].autoMode, 'active');
    expect(durable!['pending'].radioFreq, 'preset');
    expect(radio.messages, isEmpty);
    expired = true;
    gate.complete();
    expect(await sending, false);
    expect(radio.messages, isEmpty);
    expect(journal.pending, isNull);
    expect(journal.consumed, 1);
    ping.dispose();
  });
  testWidgets('manual pings use session TX permission and keep their cooldown',
      (tester) async {
    final radio = _FakeConnection();
    final ping = _build(
        _FakeGps()..position = _pos(), radio, DiscoveryWindowTimer(),
        permit: (action) =>
            RadioPermit(() => action == RadioAction.manualFlood));
    ping.checkTxAllowed = () => false;
    ping.reserveTag = (_, __) async => IssuedTag(1, token(1));
    expect(ping.canStartAutoMode(), PingValidation.txNotAllowed);
    expect(ping.canPingManual(), PingValidation.txNotAllowed);
    expect(await ping.sendTxPing(), false);
    expect(radio.messages, isEmpty);
    ping.checkTxAllowed = () => true;
    expect(await ping.sendTxPing(), true);
    expect(radio.messages, ['data']);
    await tester.pump(const Duration(seconds: 6));
    expect(ping.canPingManual(), PingValidation.manualCooldownActive);
    expect(await ping.sendTxPing(), false);
    expect(radio.messages, ['data']);
    ping.dispose();
  });

  testWidgets('Discovery and Trace can send without a flood slot, Hybrid waits',
      (tester) async {
    for (final mode in ['passive', 'trace', 'hybrid']) {
      final radio = _FakeConnection();
      final ping = _build(
          _FakeGps()..position = _pos(), radio, DiscoveryWindowTimer(),
          permit: (action) => RadioPermit(() => action == RadioAction.direct));
      await ping.enableAutoPing(
          passiveMode: mode == 'passive',
          targetedMode: mode == 'trace',
          hybridMode: mode == 'hybrid',
          targetRepeaterId: 'FF');
      await tester.pump();
      expect(radio.messages, mode == 'trace' ? ['trace'] : isEmpty);
      expect(radio.discoveryTransmits, mode == 'passive' ? 1 : 0);
      ping.dispose();
    }
  });

  testWidgets('intentional offline Passive keeps discovery only',
      (tester) async {
    final radio = _FakeConnection();
    final ping = _build(
        _FakeGps()..position = _pos(), radio, DiscoveryWindowTimer(),
        permit: (action) => RadioPermit(() => action == RadioAction.direct));
    ping.getSessionId = () => null;
    await ping.enableAutoPing(passiveMode: true);
    await tester.pump();
    expect(radio.discoveryTransmits, 1);
    expect(radio.messages, isEmpty);
    ping.dispose();
  });

  test('age_299s, wake_at_300s, age_30min and uncertain clocks', () {
    final d = DriveDeadline();
    expect(d.canTransmit(0, sid), false);
    d.confirm(sid,
        sentMs: 1000, nowMs: 1020, serverSeconds: 100, expiresAt: 400);
    expect(d.canTransmit(300000, sid), true);
    expect(d.canTransmit(301000, sid), false);
    expect(d.recoverable(721000, sid), true);
    expect(d.recoverable(1801000, sid), false);
    d.confirm(sid,
        sentMs: 1820000, nowMs: 1820100, serverSeconds: 100, expiresAt: 400);
    expect(d.canTransmit(1820101, sid), false, reason: 'receipt replay');
    d.confirm(sid,
        sentMs: 1830000, nowMs: 1830100, serverSeconds: 2000, expiresAt: 2300);
    expect(d.canTransmit(10, sid), false);
    expect(d.canTransmit(1830101, sid), false,
        reason: 'reboot must invalidate');
  });
  test('a second boundary between arrival and grant is capped at 300', () {
    // The Date header is stamped when the request arrives. The grant is
    // computed later, inside the same measured round trip.
    final d = DriveDeadline();
    expect(
        d.confirm(sid,
            sentMs: 1000, nowMs: 1020, serverSeconds: 100, expiresAt: 401),
        true);
    expect(d.until, 300001, reason: 'send-time anchor, never more than 300');
    expect(d.canTransmit(300000, sid), true);
    expect(d.canTransmit(300001, sid), false);
    expect(
        d.confirm(sid,
            sentMs: 300010, nowMs: 300030, serverSeconds: 100, expiresAt: 401),
        false,
        reason: 'receipt replay');
    expect(
        d.confirm(sid,
            sentMs: 300040, nowMs: 300060, serverSeconds: 399, expiresAt: 700),
        true,
        reason: 'heartbeat on the same drive');
    expect(d.until, 599041);
    expect(d.recoverable(2099040, sid), true);
    expect(d.recoverable(2099041, sid), false);

    final slow = DriveDeadline();
    expect(
        slow.confirm(sid,
            sentMs: 1000, nowMs: 3500, serverSeconds: 100, expiresAt: 403),
        true,
        reason: 'a 2.5 s round trip can cross three boundaries');
    expect(slow.until, 300001);

    for (final (received, expires) in [
      (1020, 402),
      (1999, 402),
      (3500, 404),
      (1020, 700),
      (1020, 100),
      (1020, 99),
    ]) {
      final refused = DriveDeadline();
      expect(
          refused.confirm(sid,
              sentMs: 1000,
              nowMs: received,
              serverSeconds: 100,
              expiresAt: expires),
          false,
          reason: '$received $expires');
      expect(refused.until, null);
      expect(refused.canTransmit(received, sid), false);
    }
  });
  test('native elapsed clock advances', () async {
    final start = elapsedMilliseconds();
    expect(start, greaterThan(0));
    await Future<void>.delayed(const Duration(milliseconds: 15));
    expect(elapsedMilliseconds(), greaterThan(start));
  });
  for (final mode in ['manual', 'active', 'passive', 'trace']) {
    testWidgets('wake_at_300s prevents $mode after pending fix',
        (tester) async {
      final radio = _FakeConnection();
      final gps = _FakeGps()..position = _pos();
      var now = 290000;
      final d = DriveDeadline()
        ..confirm(sid, sentMs: 0, nowMs: 0, serverSeconds: 1, expiresAt: 301);
      final ping = _build(gps, radio, DiscoveryWindowTimer(),
          permit: (_) => RadioPermit(() => d.canTransmit(now, sid)));
      ping.reserveTag = (_, __) async => const IssuedTag(1, '2YVNPAr5OIw');
      var announced = 0;
      ping.onDiscPing = (_) => announced++;
      gps.freshPositionGate = Completer<void>();
      if (mode != 'manual') {
        unawaited(ping.enableAutoPing(
            passiveMode: mode == 'passive',
            targetedMode: mode == 'trace',
            targetRepeaterId: 'FF'));
        await tester.pump();
      }
      now = 300000;
      gps.freshPositionGate!.complete();
      if (mode == 'manual') await ping.sendTxPing(manual: true);
      await tester.pump();
      expect(radio.messages, isEmpty);
      expect(radio.discoveryTransmits, 0);
      expect(announced, 0);
      expect(ping.pingInProgress, false);
      ping.dispose();
    });
  }

  test('consumption and queued ping survive restart and lost refill', () async {
    Map? record;
    TagReservations reopen() => TagReservations(
        load: (_) async => record,
        save: (_, value) async {
          record = value;
        });
    var tags = reopen();
    await tags.admit('owner', sid, block(1));
    for (int i = 1; i <= 56; i++) {
      expect((await tags.consume(sid, ping: capture))!.counter, i);
      if (i < 56) await tags.finish(sid, i, (_, __) async {});
    }
    final op = await tags.refill(sid);
    expect(op!['previous'], 64);
    tags = reopen();
    await tags
        .admit('owner', sid, {'resume_counter': 42, 'issued_through': 128});
    expect(tags.pending!.pingCounter, 56);
    expect(tags.pending!.wireTag, token(56));
    await tags.finish(sid, 56, (_, __) async {});
    expect(await tags.refill(sid), op);
    await Future.wait(
        [tags.accept(sid, op, block(65)), tags.accept(sid, op, block(65))]);
    expect((await tags.consume(sid, ping: capture))!.counter, 57);
    expect(tags.issued, 128);
    expect(await tags.consume(sid, ping: capture), isNull);
    await tags
        .admit('owner', sid, {'resume_counter': 99, 'issued_through': 128});
    expect(tags.consumed, 99);
    await tags.admit('owner', 'ZZZ-20261218-0002', block(1));
    expect(tags.pending, isNull);
    expect(await tags.consume(sid, ping: capture), isNull);
  });
  test('lost state skips issued range and last_counter_2047 never wraps',
      () async {
    final tags =
        TagReservations(load: (_) async => null, save: (_, __) async {});
    await tags
        .admit('owner', sid, {'resume_counter': 5, 'issued_through': 1984});
    expect(tags.consumed, 1984);
    final op = await tags.refill(sid);
    await tags.accept(sid, op!, block(1985));
    for (var i = 1985; i <= 2047; i++) {
      expect((await tags.consume(sid, ping: capture))!.counter, i);
      await tags.finish(sid, i, (_, __) async {});
    }
    expect(await tags.refill(sid), isNull);
    expect(await tags.consume(sid, ping: capture), isNull);
  });
  test('uncertain commit and malformed tag do not allow a transmission',
      () async {
    var fail = false;
    Map? record;
    final tags = TagReservations(
        load: (_) async => record,
        save: (_, value) async {
          record = value;
          if (fail) throw StateError('flush');
        });
    await expectLater(
        tags.admit('owner', sid,
            {...block(1), 'tags': List.filled(64, 'MM:2YVNPAr5OIx')}),
        throwsFormatException);
    await tags.admit('owner', sid, block(1));
    fail = true;
    await expectLater(tags.consume(sid, ping: capture), throwsStateError);
    expect(await tags.consume(sid, ping: capture), isNull);
    fail = false;
    await tags.admit('owner', sid, {'resume_counter': 0, 'issued_through': 64});
    expect(tags.consumed, 1);
    expect(tags.pending!.pingCounter, 1);
  });
}
