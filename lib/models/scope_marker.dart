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

  // Hive's DateTime adapter rounds to milliseconds. Preserve the original
  // request time used for map taps, separate from the answer and discovery.
  Map<String, dynamic> toHistory() {
    final entry = result!;
    return {
      'sent': sentAt.microsecondsSinceEpoch,
      'lat': latitude,
      'lon': longitude,
      'id': repeaterId,
      'discoverySnr': discoverySnr,
      'discoveryRssi': discoveryRssi,
      'resolved': entry.timestamp.microsecondsSinceEpoch,
      'discoveryLat': entry.latitude,
      'discoveryLon': entry.longitude,
      'key': entry.pubkeyHex,
      'outcome': entry.outcome.name,
      'scopes': entry.scopes,
      if (_signal != null) 'snr': _signal!.snr,
      if (_signal != null) 'rssi': _signal!.rssi,
    };
  }

  factory ScopeMarker.fromHistory(Map<String, dynamic> row) {
    final marker = ScopeMarker(
      sentAt: DateTime.fromMicrosecondsSinceEpoch(row['sent'] as int),
      latitude: row['lat'] as double,
      longitude: row['lon'] as double,
      repeaterId: row['id'] as String,
      discoverySnr: row['discoverySnr'] as double,
      discoveryRssi: row['discoveryRssi'] as int,
    );
    marker.finish(
      ScopeLogEntry(
        timestamp: DateTime.fromMicrosecondsSinceEpoch(row['resolved'] as int),
        latitude: row['discoveryLat'] as double,
        longitude: row['discoveryLon'] as double,
        repeaterId: marker.repeaterId,
        pubkeyHex: row['key'] as String,
        outcome: ScopeLogOutcome.values.byName(row['outcome'] as String),
        scopes: (row['scopes'] as List?)?.cast<String>(),
      ),
      signal: row['snr'] == null
          ? null
          : (snr: row['snr'] as double, rssi: row['rssi'] as int),
    );
    return marker;
  }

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
