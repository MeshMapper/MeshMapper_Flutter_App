import 'dart:async';

import 'package:clock/clock.dart';

import '../../models/connection_state.dart';
import '../../utils/debug_logger_io.dart';
import '../external_commands/external_command_models.dart';
import '../external_commands/external_session_commands.dart';

enum SiriGpsState { needsResume, acquiring, ready, unavailable }

SiriGpsState siriGpsState({
  required bool stoppedByPolicy,
  required bool watching,
  required GpsStatus status,
  required bool hasUsableFix,
}) {
  // stopWatching leaves the last position and lock flag in place.
  if (stoppedByPolicy) return SiriGpsState.needsResume;
  if (!watching || status == GpsStatus.disabled) {
    return SiriGpsState.unavailable;
  }
  // A new watcher can still show the initial permissionDenied while iOS
  // checks access. A real denial clears isWatching before publishing status.
  return status == GpsStatus.locked && hasUsableFix
      ? SiriGpsState.ready
      : SiriGpsState.acquiring;
}

/// Start can precede Open App in a Shortcut. Waiting for a stopped GPS
/// stream in that action would prevent the very resume that starts GPS.
class SiriGpsStart {
  SiriGpsStart({
    required this.admit,
    required this.execute,
    required this.gps,
    required this.connectionGeneration,
  });

  final ExternalCommandAdmission Function(ExternalSessionCommand) admit;
  final Future<ExternalCommandCompletion> Function(
      ExternalSessionCommand, ExternalCommandAdmission) execute;
  final SiriGpsState Function({required bool waiting}) gps;
  final int Function() connectionGeneration;

  Completer<void>? _waiting;

  Future<ExternalCommandCompletion> start(
      ExternalSessionCommand command) async {
    final admission = admit(command);
    final mode = ExternalSessionMode.fromWire(command.mode ?? '');
    // The accuracy of a cached fix is meaningless while the stream is off.
    // A live lock still goes through the original admission below.
    final waitingForGps = switch (admission.reason?.code) {
      ExternalCommandReasonCode.waitingForGpsLock ||
      ExternalCommandReasonCode.gpsAccuracyLow ||
      ExternalCommandReasonCode.gpsDataStale =>
        true,
      _ => false,
    };
    if (mode == null ||
        mode == ExternalSessionMode.passive ||
        (!admission.shouldExecute && !waitingForGps)) {
      return execute(command, admission);
    }

    if (_waiting != null) {
      return _refuse(ExternalCommandReason.alreadyStarting);
    }
    final state = gps(waiting: false);
    if (state == SiriGpsState.ready) return execute(command, admission);
    if (state == SiriGpsState.unavailable || command.expiresAt == null) {
      return _refuse(ExternalCommandReason.waitingForGpsLock);
    }
    if (externalCommandCannotCommit(command.expiresAt, now: clock.now())) {
      return _refuse(ExternalCommandReason.commandExpired);
    }

    final wake = _waiting = Completer<void>();
    final result = _waitForFix(command, wake, connectionGeneration());
    if (state == SiriGpsState.acquiring) return result;

    // Answer now so the next action can run. Keep the original command and
    // its radio deadline even though Siri is no longer waiting for a result.
    unawaited(result.then((outcome) {
      debugLog('[SIRI] Deferred Start finished: ${outcome.disposition.name} '
          '${outcome.message?.code.name ?? ''}');
    }, onError: (Object error) {
      debugError('[SIRI] Deferred Start failed: $error');
    }));
    return ExternalCommandCompletion(
      success: true,
      disposition: ExternalCommandDisposition.admitted,
      mode: mode,
      message: ExternalCommandReason.other(
        'Open MeshMapper now to start ${mode.displayName} when GPS locks.',
      ),
    );
  }

  Future<ExternalCommandCompletion> _waitForFix(ExternalSessionCommand command,
      Completer<void> wake, int generation) async {
    final remaining = command.expiresAt!.difference(clock.now()) -
        externalCommandCommitMargin;
    debugLog('[SIRI] Waiting up to ${remaining.inMilliseconds}ms for GPS');
    try {
      await wake.future.timeout(remaining);
    } on TimeoutException {
      if (identical(_waiting, wake)) _waiting = null;
      return _refuse(ExternalCommandReason.waitingForGpsLock);
    }
    if (!identical(_waiting, wake)) {
      return _refuse(const ExternalCommandReason.other('Start cancelled.'));
    }
    _waiting = null;
    if (connectionGeneration() != generation) {
      return _refuse(ExternalCommandReason.notConnected);
    }
    // Timers can be suspended with the app. Re-read wall time on wake.
    if (externalCommandCannotCommit(command.expiresAt, now: clock.now())) {
      return _refuse(ExternalCommandReason.commandExpired);
    }
    if (gps(waiting: true) != SiriGpsState.ready) {
      return _refuse(ExternalCommandReason.waitingForGpsLock);
    }
    return execute(command, admit(command));
  }

  void onGpsChanged() {
    final wake = _waiting;
    if (wake == null || wake.isCompleted) return;
    final state = gps(waiting: true);
    if (state == SiriGpsState.ready || state == SiriGpsState.unavailable) {
      wake.complete();
    }
  }

  bool cancel() {
    final wake = _waiting;
    if (wake == null) return false;
    _waiting = null;
    if (!wake.isCompleted) wake.complete();
    return true;
  }

  static ExternalCommandCompletion _refuse(ExternalCommandReason reason) =>
      ExternalCommandCompletion(
        success: false,
        disposition: ExternalCommandDisposition.refused,
        message: reason,
      );
}
