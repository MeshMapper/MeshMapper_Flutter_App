import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/connection_state.dart';
import 'package:mesh_mapper/services/app_intents/siri_gps_start.dart';
import 'package:mesh_mapper/services/external_commands/external_command_models.dart';
import 'package:mesh_mapper/services/external_commands/external_session_commands.dart';

void main() {
  test('Connect, Start Hybrid, Open App releases Start on the first good fix',
      () {
    fakeAsync((time) {
      final phone = _Phone();
      ExternalCommandCompletion? reply;
      final command = phone.command();
      phone.start(command).then((value) => reply = value);
      time.flushMicrotasks();
      // Open App is the next action. It cannot run until Start answers.
      expect(reply?.success, isTrue);
      expect(reply?.message?.compactText, contains('Open MeshMapper'));
      expect(reply?.message?.compactText, isNot(contains('started')));
      expect(phone.started, isEmpty);

      time.elapse(const Duration(milliseconds: 382));
      phone.resume();
      expect(phone.started, isEmpty);
      time.elapse(const Duration(milliseconds: 13));
      phone.lock();
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, [command]);
      expect(phone.started.single.expiresAt, command.expiresAt);
    });
  });
  test('an existing lock starts immediately, Passive never waits for GPS', () {
    fakeAsync((time) {
      final phone = _Phone()
        ..resume()
        ..lock();
      final active = phone.command(mode: 'active');
      phone.start(active);
      expect(phone.started, [active]);

      final cold = _Phone();
      final passive = cold.command(mode: 'passive');
      cold.start(passive);
      expect(cold.started, [passive]);
      expect(time.nonPeriodicTimerCount, 0);
    });
  });

  test('a running stream answers with the real outcome, once', () {
    fakeAsync((time) {
      final phone = _Phone()..resume();
      final request = phone.command(mode: 'active');
      ExternalCommandCompletion? reply;
      phone.start(request).then((value) => reply = value);
      time.elapse(const Duration(milliseconds: 200));
      expect(reply, isNull);
      expect(phone.started, isEmpty);
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, [request]);
      expect(reply?.mode, ExternalSessionMode.active);
      expect(reply?.success, isTrue);
      expect(time.nonPeriodicTimerCount, 0);
    });
  });

  test('a stopped stream cannot use a cached lock, even after a late fix', () {
    fakeAsync((time) {
      final phone = _Phone()..locked = true;
      final request = phone.command();
      phone.start(request);
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, isEmpty);
      phone.locked = false;
      phone.resume();
      phone.usable = false;
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, isEmpty);
      phone.usable = true;
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, [request]);
    });
  });

  test('a poor fix from before the stream stopped cannot veto a fresh fix', () {
    fakeAsync((time) {
      final phone = _Phone()
        ..locked = true
        ..usable = false;
      final command = phone.command();
      phone.start(command);
      phone.resume();
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, isEmpty);
      phone.usable = true;
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, [command]);
    });
  });

  test('a second Start cannot replace the waiting mode or extend the timer',
      () {
    fakeAsync((time) {
      final phone = _Phone();
      final first = phone.command();
      phone.start(first);
      time.elapse(const Duration(seconds: 2));
      ExternalCommandCompletion? reply;
      phone.start(phone.command(mode: 'active')).then((value) => reply = value);
      time.flushMicrotasks();
      expect(reply?.message, ExternalCommandReason.alreadyStarting);
      phone.resume();
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, [first]);
    });
  });

  test('Stop can still win after a fix is queued for delivery', () {
    fakeAsync((time) {
      final phone = _Phone()..resume();
      ExternalCommandCompletion? reply;
      phone.start(phone.command()).then((value) => reply = value);
      phone.lock();
      expect(phone.coordinator.cancel(), isTrue);
      expect(phone.coordinator.cancel(), isFalse);
      time.flushMicrotasks();
      expect(reply?.success, isFalse);
      expect(phone.started, isEmpty);
      expect(time.nonPeriodicTimerCount, 0);
    });
  });

  test('cancelled waits cannot consume or release a later request', () {
    fakeAsync((time) {
      final phone = _Phone();
      phone.start(phone.command());
      phone.coordinator.cancel();
      final next = phone.command(mode: 'active');
      phone.start(next);
      phone.resume();
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, [next]);
    });
  });

  test('a reconnect, even to the same companion, invalidates the request', () {
    fakeAsync((time) {
      final phone = _Phone();
      phone.start(phone.command());
      phone.generation++;
      phone.resume();
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, isEmpty);
    });
  });

  test('a radio refusal is not queued and policy is checked again on wake', () {
    fakeAsync((time) {
      final phone = _Phone()..blocked = true;
      phone.start(phone.command());
      expect(phone.coordinator.cancel(), isFalse);
      phone.blocked = false;
      phone.start(phone.command());
      phone.resume();
      phone.blocked = true;
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, isEmpty);
      expect(time.nonPeriodicTimerCount, 0);
    });
  });

  for (final cold in [true, false]) {
    test('deadline reserves the existing commit margin, cold=$cold', () {
      fakeAsync((time) {
        final phone = _Phone();
        if (!cold) phone.resume();
        ExternalCommandCompletion? reply;
        phone.start(phone.command()).then((value) => reply = value);
        time.elapse(const Duration(seconds: 8));
        expect(phone.coordinator.cancel(), isFalse);
        expect(reply?.success, cold);
        phone.resume();
        phone.lock();
        time.flushMicrotasks();
        expect(phone.started, isEmpty);
      });
    });
  }

  test('wall time wins even when the timer was suspended', () {
    fakeAsync((time) {
      final phone = _Phone();
      var now = clock.now();
      withClock(Clock(() => now), () {
        phone.start(phone.command());
        now = now.add(const Duration(seconds: 15));
        phone.resume();
        phone.lock();
        time.flushMicrotasks();
        expect(phone.started, isEmpty);
      });
    });
  });

  test('unconfirmed permission at startup differs from a real denial', () {
    SiriGpsState startup({required bool watching}) => siriGpsState(
          stoppedByPolicy: false,
          watching: watching,
          status: GpsStatus.permissionDenied,
          hasUsableFix: false,
        );
    expect(startup(watching: true), SiriGpsState.acquiring);
    expect(startup(watching: false), SiriGpsState.unavailable);
  });

  test('no deferred start without enough time left on the native deadline', () {
    fakeAsync((time) {
      final phone = _Phone();
      final command = phone.command();
      time.elapse(const Duration(seconds: 8));
      ExternalCommandCompletion? reply;
      phone.start(command).then((value) => reply = value);
      time.flushMicrotasks();
      expect(reply?.message, ExternalCommandReason.commandExpired);
      expect(time.nonPeriodicTimerCount, 0);
      expect(phone.started, isEmpty);
    });
  });

  test('unavailable location cannot arm or release a pending start', () {
    fakeAsync((time) {
      final phone = _Phone()..disabled = true;
      phone.start(phone.command());
      expect(phone.coordinator.cancel(), isFalse);
      phone.disabled = false;
      phone.start(phone.command());
      phone.disabled = true;
      phone.resume();
      time.flushMicrotasks();
      phone.disabled = false;
      phone.lock();
      time.flushMicrotasks();
      expect(phone.started, isEmpty);
    });
  });
}

class _Phone {
  bool usable = true;
  bool disabled = false;
  bool blocked = false;
  bool watching = false;
  bool locked = false;
  final started = <ExternalSessionCommand>[];

  ExternalSessionCommand command({String mode = 'hybrid'}) =>
      ExternalSessionCommand(
        id: 'start',
        kind: ExternalSessionCommandKind.startSession,
        source: ExternalCommandSource.siri,
        issuedAt: clock.now(),
        expiresAt: clock.now().add(const Duration(seconds: 10)),
        mode: mode,
      );

  ExternalCommandAdmission admit(ExternalSessionCommand request) {
    final admission = resolveExternalSessionTransition(
      command: request,
      isSessionActive: false,
      isSessionStarting: false,
      isSessionStopping: false,
      currentMode: 'passive',
      currentSessionId: 'idle',
      currentModeLabel: 'Passive',
      now: clock.now(),
    );
    if (!admission.shouldExecute) return admission;
    if (blocked) {
      return const ExternalCommandAdmission(
        disposition: ExternalCommandDisposition.refused,
        reason: ExternalCommandReason.passiveOnly,
      );
    }
    if (admission.mode != ExternalSessionMode.passive && locked && !usable) {
      return const ExternalCommandAdmission(
        disposition: ExternalCommandDisposition.refused,
        reason: ExternalCommandReason.gpsAccuracyLow,
      );
    }
    if (admission.mode != ExternalSessionMode.passive && !locked) {
      return const ExternalCommandAdmission(
        disposition: ExternalCommandDisposition.refused,
        reason: ExternalCommandReason.waitingForGpsLock,
      );
    }
    return admission;
  }

  Future<ExternalCommandCompletion> execute(ExternalSessionCommand request,
      ExternalCommandAdmission admission) async {
    if (admission.shouldExecute) started.add(request);
    return ExternalCommandCompletion(
      success: admission.shouldExecute,
      disposition: admission.disposition,
      message: admission.reason,
      mode: admission.mode,
    );
  }

  int generation = 1;
  late final coordinator = SiriGpsStart(
    admit: admit,
    execute: execute,
    gps: ({required bool waiting}) => siriGpsState(
      stoppedByPolicy: !watching && !disabled,
      watching: watching,
      status: disabled
          ? GpsStatus.disabled
          : locked
              ? GpsStatus.locked
              : GpsStatus.searching,
      hasUsableFix: locked && (!waiting || usable),
    ),
    connectionGeneration: () => generation,
  );

  Future<ExternalCommandCompletion> start(ExternalSessionCommand request) =>
      coordinator.start(request);

  void resume() {
    watching = true;
    coordinator.onGpsChanged();
  }

  void lock() {
    locked = true;
    coordinator.onGpsChanged();
  }
}
