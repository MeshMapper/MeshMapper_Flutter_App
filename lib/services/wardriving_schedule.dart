import 'dart:math' as math;

import 'app_auth/drive_deadline.dart';

/// A single opportunity. A callback from an earlier attempt cannot complete it.
class WardrivingAttempt {
  WardrivingAttempt._(this.action);
  final RadioAction action;
}

/// Only elapsed time survives replacement of the BLE/TCP transport.
/// A new connection still needs fresh grants, radio setup and a new schedule.
class WardrivingTiming {
  int _start = -1;
  int? _lastAutomatic;
  int? _skipFlood;
  String? _member;
  int _cooldownUntil = 0;
  int _listenUntil = 0;
}

/// One schedule per radio. Arm a single timer for [nextDueMs], including after
/// a skipped slot. The owner supplies current authorization, radio, GPS and
/// tracker checks. Call [beginDispatch] immediately before the radio write.
class WardrivingSchedule {
  WardrivingSchedule({
    required this.allowed,
    this.preferredFloodSeconds = 60,
    this.nowMs = elapsedMilliseconds,
    WardrivingTiming? timing,
  }) : _timing = timing ?? WardrivingTiming() {
    _validateInterval(preferredFloodSeconds);
  }

  final bool Function(RadioAction) allowed;
  final int Function() nowMs;
  final int preferredFloodSeconds;

  static const _discoveryMs = 30000;
  static const _firstFloodMs = 15000;
  static const _cooldownMs = 15000;
  static const _discoveryListenMs = 7000;
  static const _floodListenMs = 5000;

  final WardrivingTiming _timing;
  int? _discovery;
  int? _flood;
  int _interval = 0;
  int _generation = 0;
  int? _transfer;
  bool _continueFloods = false;
  WardrivingAttempt? _pending;
  WardrivingAttempt? _inFlight;
  int? _manualTarget;
  RadioAction? _held;

  /// Absolute end of this sweep, even when a flood comes first.
  int? get nextDiscoveryMs => _discovery;

  int? get nextDueMs {
    final discovery = _discovery;
    if (discovery == null) return null;
    return math.min(discovery, _flood ?? discovery);
  }

  int get cooldownMs => math.max(0, _timing._cooldownUntil - nowMs());

  /// The caller must fit the whole scope lease, write and answer in this gap.
  int get scopeBudgetMs {
    final due = nextDueMs;
    final now = nowMs();
    if (due == null ||
        _pending != null ||
        _inFlight != null ||
        now < _timing._listenUntil) {
      return 0;
    }
    return math.max(0, due - now);
  }

  static void _validateInterval(int seconds) {
    if (seconds != 30 && seconds != 60 && seconds != 120) {
      throw ArgumentError.value(seconds, 'flood interval');
    }
  }

  /// Omit the minimum for a direct drive. Supply it only after the member
  /// scope, session grant and radio configuration have all been confirmed.
  void start({int? minimumFloodSeconds, bool restore = false, String? member}) {
    stop();
    final now = nowMs();
    if (now < 0) return;
    // A manual ping replaces one absolute slot, even across a reconnect.
    // A different drive or member must get its own schedule.
    if (!restore || _timing._member != member) _timing._skipFlood = null;
    _timing._member = member;
    if (restore && _timing._start >= 0) {
      // The same radio kept its clock while the destination was admitting
      // the drive. Discard every slot that elapsed during the transfer.
      _discovery = _future(_timing._start, _discoveryMs, now);
    } else {
      _timing._start = now;
      _discovery = now;
    }
    if (minimumFloodSeconds != null) {
      resumeFloods(minimumFloodSeconds: minimumFloodSeconds);
    }
  }

  void stop() {
    pauseFloods();
    _discovery = null;
    _transfer = null;
    _pending = null;
    _held = null;
    // Actual on-air spacing belongs to the radio, even across a quick restart.
  }

  void pauseFloods() {
    _continueFloods = false;
    _flood = null;
    _manualTarget = null;
    if (_pending?.action != RadioAction.direct) _pending = null;
    if (_held == RadioAction.autoFlood) _held = null;
  }

  /// Explicit resume or a successful continuous transfer. Never make up a
  /// missed opportunity. Keep the original drive's 15-second phase.
  void resumeFloods({required int minimumFloodSeconds}) {
    if (_discovery == null || _transfer != null) return;
    pauseFloods();
    _validateInterval(minimumFloodSeconds);
    _interval = math.max(minimumFloodSeconds, preferredFloodSeconds) * 1000;
    _flood = _future(_timing._start + _firstFloodMs, _interval, nowMs());
    _continueFloods = true;
  }

  int beginTransfer() {
    _timing._skipFlood = null;
    final active = _continueFloods;
    pauseFloods();
    _continueFloods = active;
    _pending = null;
    _held = null;
    return _transfer = ++_generation;
  }

  /// A null minimum means admission or scope setup failed. Future transfers
  /// cannot undo that pause. The driver must explicitly resume.
  void finishTransfer(int token, {required int? minimumFloodSeconds}) {
    if (token != _transfer) return;
    _transfer = null;
    if (_continueFloods && minimumFloodSeconds != null) {
      resumeFloods(minimumFloodSeconds: minimumFloodSeconds);
    } else {
      pauseFloods();
    }
  }

  static int _future(int at, int interval, int now) =>
      at > now ? at : at + ((now - at) ~/ interval + 1) * interval;

  void afterSuspension() {
    final now = nowMs();
    _pending = null;
    _held = null;
    if (_discovery != null) {
      _discovery = _future(_discovery!, _discoveryMs, now);
    }
    if (_flood != null) _flood = _future(_flood!, _interval, now);
  }

  /// Consume each due slot once. Discovery wins if both callbacks are late.
  /// A deferred request expires at the next scheduled radio opportunity.
  WardrivingAttempt? due() {
    final now = nowMs();
    if (_discovery == null || now < nextDueMs!) return null;
    _pending = null;
    _held = null;
    final sweep = now >= _discovery!;
    if (sweep) _discovery = _future(_discovery!, _discoveryMs, now);
    final replaced = _flood == _timing._skipFlood;
    if (_flood != null && now >= _flood!) {
      _flood = _future(_flood!, _interval, now);
      if ((_timing._skipFlood ?? 0) <= now) _timing._skipFlood = null;
    }
    if (sweep) return _reserve(RadioAction.direct);
    return replaced ? null : _reserve(RadioAction.autoFlood);
  }

  bool get manualReady =>
      _pending == null &&
      _inFlight == null &&
      _eligible(RadioAction.manualFlood);

  WardrivingAttempt? manual() => _reserve(RadioAction.manualFlood);

  WardrivingAttempt? _reserve(RadioAction action) {
    if (_pending != null || _inFlight != null || !_eligible(action)) {
      return null;
    }
    return _pending = WardrivingAttempt._(action);
  }

  bool _eligible(RadioAction action) {
    final now = nowMs();
    if (_discovery == null || now < _timing._listenUntil || now >= nextDueMs!) {
      return false;
    }
    if (action == RadioAction.direct) {
      return now + _discoveryListenMs <= nextDueMs! && allowed(action);
    }
    if (_flood == null ||
        now < _timing._cooldownUntil ||
        now + _floodListenMs > _discovery!) {
      return false;
    }
    if (action == RadioAction.autoFlood &&
        _timing._lastAutomatic != null &&
        now < _timing._lastAutomatic! + _interval) {
      return false;
    }
    return allowed(action);
  }

  bool canDispatch(WardrivingAttempt attempt) =>
      identical(_pending, attempt) && _eligible(attempt.action);

  /// Final check at submission. Only [sent] or [failed] can release the
  /// radio once a write has begun, even across a transfer or Stop.
  bool beginDispatch(WardrivingAttempt attempt) {
    if (!canDispatch(attempt)) return false;
    _pending = null;
    _inFlight = attempt;
    _manualTarget = attempt.action == RadioAction.manualFlood ? _flood : null;
    return true;
  }

  /// Auto Skip and movement checks may hold an otherwise eligible request.
  void hold(WardrivingAttempt attempt) {
    if (!identical(_pending, attempt)) return;
    if (attempt.action != RadioAction.manualFlood) _held = attempt.action;
    _pending = null;
  }

  WardrivingAttempt? releaseHeld() {
    final action = _held;
    if (action == null) return null;
    final attempt = _reserve(action);
    if (attempt != null) _held = null;
    return attempt;
  }

  void cancel(WardrivingAttempt attempt) {
    if (identical(_pending, attempt)) _pending = null;
  }

  /// Only use this for a confirmed failure before transmission.
  void failed(WardrivingAttempt attempt) {
    if (identical(_inFlight, attempt)) _inFlight = null;
  }

  /// Account for a transmission even if its original slot has passed.
  void sent(WardrivingAttempt attempt, {int? submittedAtMs}) {
    if (!identical(_inFlight, attempt)) return;
    _inFlight = null;
    final now = submittedAtMs ?? nowMs();
    if (attempt.action == RadioAction.direct) {
      _timing._listenUntil = now + _discoveryListenMs;
      return;
    }
    _timing._listenUntil = now + _floodListenMs;
    _timing._cooldownUntil = now + _cooldownMs;
    if (attempt.action == RadioAction.manualFlood) {
      if (_manualTarget == _flood) _timing._skipFlood = _manualTarget;
      if (_held == RadioAction.autoFlood) _held = null;
    } else {
      _timing._lastAutomatic = now;
    }
  }
}
