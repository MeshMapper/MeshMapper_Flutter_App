import 'package:flutter/foundation.dart';

import 'scope_log_entry.dart';
import '../services/meshcore/scope_reply_signal.dart';

/// A local display snapshot taken at the radio's direct SENT confirmation.
/// Location and signal readings here never feed the upload or scoring path.
class ScopeMarker extends ChangeNotifier {
  ScopeMarker({
    required this.sentAt,
    required this.latitude,
    required this.longitude,
    required this.repeaterId,
    required this.discoveryRssi,
    required this.discoverySnr,
  });

  final DateTime sentAt;
  final double latitude;
  final double longitude;
  final String repeaterId;
  final int discoveryRssi;
  final double discoverySnr;

  ScopeReplySignal? _signal;
  ScopeReplySignal? get replySignal => _signal;

  ScopeLogEntry? _result;
  ScopeLogEntry? get result => _result;
  bool _pending = true;
  bool get pending => _pending;
  bool get timedOut => _result?.outcome == ScopeLogOutcome.noResponse;
  bool get visible =>
      pending ||
      timedOut ||
      _result?.outcome == ScopeLogOutcome.answered ||
      _result?.outcome == ScopeLogOutcome.withheldHourlyCap;

  void finish(ScopeLogEntry? entry, {ScopeReplySignal? signal}) {
    if (!_pending) return;
    _pending = false;
    _result = entry;
    if (entry?.outcome == ScopeLogOutcome.answered ||
        entry?.outcome == ScopeLogOutcome.withheldHourlyCap) {
      _signal = signal;
    }
    notifyListeners();
  }
}
