import 'package:mesh_mapper/services/app_auth/tag_reservations.dart';
import 'dart:async';
import 'dart:typed_data';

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
import 'package:mesh_mapper/services/recent_coverage_service.dart';
import 'package:mesh_mapper/services/wakelock_service.dart';

/// Smart Pinging: the auto TX validator refuses a fix whose cell is recently
/// covered. Manual pings and the auto-mode start check never look.

class _FakeGps implements GpsService {
  @override
  FixAltitude fixAltitudeOf(Position position) => const FixAltitude.unknown();

  Position? position;
  bool tooClose = false;
  bool airborne = false;

  @override
  GpsStatus get status => GpsStatus.locked;

  @override
  Position? get lastPosition => position;

  @override
  bool get isAirborne => airborne;

  @override
  bool isAccuracyAcceptableForPing(Position position) => true;

  @override
  bool canPingAtPosition(Position position) => !tooClose;

  @override
  double get configuredMinDistance => 25.0;

  /// A successful discovery send calls this last. Left unimplemented it throws
  /// inside the send's try block, so the send is logged as a failure while a
  /// test that only checks the return value still reads as if it succeeded.
  @override
  void markActivityPosition(Position position) {}

  /// Held open by the test to stand in for the wait a real fresh fix takes,
  /// up to the 3s GPS timeout on a phone.
  Completer<void>? freshPositionGate;

  @override
  Future<Position?> getFreshPosition(
      {Duration timeout = const Duration(seconds: 3)}) async {
    final gate = freshPositionGate;
    if (gate != null) await gate.future;
    return position;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('GpsService.${invocation.memberName}');
}

class _FakeConnection implements MeshCoreConnection {
  /// Settable so a test can drop the radio after banking a ping.
  @override
  ConnectionStep currentStep = ConnectionStep.connected;

  @override
  DeviceModel? get deviceModel => null;

  @override
  int? get lastNoiseFloor => null;

  @override
  int? get wardrivingChannelIndex => null;

  @override
  Uint8List? get wardrivingChannelKey => null;

  @override
  int? get wardrivingChannelHash => null;

  @override
  Stream<({Uint8List raw, double snr, int rssi})> get controlDataStream =>
      const Stream.empty();

  @override
  Stream<Uint8List> get traceDataStream => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) {
    // A released banked discovery reaches the real send path, unlike the
    // deferral tests where validation returns first.
    if (invocation.memberName == #sendDiscoveryRequest) {
      return Future.value(
          (tag: Uint8List.fromList([1, 2, 3, 4]), sentAt: DateTime.now()));
    }
    throw UnimplementedError('MeshCoreConnection.${invocation.memberName}');
  }
}

class _FakeApiQueue implements ApiQueueService {
  @override
  dynamic noSuchMethod(Invocation invocation) {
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

Position _pos({double lat = 45.0, double lon = -75.0}) => Position(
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

/// A GPS fake whose TX send completes, for tests that let a TX go out.
class _SendingGps extends _FakeGps {
  @override
  void markPingPosition(Position position) {}
}

/// A radio that counts what went on the air, and lets a TX send complete.
class _CountingConnection extends _FakeConnection {
  int txTransmits = 0;
  int discoveryTransmits = 0;
  Completer<void>? discoveryReply;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #sendPing) {
      txTransmits++;
      return Future<void>.value();
    }
    if (invocation.memberName == #sendDiscoveryRequest) {
      discoveryTransmits++;
      final reply = discoveryReply;
      final sentAt = DateTime.now();
      if (reply != null) {
        return reply.future.then(
            (_) => (tag: Uint8List.fromList([1, 2, 3, 4]), sentAt: sentAt));
      }
    }
    return super.noSuchMethod(invocation);
  }
}

/// A coverage answer the test can change after the service is built. [tx]
/// and [discovery] override [answer] for one kind of ping, and [asked]
/// records which kind each lookup was for.
class _Coverage {
  RecentCoverage answer;
  RecentCoverage? tx;
  RecentCoverage? discovery;
  final List<BankedPingType> asked = [];
  _Coverage(this.answer, {this.tx, this.discovery});

  RecentCoverage answerFor(BankedPingType kind) {
    asked.add(kind);
    return switch (kind) {
      BankedPingType.tx => tx ?? answer,
      BankedPingType.discovery => discovery ?? answer,
    };
  }
}

/// [discoveryWindowTimer] and [cooldownTimer] are passed in only by the
/// fake-clock tests, which have to stop their 500 ms tickers themselves: they
/// self-cancel off the wall clock, which a pumped test never advances.
PingService _buildWith(
  _FakeGps gps,
  _Coverage coverage, {
  DiscoveryWindowTimer? discoveryWindowTimer,
  CooldownTimer? cooldownTimer,
  MeshCoreConnection? connection,
}) =>
    PingService(
      radioPermit: (_) => RadioPermit(() => true),
      gpsService: gps,
      connection: connection ?? _FakeConnection(),
      apiQueue: _FakeApiQueue(),
      wakelockService: _FakeWakelock(),
      cooldownTimer: cooldownTimer ?? CooldownTimer(),
      manualPingCooldownTimer: ManualPingCooldownTimer(),
      rxWindowTimer: RxWindowTimer(),
      discoveryWindowTimer: discoveryWindowTimer ?? DiscoveryWindowTimer(),
      deviceId: 'TEST',
    )..checkRecentCoverage = (lat, lon, kind) => coverage.answerFor(kind);

PingService _build(_FakeGps gps, RecentCoverage answer) =>
    _buildWith(gps, _Coverage(answer));

void main() {
  test('a covered cell blocks the auto validator only', () {
    final gps = _FakeGps()..position = _pos();
    final ping = _build(gps, RecentCoverage.covered);

    expect(ping.canPing(), PingValidation.recentlyCovered);
    expect(ping.canPingManual(), PingValidation.valid);
    expect(ping.canStartAutoMode(), PingValidation.valid);
    expect(PingValidation.recentlyCovered.message,
        'Square recently covered, deferred');
  });

  test('clear and unknown both let the ping go', () {
    final gps = _FakeGps()..position = _pos();
    expect(_build(gps, RecentCoverage.clear).canPing(), PingValidation.valid);
    expect(_build(gps, RecentCoverage.unknown).canPing(), PingValidation.valid);
  });

  test('the TX validator asks about TX', () {
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.clear);
    final ping = _buildWith(gps, coverage);
    ping.canPing();
    expect(coverage.asked, [BankedPingType.tx]);
  });

  test('no callback means no check', () {
    final gps = _FakeGps()..position = _pos();
    final ping = _build(gps, RecentCoverage.covered)
      ..checkRecentCoverage = null;
    expect(ping.canPing(), PingValidation.valid);
  });

  test('an auto attempt in a covered cell names the skip reason', () async {
    final gps = _FakeGps()..position = _pos();
    final ping = _build(gps, RecentCoverage.covered);
    final scheduled = <String?>[];
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (intervalMs, reason) {
      scheduled.add(reason);
      if (!fired.isCompleted) fired.complete();
    };

    // Active Mode sends its first auto ping straight away, and that attempt
    // runs the auto validator. Nothing is transmitted: the covered cell
    // returns before the send, so the fake radio is never asked to write.
    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));

    expect(ping.skipReason, PingService.skipReasonRecentlyCovered);
    expect(scheduled, [PingService.skipReasonRecentlyCovered]);

    await ping.disableAutoPing();
  });

  test('covered wins over too close', () {
    // Parked on already mapped ground reads Deferred, not Skipped: coverage is
    // checked before the 25 m rule. Banking a too close ping is safe because
    // the release re-checks the 25 m rule before it ever goes out.
    final gps = _FakeGps()
      ..position = _pos()
      ..tooClose = true;
    expect(_build(gps, RecentCoverage.covered).canPing(),
        PingValidation.recentlyCovered);
  });

  test('too close still wins in a clear square', () {
    // The 25 m rule is only outranked by coverage. In a clear (or unknown)
    // square it is still the reason a stationary attempt is skipped.
    final gps = _FakeGps()
      ..position = _pos()
      ..tooClose = true;
    expect(_build(gps, RecentCoverage.clear).canPing(),
        PingValidation.tooCloseToLastPing);
  });

  test('a covered square banks the auto TX ping even when too close', () async {
    // The real send path (what the auto timer calls), not just the validator:
    // stationary on covered ground it must defer and bank, not skip.
    final gps = _FakeGps()
      ..position = _pos()
      ..tooClose = true;
    final ping = _buildWith(gps, _Coverage(RecentCoverage.covered));
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));

    expect(ping.skipReason, PingService.skipReasonRecentlyCovered);
    expect(ping.bankedPing, BankedPingType.tx);
    await ping.disableAutoPing();
  });

  test('a deferred auto TX ping is banked', () async {
    final gps = _FakeGps()..position = _pos();
    final ping = _buildWith(gps, _Coverage(RecentCoverage.covered));
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));

    expect(ping.bankedPing, BankedPingType.tx);
    await ping.disableAutoPing();
  });

  test('a too close skip leaves the bank alone', () async {
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final ping = _buildWith(gps, coverage);
    final reasons = <String?>[];
    var scheduled = Completer<void>();
    ping.onAutoPingScheduled = (_, reason) {
      reasons.add(reason);
      if (!scheduled.isCompleted) scheduled.complete();
    };

    await ping.enableAutoPing();
    await scheduled.future.timeout(const Duration(seconds: 5));
    expect(ping.bankedPing, BankedPingType.tx);

    // Now in a CLEAR square but still within 25 m of the last ping.
    // sendTxPing(manual: false) is the very call the auto timer makes, so this
    // runs the real auto send path: coverage is clear, so the 25 m rule is the
    // first failing check and the attempt skips as 'too close'. That distance
    // skip must not discard the deferral already banked from the covered
    // square. Driving it directly beats waiting out the 30s interval.
    scheduled = Completer<void>();
    coverage.answer = RecentCoverage.clear;
    gps.tooClose = true;
    await ping.sendTxPing(manual: false);
    await scheduled.future.timeout(const Duration(seconds: 5));

    // The skip reason is the proof the send path really took that branch: a
    // test that only asked canPing() would pass without ever running it.
    expect(ping.skipReason, 'too close');
    expect(reasons.last, 'too close');
    expect(ping.bankedPing, BankedPingType.tx,
        reason: 'a distance skip must not discard a Smart Ping deferral');

    await ping.disableAutoPing();
  });

  test('stopping auto mode empties the bank', () async {
    final gps = _FakeGps()..position = _pos();
    final ping = _buildWith(gps, _Coverage(RecentCoverage.covered));
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));
    expect(ping.bankedPing, BankedPingType.tx);

    await ping.disableAutoPing();
    expect(ping.bankedPing, isNull);
  });

  test('a deferred passive discovery is banked', () async {
    final gps = _FakeGps()..position = _pos();
    final ping = _buildWith(gps, _Coverage(RecentCoverage.covered));
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    // Passive Mode sends its first discovery request straight away, and the
    // covered square returns before the radio is asked for anything.
    await ping.enableAutoPing(passiveMode: true);
    await fired.future.timeout(const Duration(seconds: 5));

    expect(ping.bankedPing, BankedPingType.discovery);
    expect(ping.skipReason, PingService.skipReasonRecentlyCovered);
    await ping.disableAutoPing();
  });

  test('clearBankedPing empties the bank', () async {
    final gps = _FakeGps()..position = _pos();
    final ping = _buildWith(gps, _Coverage(RecentCoverage.covered));
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));
    expect(ping.bankedPing, BankedPingType.tx);

    ping.clearBankedPing();
    expect(ping.bankedPing, isNull);
    await ping.disableAutoPing();
  });

  test('a clear square releases the banked TX ping', () async {
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final ping = _buildWith(gps, coverage);
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));
    expect(ping.bankedPing, BankedPingType.tx);

    coverage.answer = RecentCoverage.clear;
    expect(ping.maybeSendBankedPing(_pos()), isTrue);
    expect(ping.bankedPing, isNull);
    expect(ping.skipReason, isNull,
        reason: 'the deferral left this set to the recently covered reason');
    // Proof the ping was really dispatched and not just dropped: sendTxPing
    // raises this flag before its first await, so it is already true by the
    // time the release returns.
    expect(ping.pingInProgress, isTrue);

    await ping.forceDisableAutoPing();
  });

  test('a released ping tells the provider its schedule is gone', () async {
    // The provider mirrors the schedule in its own countdown, armed from
    // onAutoPingScheduled and never stopped here before. Without the cancel
    // the mirror keeps counting toward a deadline the release just threw away,
    // and the label reads a stale number until the released ping happens to
    // arm a window.
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final ping = _buildWith(gps, coverage);
    final fired = Completer<void>();
    var cancelled = 0;
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };
    ping.onAutoPingCancelled = () => cancelled++;

    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));
    expect(cancelled, 0, reason: 'a deferral alone still owes a ping');

    coverage.answer = RecentCoverage.clear;
    expect(ping.maybeSendBankedPing(_pos()), isTrue);
    expect(cancelled, 1);

    await ping.forceDisableAutoPing();
  });

  test('a refused release leaves the mirrored schedule alone', () async {
    // Only a release cancels. Every other answer means the interval timer is
    // still the backstop and the countdown is still telling the truth.
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final ping = _buildWith(gps, coverage);
    final fired = Completer<void>();
    var cancelled = 0;
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };
    ping.onAutoPingCancelled = () => cancelled++;

    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));

    expect(ping.maybeSendBankedPing(_pos()), isFalse,
        reason: 'still a covered square');
    expect(cancelled, 0);

    await ping.forceDisableAutoPing();
  });

  test('airborne holds the bank on a clear square', () async {
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final ping = _buildWith(gps, coverage);
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));
    expect(ping.bankedPing, BankedPingType.tx);

    // Everything else says release: the square is clear and the distance is
    // satisfied. Only the latch stands in the way.
    coverage.answer = RecentCoverage.clear;
    gps.airborne = true;
    expect(ping.maybeSendBankedPing(_pos()), isFalse);
    expect(ping.bankedPing, BankedPingType.tx,
        reason: 'a refused release must leave the ping banked');
    expect(ping.pingInProgress, isFalse);

    // Landing releases it. Proves the refusal above was the airborne guard
    // and not one of the other early returns.
    gps.airborne = false;
    expect(ping.maybeSendBankedPing(_pos()), isTrue);
    expect(ping.bankedPing, isNull);
    expect(ping.pingInProgress, isTrue);

    await ping.forceDisableAutoPing();
  });

  test('a still covered square holds the bank', () async {
    final gps = _FakeGps()..position = _pos();
    final ping = _buildWith(gps, _Coverage(RecentCoverage.covered));
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));

    expect(ping.maybeSendBankedPing(_pos()), isFalse);
    expect(ping.bankedPing, BankedPingType.tx);

    await ping.disableAutoPing();
  });

  test('unknown coverage does not release the bank', () async {
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final ping = _buildWith(gps, coverage);
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));

    coverage.answer = RecentCoverage.unknown;
    expect(ping.maybeSendBankedPing(_pos()), isFalse,
        reason: 'no tile loaded here; the interval tick fails open instead');
    expect(ping.bankedPing, BankedPingType.tx);

    await ping.disableAutoPing();
  });

  test('the 25m rule still gates a banked release', () async {
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final ping = _buildWith(gps, coverage);
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    await ping.enableAutoPing();
    await fired.future.timeout(const Duration(seconds: 5));

    coverage.answer = RecentCoverage.clear;
    gps.tooClose = true;
    expect(ping.maybeSendBankedPing(_pos()), isFalse);
    expect(ping.bankedPing, BankedPingType.tx);

    await ping.disableAutoPing();
  });

  test('an empty bank releases nothing', () {
    final gps = _FakeGps()..position = _pos();
    final ping = _buildWith(gps, _Coverage(RecentCoverage.clear));
    expect(ping.maybeSendBankedPing(_pos()), isFalse);
  });

  test('a clear square releases the banked discovery', () async {
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final ping = _buildWith(gps, coverage);
    final scheduled = <int>[];
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (intervalMs, __) {
      scheduled.add(intervalMs);
      if (!fired.isCompleted) fired.complete();
    };

    await ping.enableAutoPing(passiveMode: true);
    await fired.future.timeout(const Duration(seconds: 5));
    expect(ping.bankedPing, BankedPingType.discovery);

    coverage.answer = RecentCoverage.clear;
    final scheduledAtRelease = scheduled.length;
    expect(ping.maybeSendBankedPing(_pos()), isTrue);
    expect(ping.bankedPing, isNull);
    expect(ping.skipReason, isNull,
        reason: 'the deferral left this set to the recently covered reason');

    // Proof the ping was really dispatched: the tracker only starts listening
    // once the radio has answered the request.
    await Future<void>.delayed(Duration.zero);
    expect(ping.isDiscoveryListening, isTrue);

    // And proof it took the success path rather than the catch, which is easy
    // to land in by accident when a fake throws: a failed send reschedules on
    // the spot, a successful one waits out its window first.
    expect(scheduled.length, scheduledAtRelease,
        reason: 'a successful send schedules nothing until its window closes');

    await ping.forceDisableAutoPing();
  });

  test('a disconnected radio holds the banked ping', () async {
    // The radio can drop after a ping is banked (a BLE flap keeps the session
    // and the bank while auto-reconnect runs). The GPS stream keeps calling
    // maybeSendBankedPing, which must not release a ping there is no radio to
    // transmit.
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final conn = _FakeConnection();
    final ping = _buildWith(gps, coverage, connection: conn);
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    // Covered square, so the opening discovery banks instead of transmitting.
    await ping.enableAutoPing(passiveMode: true);
    await fired.future.timeout(const Duration(seconds: 5));
    expect(ping.bankedPing, BankedPingType.discovery);

    // The radio drops, and a fix lands in a now-clear square.
    conn.currentStep = ConnectionStep.reconnecting;
    coverage.answer = RecentCoverage.clear;
    expect(ping.maybeSendBankedPing(_pos()), isFalse,
        reason: 'no radio to transmit, so the bank is held');
    expect(ping.bankedPing, BankedPingType.discovery,
        reason: 'the held ping is still owed');

    // Control: the radio comes back and the very same clear square releases it,
    // which is what makes the refusal above about the disconnect and nothing
    // else.
    conn.currentStep = ConnectionStep.connected;
    expect(ping.maybeSendBankedPing(_pos()), isTrue);
    expect(ping.bankedPing, isNull);

    await Future<void>.delayed(Duration.zero);
    await ping.forceDisableAutoPing();
  });

  // The two below need a second discovery, which is 37s of timers away in real
  // time. testWidgets runs the body on a fake clock, so tester.pump() buys that
  // wait for nothing.

  testWidgets('the 25m rule gates a banked discovery too', (tester) async {
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.clear);
    final discoveryWindow = DiscoveryWindowTimer();
    final ping =
        _buildWith(gps, coverage, discoveryWindowTimer: discoveryWindow);

    // A clear square, so the opening discovery really goes out and anchors the
    // distance rule at 45.0, -75.0.
    await ping.enableAutoPing(passiveMode: true);
    await tester.pump(const Duration(seconds: 8)); // the 7s listening window

    // A kilometre north and now covered, so the next discovery banks instead
    // of sending. The anchor stays where the first one went out.
    gps.position = _pos(lat: 45.01);
    coverage.answer = RecentCoverage.covered;
    await tester.pump(const Duration(seconds: 31)); // the 30s interval
    expect(ping.bankedPing, BankedPingType.discovery);

    // Back on top of that anchor. The square is clear, so the distance rule is
    // the only thing left that can hold the bank.
    coverage.answer = RecentCoverage.clear;
    expect(ping.maybeSendBankedPing(_pos()), isFalse);
    expect(ping.bankedPing, BankedPingType.discovery);

    // The same bank releases a kilometre out, which is what makes the refusal
    // above about distance and nothing else.
    expect(ping.maybeSendBankedPing(_pos(lat: 45.01)), isTrue);

    // Let that release land before tearing down, so the timers it arms belong
    // to a live session and go away with it.
    await tester.pump();
    await ping.forceDisableAutoPing();
    discoveryWindow.stop();
  });

  testWidgets('an in flight discovery holds the banked ping', (tester) async {
    // The window this covers: a discovery request is past its guards but still
    // waiting on its own fresh fix. The GPS stream calls maybeSendBankedPing on
    // every fix, so a bank released in that gap would transmit on top of the
    // discovery, doubling the airtime and running both listening windows at
    // once.
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final discoveryWindow = DiscoveryWindowTimer();
    final ping =
        _buildWith(gps, coverage, discoveryWindowTimer: discoveryWindow);

    // Hybrid opens on discovery, which the covered square banks, and hands the
    // next leg to TX.
    await ping.enableAutoPing(hybridMode: true);
    expect(ping.bankedPing, BankedPingType.discovery);

    // The TX leg lands in the same covered square, so the bank is a TX ping
    // and the leg after it is discovery again.
    await tester.pump(const Duration(seconds: 24));
    expect(ping.bankedPing, BankedPingType.tx);

    // Hold that discovery's fresh fix open.
    gps.freshPositionGate = Completer<void>();
    await tester.pump(const Duration(seconds: 24));
    expect(ping.pingInProgress, isTrue,
        reason: 'the discovery is under way, waiting on its fix');

    // A fix lands in a clear square while the discovery is still waiting.
    coverage.answer = RecentCoverage.clear;
    expect(ping.maybeSendBankedPing(_pos(lat: 45.01)), isFalse,
        reason: 'a banked ping must not go out on top of a live discovery');
    expect(ping.bankedPing, BankedPingType.tx);

    // Control: let that discovery finish into a covered square, so it defers
    // (leaving the banked TX ping in place) and leaves nothing in flight. The
    // very same clear square now releases, which is what makes the refusal
    // above about the discovery and not about one of the other guards.
    coverage.answer = RecentCoverage.covered;
    gps.freshPositionGate!.complete();
    await tester.pump();
    expect(ping.pingInProgress, isFalse);
    expect(ping.bankedPing, BankedPingType.tx);

    coverage.answer = RecentCoverage.clear;
    expect(ping.maybeSendBankedPing(_pos(lat: 45.01)), isTrue);

    await tester.pump();
    await ping.forceDisableAutoPing();
    discoveryWindow.stop();
  });

  testWidgets('a Stop during the GPS gap drains at the early return',
      (tester) async {
    // Issue #496 on the discovery side. Now that the latch is taken before the
    // fresh fix, a Stop pressed during that read parks a disable, so the
    // returns below it have to drain it themselves: the 12s backstop is too
    // late, and in Hybrid at the 15s interval the re-armed leg would go on the
    // air before it fired.
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final discoveryWindow = DiscoveryWindowTimer();
    // The drain starts the auto-ping cooldown, whose ticker outlives the test
    // unless the test can stop it.
    final cooldown = CooldownTimer();
    final ping = _buildWith(gps, coverage,
        discoveryWindowTimer: discoveryWindow, cooldownTimer: cooldown);

    // The opening discovery banks in the covered square and arms the 30s
    // interval, leaving nothing in flight.
    await ping.enableAutoPing(passiveMode: true);
    expect(ping.pingInProgress, isFalse);

    // Hold the next discovery's fresh fix open, then press Stop inside the gap.
    gps.freshPositionGate = Completer<void>();
    await tester.pump(const Duration(seconds: 31));
    expect(ping.pingInProgress, isTrue);

    expect(await ping.disableAutoPing(), isTrue);
    expect(ping.pendingDisable, isTrue,
        reason: 'the latch makes Stop queue instead of running');
    expect(ping.autoPingEnabled, isTrue);

    // Let the fix land. The square is still covered, so the discovery takes
    // the deferral return, which arms no listening window and therefore owes
    // the drain.
    gps.freshPositionGate!.complete();
    await tester.pump();

    // The clock has not moved since the disable was queued, so this can only
    // be the early return and not the 12s backstop.
    expect(ping.pendingDisable, isFalse);
    expect(ping.autoPingEnabled, isFalse);
    expect(ping.bankedPing, isNull);

    cooldown.stop();
    discoveryWindow.stop();
  });

  testWidgets('a Stop during a successful send waits for the window',
      (tester) async {
    // The other half of the drain: once the request is on the air the window
    // is not the send's to tear down. Draining here would dispose the
    // DiscTracker, which cancels its timer without firing onWindowComplete, so
    // every answer to that request would be dropped.
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final discoveryWindow = DiscoveryWindowTimer();
    final cooldown = CooldownTimer();
    final radio = _CountingConnection()..discoveryReply = Completer<void>();
    final ping = _buildWith(gps, coverage,
        connection: radio,
        discoveryWindowTimer: discoveryWindow,
        cooldownTimer: cooldown);
    final windowResults = <bool>[];
    ping.onDiscoveryWindowComplete = windowResults.add;

    // The opening discovery banks in the covered square and arms the interval.
    await ping.enableAutoPing(passiveMode: true);
    expect(ping.bankedPing, BankedPingType.discovery);

    // The request has left the radio before Stop. Hold its reply so
    // the pending disable lands while the write is still in flight.
    coverage.answer = RecentCoverage.clear;
    await tester.pump(const Duration(seconds: 31));
    expect(radio.discoveryTransmits, 1);
    expect(await ping.disableAutoPing(), isTrue);
    expect(ping.pendingDisable, isTrue);
    radio.discoveryReply!.complete();
    await tester.pump();

    expect(ping.isDiscoveryListening, isTrue,
        reason: 'a queued disable must not tear down a live window');
    expect(ping.autoPingEnabled, isTrue);
    expect(ping.pendingDisable, isTrue,
        reason: 'the window completion owns this drain, not the send');

    // The window runs to the end, reports its result, and drains there.
    await tester.pump(const Duration(seconds: 8));
    expect(windowResults, [false],
        reason: 'the window completed instead of being disposed');
    expect(ping.pendingDisable, isFalse);
    expect(ping.autoPingEnabled, isFalse);
    expect(ping.isDiscoveryListening, isFalse);

    cooldown.stop();
    discoveryWindow.stop();
  });

  testWidgets('a released hybrid discovery leaves TX as the next leg',
      (tester) async {
    // Hybrid announces its next leg through the interval it schedules: the
    // wait is the ping interval less that leg's listening window, 5s for TX
    // and 7s for discovery. That is the only view of the alternation from
    // outside the class.
    const txLegWaitMs = 25000;
    const discoveryLegWaitMs = 23000;

    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final discoveryWindow = DiscoveryWindowTimer();
    final ping =
        _buildWith(gps, coverage, discoveryWindowTimer: discoveryWindow);
    final scheduled = <int>[];
    ping.onAutoPingScheduled = (intervalMs, _) => scheduled.add(intervalMs);

    // Hybrid opens on discovery, and the covered square banks it. Hybrid has
    // already moved the flag on to TX by the time enableAutoPing returns,
    // which is exactly the state the release must not toggle.
    await ping.enableAutoPing(hybridMode: true);
    expect(ping.bankedPing, BankedPingType.discovery);
    expect(scheduled, [discoveryLegWaitMs]);

    coverage.answer = RecentCoverage.clear;
    expect(ping.maybeSendBankedPing(_pos()), isTrue);

    // The leg after the released discovery is scheduled when its 7s window
    // closes.
    await tester.pump(const Duration(seconds: 8));
    expect(scheduled.last, txLegWaitMs,
        reason: 'a released discovery must hand the next leg to TX');

    await ping.forceDisableAutoPing();
    discoveryWindow.stop();
  });

  testWidgets('a hybrid discovery leg never replaces a banked TX ping',
      (tester) async {
    // Hybrid favours the TX ping: once one is held, the discovery legs that
    // defer after it leave it in the bank, so the first ping into a fresh
    // square is the one that can come back two-way.
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final discoveryWindow = DiscoveryWindowTimer();
    final ping =
        _buildWith(gps, coverage, discoveryWindowTimer: discoveryWindow);
    final reported = <BankedPingType>[];
    ping.onPingDeferred = (lat, lon, held) => reported.add(held);

    // Hybrid opens on discovery, which the covered square banks: no TX ping
    // is held yet, so the discovery takes the slot.
    await ping.enableAutoPing(hybridMode: true);
    expect(ping.bankedPing, BankedPingType.discovery);

    // The TX leg defers in the same square and takes the slot over.
    await tester.pump(const Duration(seconds: 24));
    expect(ping.bankedPing, BankedPingType.tx);

    // The next discovery leg defers too and leaves the TX ping in place.
    await tester.pump(const Duration(seconds: 24));
    expect(ping.bankedPing, BankedPingType.tx,
        reason: 'a deferred discovery must not replace a banked TX ping');
    // The square's DEFER still names what was actually held each time.
    expect(reported, [
      BankedPingType.discovery,
      BankedPingType.tx,
      BankedPingType.tx,
    ]);

    await ping.forceDisableAutoPing();
    discoveryWindow.stop();
  });

  // The discovery leg holds the in-progress latch across its own fresh fix,
  // and that fix never reaches the GPS stream, so the release check cannot
  // see it. With the stream quiet (iOS in the background) the leg itself has
  // to hand the slot to the held TX, on 'unknown' as well as 'clear'.
  for (final answer in [RecentCoverage.clear, RecentCoverage.unknown]) {
    testWidgets(
        'a hybrid discovery leg on a ${answer.name} fix sends the banked TX',
        (tester) async {
      const discoveryLegWaitMs = 23000;

      final gps = _SendingGps()..position = _pos();
      final coverage = _Coverage(RecentCoverage.covered);
      final conn = _CountingConnection();
      final discoveryWindow = DiscoveryWindowTimer();
      final cooldown = CooldownTimer();
      final ping = _buildWith(gps, coverage,
          discoveryWindowTimer: discoveryWindow,
          cooldownTimer: cooldown,
          connection: conn);
      ping.getSessionId = () => 'YOW-20261012-0001';
      ping.reserveTag = (_, __) async => const IssuedTag(1, 'MM:2YVNPAr5OIw');
      final scheduled = <int>[];
      ping.onAutoPingScheduled = (intervalMs, _) => scheduled.add(intervalMs);

      // Discovery defers, then the TX leg defers and takes the slot.
      await ping.enableAutoPing(hybridMode: true);
      await tester.pump(const Duration(seconds: 24));
      expect(ping.bankedPing, BankedPingType.tx);
      expect(conn.txTransmits, 0);
      expect(conn.discoveryTransmits, 0);

      // The next leg is a discovery, and its fresh fix is not covered. No
      // GPS tick runs the release check.
      coverage.answer = answer;
      await tester.pump(const Duration(seconds: 24));
      await tester.pump();
      expect(conn.txTransmits, 1,
          reason: 'the held TX goes out in place of the discovery');
      expect(conn.discoveryTransmits, 0,
          reason: 'a discovery must not replace a held TX ping');
      expect(ping.bankedPing, isNull);

      // The alternation carries on: the TX's RX window closes and arms a
      // discovery leg, which then goes out.
      await tester.pump(const Duration(seconds: 6));
      expect(scheduled.last, discoveryLegWaitMs,
          reason: 'the leg after the handed over TX is a discovery');
      gps.position = _pos(lat: 45.01);
      await tester.pump(const Duration(seconds: 24));
      await tester.pump();
      expect(conn.discoveryTransmits, 1);
      expect(conn.txTransmits, 1);

      await ping.forceDisableAutoPing();
      discoveryWindow.stop();
      cooldown.stop();
      ping.dispose();
    });
  }

  // A square can be covered for TX while still clear for discovery. The
  // discovery lane asks about its own kind, and only a square clear for TX
  // hands a Hybrid leg over to a banked TX.

  testWidgets('passive: a discovery goes out when only TX is covered',
      (tester) async {
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.clear,
        tx: RecentCoverage.covered, discovery: RecentCoverage.clear);
    final conn = _CountingConnection();
    final discoveryWindow = DiscoveryWindowTimer();
    final ping = _buildWith(gps, coverage,
        discoveryWindowTimer: discoveryWindow, connection: conn);

    await ping.enableAutoPing(passiveMode: true);
    await tester.pump();
    expect(conn.discoveryTransmits, 1);
    expect(ping.bankedPing, isNull);

    await tester.pump(const Duration(seconds: 8));
    await ping.forceDisableAutoPing();
    discoveryWindow.stop();
  });

  testWidgets(
      'hybrid: a discovery leg in a square covered for TX sends the '
      'discovery and keeps the banked TX', (tester) async {
    final gps = _SendingGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final conn = _CountingConnection();
    final discoveryWindow = DiscoveryWindowTimer();
    final cooldown = CooldownTimer();
    final ping = _buildWith(gps, coverage,
        discoveryWindowTimer: discoveryWindow,
        cooldownTimer: cooldown,
        connection: conn);
    ping.getSessionId = () => 'YOW-20261012-0001';
    ping.reserveTag = (_, __) async => const IssuedTag(1, 'MM:2YVNPAr5OIw');

    // Discovery defers, then the TX leg defers and takes the slot.
    await ping.enableAutoPing(hybridMode: true);
    await tester.pump(const Duration(seconds: 24));
    expect(ping.bankedPing, BankedPingType.tx);

    // The next leg is a discovery, into a square still covered for TX but
    // clear for discovery.
    coverage
      ..tx = RecentCoverage.covered
      ..discovery = RecentCoverage.clear;
    await tester.pump(const Duration(seconds: 24));
    await tester.pump();
    expect(conn.discoveryTransmits, 1);
    expect(conn.txTransmits, 0);
    expect(ping.bankedPing, BankedPingType.tx,
        reason: 'the TX stays held for a square clear for TX');

    await tester.pump(const Duration(seconds: 8));
    await ping.forceDisableAutoPing();
    discoveryWindow.stop();
    cooldown.stop();
    ping.dispose();
  });

  testWidgets(
      'hybrid: a discovery leg clear for TX still hands over to the '
      'banked TX', (tester) async {
    final gps = _SendingGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final conn = _CountingConnection();
    final discoveryWindow = DiscoveryWindowTimer();
    final cooldown = CooldownTimer();
    final ping = _buildWith(gps, coverage,
        discoveryWindowTimer: discoveryWindow,
        cooldownTimer: cooldown,
        connection: conn);
    ping.getSessionId = () => 'YOW-20261012-0001';
    ping.reserveTag = (_, __) async => const IssuedTag(1, 'MM:2YVNPAr5OIw');

    await ping.enableAutoPing(hybridMode: true);
    await tester.pump(const Duration(seconds: 24));
    expect(ping.bankedPing, BankedPingType.tx);

    coverage
      ..tx = RecentCoverage.clear
      ..discovery = RecentCoverage.clear;
    await tester.pump(const Duration(seconds: 24));
    await tester.pump();
    expect(conn.txTransmits, 1);
    expect(conn.discoveryTransmits, 0);
    expect(ping.bankedPing, isNull);

    await tester.pump(const Duration(seconds: 6));
    await ping.forceDisableAutoPing();
    discoveryWindow.stop();
    cooldown.stop();
    ping.dispose();
  });

  test('a banked discovery releases when discovery is no longer held',
      () async {
    final gps = _FakeGps()..position = _pos();
    final coverage = _Coverage(RecentCoverage.covered);
    final ping = _buildWith(gps, coverage);
    final fired = Completer<void>();
    ping.onAutoPingScheduled = (_, __) {
      if (!fired.isCompleted) fired.complete();
    };

    await ping.enableAutoPing(passiveMode: true);
    await fired.future.timeout(const Duration(seconds: 5));
    expect(ping.bankedPing, BankedPingType.discovery);

    coverage
      ..discovery = RecentCoverage.clear
      ..tx = RecentCoverage.covered;
    expect(ping.maybeSendBankedPing(_pos()), isTrue);
    expect(coverage.asked.last, BankedPingType.discovery);

    await Future<void>.delayed(Duration.zero);
    await ping.forceDisableAutoPing();
  });

  // Smart pinging reports each held ping through onPingDeferred so the
  // provider can queue a DEFER for the square. One call per deferral, with
  // the fix that was validated.
  group('deferral report', () {
    test('a deferred auto TX ping reports the fix and the type', () async {
      final gps = _FakeGps()..position = _pos(lat: 45.1, lon: -75.2);
      final ping = _buildWith(gps, _Coverage(RecentCoverage.covered));
      final reported = <(double, double, BankedPingType)>[];
      ping.onPingDeferred = (lat, lon, held) => reported.add((lat, lon, held));
      final fired = Completer<void>();
      ping.onAutoPingScheduled = (_, __) {
        if (!fired.isCompleted) fired.complete();
      };

      await ping.enableAutoPing();
      await fired.future.timeout(const Duration(seconds: 5));

      expect(reported, [(45.1, -75.2, BankedPingType.tx)]);
      await ping.disableAutoPing();
    });

    test('a deferred passive discovery reports the fresh fix and disc',
        () async {
      final gps = _FakeGps()..position = _pos(lat: 45.3, lon: -75.4);
      final ping = _buildWith(gps, _Coverage(RecentCoverage.covered));
      final reported = <(double, double, BankedPingType)>[];
      ping.onPingDeferred = (lat, lon, held) => reported.add((lat, lon, held));
      final fired = Completer<void>();
      ping.onAutoPingScheduled = (_, __) {
        if (!fired.isCompleted) fired.complete();
      };

      await ping.enableAutoPing(passiveMode: true);
      await fired.future.timeout(const Duration(seconds: 5));

      expect(reported, [(45.3, -75.4, BankedPingType.discovery)]);
      await ping.disableAutoPing();
    });

    test('a too close skip reports nothing', () async {
      final gps = _FakeGps()
        ..position = _pos()
        ..tooClose = true;
      final ping = _buildWith(gps, _Coverage(RecentCoverage.clear));
      var reports = 0;
      ping.onPingDeferred = (_, __, ___) => reports++;
      final fired = Completer<void>();
      ping.onAutoPingScheduled = (_, __) {
        if (!fired.isCompleted) fired.complete();
      };

      await ping.enableAutoPing();
      await fired.future.timeout(const Duration(seconds: 5));

      expect(ping.skipReason, 'too close');
      expect(reports, 0);
      await ping.disableAutoPing();
    });

    test('a null callback does not throw at the deferral site', () async {
      final gps = _FakeGps()..position = _pos();
      final ping = _buildWith(gps, _Coverage(RecentCoverage.covered));
      final fired = Completer<void>();
      ping.onAutoPingScheduled = (_, __) {
        if (!fired.isCompleted) fired.complete();
      };
      await ping.enableAutoPing();
      await fired.future.timeout(const Duration(seconds: 5));
      expect(ping.bankedPing, BankedPingType.tx);
      await ping.disableAutoPing();
    });
  });
}
