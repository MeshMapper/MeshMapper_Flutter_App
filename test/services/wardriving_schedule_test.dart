import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/app_auth/drive_deadline.dart';
import 'package:mesh_mapper/services/wardriving_schedule.dart';

void main() {
  const discovery = RadioAction.direct;
  const flood = RadioAction.autoFlood;
  const manual = RadioAction.manualFlood;
  late int now;
  late WardrivingSchedule schedule;
  late Set<RadioAction> blocked;

  WardrivingSchedule make({int preference = 60}) => WardrivingSchedule(
        nowMs: () => now,
        preferredFloodSeconds: preference,
        allowed: (action) => !blocked.contains(action),
      );

  setUp(() {
    now = 0;
    blocked = {};
    schedule = make();
  });

  void sendAt(int ms, RadioAction action) {
    now = ms;
    final request = action == manual ? schedule.manual() : schedule.due();
    expect(request?.action, action, reason: 'At ${ms}ms');
    expect(schedule.canDispatch(request!), isTrue);
    expect(schedule.beginDispatch(request), isTrue);
    schedule.sent(request);
    expect(schedule.canDispatch(request), isFalse);
  }

  test('starts direct by default and never opts in on a transfer', () {
    now = 2134;
    schedule.start();
    sendAt(2134, discovery);
    final id = schedule.beginTransfer();
    schedule.finishTransfer(id, minimumFloodSeconds: 30);
    expect(schedule.nextDueMs, 32134);
    now = 17134;
    expect(schedule.manual(), isNull);
    expect(schedule.due(), isNull);
    sendAt(32134, discovery);
  });

  for (final saved in [30, 60, 120]) {
    for (final minimum in [30, 60, 120]) {
      test('one hour with ${saved}s choice, ${minimum}s minimum', () {
        schedule = make(preference: saved);
        schedule.start(minimumFloodSeconds: minimum);
        final interval = saved > minimum ? saved : minimum;
        var sweeps = 0;
        var floods = 0;
        while (schedule.nextDueMs! < 3600000) {
          if (schedule.nextDueMs! == sweeps * 30000) {
            sendAt(sweeps++ * 30000, discovery);
          } else {
            sendAt(15000 + floods++ * interval * 1000, flood);
          }
        }
        expect(sweeps, 120);
        expect(floods, 3600 ~/ interval);
        expect(schedule.nextDueMs, 3600000);
      });
    }
  }

  test('protects Discovery and both listening windows for scope asks', () {
    schedule.start(minimumFloodSeconds: 30);
    sendAt(0, discovery);
    now = 6999;
    expect(schedule.scopeBudgetMs, 0);
    expect(schedule.manual(), isNull);
    now = 7000;
    expect(schedule.scopeBudgetMs, 8000);
    sendAt(15000, flood);
    now = 19999;
    expect(schedule.scopeBudgetMs, 0);
    now = 20000;
    expect(schedule.scopeBudgetMs, 10000);
    now = 30000;
    expect(schedule.manual(), isNull);
    sendAt(30000, discovery);
    now = 37000;
    expect(schedule.scopeBudgetMs, 23000);
  });

  test('actual manual send replaces one slot, preserving both offsets', () {
    schedule.start(minimumFloodSeconds: 30);
    sendAt(0, discovery);
    sendAt(15000, flood);
    sendAt(30000, discovery);
    sendAt(37000, manual);
    sendAt(60000, discovery);
    sendAt(70000, manual);
    now = 75000;
    expect(schedule.due(), isNull);
    expect(schedule.nextDueMs, 90000);
    sendAt(90000, discovery);
    sendAt(120000, discovery);
    sendAt(135000, flood);
  });

  test('cancel and blocked manual do not replace a slot or set cooldown', () {
    schedule.start(minimumFloodSeconds: 60);
    sendAt(0, discovery);
    now = 8000;
    final attempt = schedule.manual()!;
    expect(schedule.manual(), isNull);
    blocked.add(manual);
    expect(schedule.canDispatch(attempt), isFalse);
    schedule.cancel(attempt);
    expect(schedule.manual(), isNull);
    expect(schedule.cooldownMs, 0);
    sendAt(15000, flood);
  });

  test('manual bypasses the automatic minimum but respects cooldown and GPS gates', () {
    schedule.start(minimumFloodSeconds: 120);
    sendAt(0, discovery);
    sendAt(15000, flood);
    now = 20000;
    expect(schedule.cooldownMs, 10000);
    expect(schedule.manual(), isNull);
    now = 29999;
    expect(schedule.cooldownMs, 1);
    expect(schedule.manual(), isNull);
    sendAt(30000, discovery);
    expect(schedule.cooldownMs, 0);
    expect(schedule.manual(), isNull);
    sendAt(37000, manual);
    now = 51999;
    expect(schedule.manual(), isNull);
    sendAt(52000, manual);
    now = 57000;
    expect(schedule.manual(), isNull);
    sendAt(60000, discovery);
  });

  test('manual write crossing a slot blocks that slot and preserves cooldown', () {
    schedule.start(minimumFloodSeconds: 60);
    sendAt(0, discovery);
    now = 14990;
    final attempt = schedule.manual()!;
    expect(schedule.beginDispatch(attempt), isTrue);
    expect(schedule.beginDispatch(attempt), isFalse);
    now = 15000;
    expect(schedule.due(), isNull);
    expect(schedule.scopeBudgetMs, 0);
    expect(schedule.manual(), isNull);
    now = 15010;
    schedule.sent(attempt);
    expect(schedule.cooldownMs, 15000);
    sendAt(30000, discovery);
    sendAt(60000, discovery);
    sendAt(75000, flood);
  });

  test('confirmed failed write releases the radio without replacing a slot', () {
    schedule.start(minimumFloodSeconds: 60);
    sendAt(0, discovery);
    now = 10000;
    final attempt = schedule.manual()!;
    expect(schedule.beginDispatch(attempt), isTrue);
    schedule.failed(attempt);
    schedule.sent(attempt);
    expect(schedule.cooldownMs, 0);
    sendAt(15000, flood);
  });

  for (final change in ['transfer', 'pause', 'restart', 'suspension']) {
    test('an in-flight write keeps the radio through $change', () {
      schedule.start(minimumFloodSeconds: 60);
      sendAt(0, discovery);
      sendAt(15000, flood);
      sendAt(30000, discovery);
      now = 40000;
      final attempt = schedule.manual()!;
      expect(schedule.beginDispatch(attempt), isTrue);
      switch (change) {
        case 'transfer':
          schedule.finishTransfer(schedule.beginTransfer(),
              minimumFloodSeconds: 60);
        case 'pause':
          schedule.pauseFloods();
          schedule.resumeFloods(minimumFloodSeconds: 60);
        case 'restart':
          schedule.stop();
          schedule.start(minimumFloodSeconds: 60);
          expect(schedule.due(), isNull);
        case 'suspension':
          schedule.afterSuspension();
      }
      schedule.cancel(attempt);
      expect(schedule.scopeBudgetMs, 0);
      expect(schedule.manual(), isNull);
      now = 40010;
      schedule.sent(attempt);
      expect(schedule.cooldownMs, 15000);
      now = 41000;
      schedule.sent(attempt);
      expect(schedule.cooldownMs, 14010);
      if (change == 'transfer' || change == 'pause') {
        sendAt(60000, discovery);
        sendAt(75000, flood);
      }
    });
  }

  test('delayed flood cannot run into a Discovery or lock its deadline', () {
    schedule.start(minimumFloodSeconds: 60);
    sendAt(0, discovery);
    now = 15000;
    final pending = schedule.due()!;
    now = 25001;
    expect(schedule.canDispatch(pending), isFalse);
    sendAt(30000, discovery);
    schedule.cancel(pending);
    expect(schedule.nextDueMs, 60000);
  });

  test('held requests respect new checks and cannot take the other slot', () {
    schedule.start(minimumFloodSeconds: 60);
    schedule.hold(schedule.due()!);
    now = 8001;
    expect(schedule.releaseHeld(), isNull);
    sendAt(15000, flood);
    now = 30000;
    schedule.hold(schedule.due()!);
    now = 38000;
    blocked.add(discovery);
    expect(schedule.releaseHeld(), isNull);
    blocked.clear();
    final release = schedule.releaseHeld()!;
    expect(release.action, discovery);
    expect(schedule.beginDispatch(release), isTrue);
    schedule.sent(release);
    expect(schedule.nextDueMs, 60000);
    sendAt(60000, discovery);
    now = 75000;
    schedule.hold(schedule.due()!);
    now = 79000;
    final id = schedule.beginTransfer();
    schedule.finishTransfer(id, minimumFloodSeconds: 30);
    expect(schedule.releaseHeld(), isNull);
    expect(schedule.nextDueMs, 90000);
  });

  test('held flood starts actual spacing, preserves the next original offset', () {
    schedule.start(minimumFloodSeconds: 60);
    sendAt(0, discovery);
    now = 15000;
    schedule.hold(schedule.due()!);
    now = 21000;
    final held = schedule.releaseHeld()!;
    expect(schedule.beginDispatch(held), isTrue);
    schedule.sent(held);
    sendAt(30000, discovery);
    sendAt(60000, discovery);
    now = 75000;
    expect(schedule.due(), isNull);
    sendAt(90000, discovery);
    sendAt(120000, discovery);
    sendAt(135000, flood);
  });

  test('30 to 120 to 30 keeps the preference, cooldown and sweep times', () {
    schedule = make(preference: 30);
    schedule.start(minimumFloodSeconds: 30);
    sendAt(0, discovery);
    sendAt(15000, flood);
    now = 16000;
    schedule.finishTransfer(schedule.beginTransfer(), minimumFloodSeconds: 120);
    expect(schedule.cooldownMs, 14000);
    sendAt(30000, discovery);
    expect(schedule.nextDueMs, 60000);
    sendAt(60000, discovery);
    sendAt(90000, discovery);
    sendAt(120000, discovery);
    sendAt(135000, flood);
    now = 136000;
    schedule.finishTransfer(schedule.beginTransfer(), minimumFloodSeconds: 30);
    sendAt(150000, discovery);
    sendAt(165000, flood);
  });

  test('late return from A cannot authorize B or undo a pause', () {
    schedule.start(minimumFloodSeconds: 30);
    sendAt(0, discovery);
    now = 15000;
    final pending = schedule.due()!;
    final first = schedule.beginTransfer();
    final second = schedule.beginTransfer();
    expect(schedule.canDispatch(pending), isFalse);
    schedule.finishTransfer(first, minimumFloodSeconds: 30);
    expect(schedule.manual(), isNull);
    schedule.finishTransfer(second, minimumFloodSeconds: null);
    schedule.finishTransfer(schedule.beginTransfer(), minimumFloodSeconds: 30);
    sendAt(30000, discovery);
    now = 40000;
    expect(schedule.manual(), isNull);
    schedule.resumeFloods(minimumFloodSeconds: 30);
    sendAt(60000, discovery);
    sendAt(75000, flood);
    schedule.pauseFloods();
    sendAt(90000, discovery);
    expect(schedule.manual(), isNull);
  });

  test('resume skips elapsed slots, old manual skip never crosses a border', () {
    schedule.start(minimumFloodSeconds: 60);
    sendAt(0, discovery);
    sendAt(8000, manual);
    now = 10000;
    schedule.finishTransfer(schedule.beginTransfer(), minimumFloodSeconds: 60);
    now = 15000;
    expect(schedule.due(), isNull); // shared cooldown
    sendAt(30000, discovery);
    sendAt(40000, manual);
    now = 47000;
    final id = schedule.beginTransfer();
    sendAt(60000, discovery);
    now = 66000;
    schedule.finishTransfer(id, minimumFloodSeconds: 60);
    sendAt(75000, flood);
    now = 375000;
    schedule.afterSuspension();
    expect(schedule.due(), isNull);
    sendAt(390000, discovery);
  });

  test('missed flood and Discovery callbacks produce one sweep, no burst', () {
    schedule.start(minimumFloodSeconds: 30);
    sendAt(0, discovery);
    sendAt(30000, discovery);
    expect(schedule.due(), isNull);
    expect(schedule.nextDueMs, 60000);
    now = 66000;
    final late = schedule.due()!;
    expect(late.action, discovery);
    expect(schedule.due(), isNull);
    expect(schedule.beginDispatch(late), isTrue);
    schedule.sent(late);
    sendAt(75000, flood);
  });

  test('a transfer cannot reuse permission for a pending manual send', () {
    schedule.start(minimumFloodSeconds: 60);
    sendAt(0, discovery);
    now = 9000;
    final old = schedule.manual()!;
    final id = schedule.beginTransfer();
    now = 15000;
    schedule.finishTransfer(id, minimumFloodSeconds: 60);
    expect(schedule.canDispatch(old), isFalse);
    expect(schedule.due(), isNull);
    expect(schedule.nextDueMs, 30000);
    blocked.add(discovery);
    now = 30000;
    expect(schedule.due(), isNull);
    blocked.clear();
    sendAt(60000, discovery);
    sendAt(75000, flood);
  });

  test('a new drive may use the exact slot replaced on the old drive', () {
    schedule.start(minimumFloodSeconds: 60, member: 'YOW');
    sendAt(0, discovery);
    sendAt(15000, flood);
    sendAt(30000, discovery);
    sendAt(40000, manual);
    now = 60000;
    schedule.start(minimumFloodSeconds: 60, member: 'YOW');
    sendAt(60000, discovery);
    sendAt(75000, flood);
  });

  test('a transport change retains only timing, never permission', () {
    final timing = WardrivingTiming();
    WardrivingSchedule reconnect() => WardrivingSchedule(
        timing: timing,
        nowMs: () => now,
        allowed: (action) => !blocked.contains(action));
    schedule = reconnect();
    schedule.start(minimumFloodSeconds: 60);
    sendAt(0, discovery);
    sendAt(15000, flood);
    now = 21000;
    final otherRadio = make()..start(minimumFloodSeconds: 60);
    expect(otherRadio.cooldownMs, 0);
    expect(otherRadio.nextDueMs, now);
    schedule = reconnect()..start(restore: true);
    expect(schedule.cooldownMs, 9000);
    sendAt(30000, discovery);
    now = 38000;
    expect(schedule.manual(), isNull);
    // New drive, same radio. 53s is clear of the 15s cooldown but still
    // too soon for a second automatic flood.
    schedule = reconnect()..start(minimumFloodSeconds: 60);
    sendAt(38000, discovery);
    now = 53000;
    expect(schedule.due(), isNull);
    sendAt(68000, discovery);
    sendAt(98000, discovery);
    sendAt(113000, flood);
  });

  test('manual sends cannot overlap Discovery, even after a delayed GPS fix', () {
    schedule.start(minimumFloodSeconds: 60);
    sendAt(0, discovery);
    now = 15000;
    schedule.cancel(schedule.due()!);
    now = 25000;
    final attempt = schedule.manual()!;
    now++;
    expect(schedule.canDispatch(attempt), isFalse);
    schedule.cancel(attempt);
    expect(schedule.manual(), isNull);
    sendAt(30000, discovery);
  });

  test('invalid intervals cannot create a faster schedule', () {
    expect(() => make(preference: 15), throwsArgumentError);
    expect(() => schedule.start(minimumFloodSeconds: 0), throwsArgumentError);
    expect(schedule.manual(), isNull);
  });

  test('Stop and restart discard old work but retain radio cooldown', () {
    schedule.start(minimumFloodSeconds: 60);
    sendAt(0, discovery);
    sendAt(8000, manual);
    final id = schedule.beginTransfer();
    schedule.stop();
    schedule.finishTransfer(id, minimumFloodSeconds: 60);
    expect(schedule.nextDueMs, isNull);
    now = 13000;
    schedule.start(minimumFloodSeconds: 60);
    expect(schedule.cooldownMs, 10000);
    sendAt(13000, discovery);
    expect(schedule.nextDueMs, 28000);
    now = 28000;
    final attempt = schedule.due()!;
    schedule.stop();
    expect(schedule.canDispatch(attempt), isFalse);
    expect(schedule.manual(), isNull);
  });
}
