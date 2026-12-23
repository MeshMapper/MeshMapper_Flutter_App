import 'dart:async';

export 'elapsed_clock_stub.dart' if (dart.library.io) 'elapsed_clock_io.dart';

/// Only the current process may use this anchor. An installation grant and a
/// stored tag range are both independent of the drive clock.
class DriveDeadline {
  String? _session;
  int _last = -1;
  int _expiry = -1;
  int? _until;
  int? _recoverUntil;
  bool get hasRecoveryAnchor => _recoverUntil != null;
  int? get until => _until;

  void invalidate() => _until = null;

  bool _sample(int now) {
    if (now < 0 || now < _last) {
      invalidate();
      _recoverUntil = 0;
      return false;
    }
    _last = now;
    return true;
  }

  /// Use the Date header from the pinned response and the original send
  /// time. Charge the whole round trip and the server's second granularity.
  /// An old activity receipt must never move a previously known expiry.
  ///
  /// The server stamps Date when the request arrives and grants 300 seconds
  /// from the second in which it handles the request. Both instants lie
  /// inside the round trip measured here, so the grant can read as 300 plus
  /// one second boundary for every whole second of that round trip, plus
  /// one. That much excess counts as 300 from the send time, which is never
  /// later than the real grant. Anything beyond it is not a grant.
  bool confirm(String sessionId,
      {required int sentMs,
      required int nowMs,
      required int? serverSeconds,
      required int expiresAt}) {
    if (sessionId != _session) {
      _session = sessionId;
      _expiry = -1;
      _recoverUntil = null;
      invalidate();
    }
    if (!_sample(nowMs) ||
        sentMs < 0 ||
        sentMs > nowMs ||
        serverSeconds == null ||
        serverSeconds <= 0) {
      return false;
    }
    final granted = expiresAt - serverSeconds;
    final boundaries = (nowMs - sentMs) ~/ 1000 + 1;
    if (granted < 1 || granted > 300 + boundaries || expiresAt <= _expiry) {
      return false;
    }
    final remaining = granted > 300 ? 300 : granted;
    _expiry = expiresAt;
    _until = sentMs + (remaining - 1) * 1000 + 1;
    _recoverUntil = _until! + 1500000;
    return true;
  }

  bool canTransmit(int elapsedMs, String sessionId) =>
      _session == sessionId &&
      _sample(elapsedMs) &&
      _until != null &&
      elapsedMs < _until!;

  bool recoverable(int elapsedMs, String sessionId) =>
      _session == sessionId &&
      _sample(elapsedMs) &&
      _recoverUntil != null &&
      elapsedMs < _recoverUntil!;
}

/// Both flood actions use the session TX slot. Direct requests do not need it.
enum RadioAction { direct, manualFlood, autoFlood }

/// Carries the original drive and driver intent through async write queues.
/// The permit is scoped to a single mapping command. Contact restoration,
/// receive operations and local companion configuration remain available.
class RadioPermit {
  const RadioPermit(this.allowed, {this.until, this.onSubmission});
  final void Function()? onSubmission;

  /// Only the transport knows when a refusal stops being certain.
  void submitting() {
    check();
    onSubmission?.call();
  }

  RadioPermit trackingSubmission(void Function() mark) =>
      RadioPermit(allowed, until: until, onSubmission: mark);
  final bool Function() allowed;
  final int? until;
  static final _key = Object();
  static RadioPermit? get current => Zone.current[_key] as RadioPermit?;
  static Future<void> local(Future<void> Function() send) =>
      current == null ? send() : runZoned(send, zoneValues: {_key: null});

  void check() {
    if (!allowed()) throw const TransmissionPaused();
  }

  T dispatch<T>(T Function() send) {
    check();
    return runZoned(send, zoneValues: {_key: this});
  }

  RadioPermit requiring(bool Function() condition) =>
      RadioPermit(() => condition() && allowed(),
          until: until, onSubmission: onSubmission);
}

class TransmissionPaused implements Exception {
  const TransmissionPaused();
}
