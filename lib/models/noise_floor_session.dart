import 'package:flutter/material.dart';
import 'package:hive/hive.dart';
import '../utils/ping_colors.dart';
import '../services/server_config.dart';
import 'log_entry.dart';
import 'scope_marker.dart';
import 'drive_activity.dart';
import '../utils/drive_coverage.dart';

part 'noise_floor_session.g.dart';

/// A single noise floor sample recorded at a point in time
@HiveType(typeId: 10)
class NoiseFloorSample extends HiveObject {
  @HiveField(0)
  final DateTime timestamp;

  @HiveField(1)
  final int noiseFloor; // dBm

  NoiseFloorSample({
    required this.timestamp,
    required this.noiseFloor,
  });
}

/// Type of ping event for graph markers
@HiveType(typeId: 11)
enum PingEventType {
  @HiveField(0)
  txSuccess, // Green: TX heard by repeater

  @HiveField(1)
  txFail, // Red: TX not heard

  @HiveField(2)
  rx, // Blue: Passive RX received

  @HiveField(3)
  discSuccess, // Purple: Discovery got response

  @HiveField(4)
  discFail, // Grey: Discovery no response

  @HiveField(5)
  traceSuccess, // Cyan: Trace got response

  @HiveField(6)
  traceFail, // Grey: Trace no response

  @HiveField(7)
  txMultiHopOnly, // RX color: TX got multi-hop echoes but no direct

  @HiveField(8)
  deferred, // Hollow yellow: Smart Pinging held a ping on recent coverage
}

/// Reporting a DROP affects the upload. A missed Discovery is still a
/// Discovery in History, even when scoped floods are disabled.
PingEventType discoveryHistoryType({
  required bool success,
  required bool reportDrop,
}) {
  if (success) return PingEventType.discSuccess;
  return !ServerConfig.isAlpha && reportDrop
      ? PingEventType.txFail
      : PingEventType.discFail;
}

/// Repeater info for graph markers
@HiveType(typeId: 14)
class MarkerRepeaterInfo extends HiveObject {
  @HiveField(0)
  final String repeaterId;

  @HiveField(1)
  final double snr;

  @HiveField(2)
  final int rssi;

  /// Full public key hex from DISC responses (64 chars) for exact repeater matching.
  /// Null for TX/RX pings which only have 1-byte IDs.
  @HiveField(3)
  final String? pubkeyHex;

  /// Hop path for multi-hop echoes. Null = direct 1-hop echo, non-null = multi-hop.
  @HiveField(4)
  final List<String>? pathHops;

  // Absent in older History records. Zero is a real SNR reading.
  @HiveField(5)
  final double? remoteSnr;

  @HiveField(6)
  final String? nodeType;

  MarkerRepeaterInfo({
    required this.repeaterId,
    required this.snr,
    required this.rssi,
    this.pubkeyHex,
    this.pathHops,
    this.remoteSnr,
    this.nodeType,
  });

  factory MarkerRepeaterInfo.fromDiscovery(DiscoveredNodeEntry node) =>
      MarkerRepeaterInfo(
        repeaterId: node.repeaterId,
        snr: node.localSnr,
        rssi: node.localRssi,
        pubkeyHex: node.pubkeyHex,
        remoteSnr: node.hasRemoteSnr ? node.remoteSnr : null,
        nodeType: node.nodeType,
      );

  DiscoveredNodeEntry get asDiscovery => DiscoveredNodeEntry(
        repeaterId: repeaterId,
        nodeType: nodeType ?? '',
        localSnr: snr,
        localRssi: rssi,
        remoteSnr: remoteSnr ?? 0,
        hasRemoteSnr: remoteSnr != null,
        pubkeyHex: pubkeyHex,
      );
}

/// A ping event marker with timestamp, type, and noise floor at time of event
@HiveType(typeId: 12)
class PingEventMarker extends HiveObject {
  @HiveField(0)
  final DateTime timestamp;

  @HiveField(1)
  final PingEventType type;

  @HiveField(2)
  final int noiseFloor; // dBm at time of event

  @HiveField(3)
  final double? latitude;

  @HiveField(4)
  final double? longitude;

  @HiveField(5)
  final List<MarkerRepeaterInfo>? repeaters;

  // A target is known even when no repeater replied.
  @HiveField(6)
  final String? traceTarget;

  PingEventMarker({
    required this.timestamp,
    required this.type,
    required this.noiseFloor,
    this.latitude,
    this.longitude,
    this.repeaters,
    this.traceTarget,
  });

  /// Get the color for this event type
  Color get color => switch (type) {
        PingEventType.txSuccess => PingColors.txSuccess,
        PingEventType.txFail => PingColors.txFail,
        PingEventType.rx => PingColors.rx,
        PingEventType.discSuccess => PingColors.discSuccess,
        PingEventType.discFail => PingColors.discFail,
        PingEventType.traceSuccess => PingColors.traceSuccess,
        PingEventType.traceFail => PingColors.noResponse,
        PingEventType.txMultiHopOnly => PingColors.rx,
        PingEventType.deferred => PingColors.deferred,
      };

  /// Get a display label for this event type
  String get label => switch (type) {
        PingEventType.txSuccess => 'TX Success',
        PingEventType.txFail => 'TX Fail',
        PingEventType.rx => 'RX',
        PingEventType.discSuccess => 'DISC Success',
        PingEventType.discFail => 'DISC Fail',
        PingEventType.traceSuccess => 'Trace Success',
        PingEventType.traceFail => 'Trace Fail',
        PingEventType.txMultiHopOnly => 'TX Multi-hop',
        PingEventType.deferred => 'Deferred',
      };
}

/// A recording session for noise floor and ping events
/// A session starts when the user enables an automatic mode,
/// and ends when they disable it (or disconnect)
@HiveType(typeId: 13)
class NoiseFloorSession extends HiveObject {
  @HiveField(0)
  final String id; // UUID

  @HiveField(1)
  final DateTime startTime;

  @HiveField(2)
  DateTime? endTime;

  @HiveField(3)
  final String mode; // 'active' or 'passive'

  @HiveField(4)
  final List<NoiseFloorSample> samples;

  @HiveField(5)
  final List<PingEventMarker> markers;

  // Keep scope lookups separate from pings and chart statistics. Primitive
  // fields let earlier app versions skip these records without a new adapter.
  @HiveField(6, defaultValue: [])
  final List<Map<String, dynamic>> scopeRecords;

  // Absent for older sessions. Store only aggregate counts and the grid
  // actually used by this drive. No keys or advert contents go into History.
  @HiveField(7)
  final Map<String, dynamic>? activity;

  DriveCoverage? get coverage => activity == null
      ? null : DriveCoverage(activity!['grid'] as int, activity!['cells'] as Map);

  String? get driveRef => activity == null ? null : id.replaceAll('-', '');

  bool confirm(RegionalDiscovery item) {
    if (driveRef != item.drive || item.count <= 0) return false;
    final regions = (activity!['regions'] ??= <String, dynamic>{}) as Map;
    final previous = regions[item.region];
    if (previous != null && previous['count'] >= item.count) return false;
    final localName = activity!['zoneNames']?[item.region];
    regions[item.region] = {
      'name': item.name == item.region && localName is String ? localName : item.name,
      'count': item.count,
    };
    return true;
  }

  void recordScope(ScopeMarker request) {
    if (!isActive || request.pending || !request.visible) return;
    scopeRecords.add(request.toHistory());
  }

  NoiseFloorSession({
    required this.id,
    this.activity,
    required this.startTime,
    this.endTime,
    required this.mode,
    List<NoiseFloorSample>? samples,
    List<PingEventMarker>? markers,
    List<Map<String, dynamic>> scopeRecords = const [],
  })  : samples = samples ?? [],
        markers = markers ?? [],
        scopeRecords = List.of(scopeRecords);

  /// Duration of the session
  Duration get duration => (endTime ?? DateTime.now()).difference(startTime);

  /// Whether the session is currently active (recording)
  bool get isActive => endTime == null;

  /// Display name for the mode
  String get modeDisplay => switch (mode) {
        'active' => 'Active Mode',
        'hybrid' => 'Hybrid Mode',
        'targeted' => 'Trace Mode',
        _ => 'Discovery Mode',
      };

  /// Formatted duration string (M:SS or H:MM:SS for long sessions)
  String get durationDisplay {
    final d = duration;
    if (d.inHours > 0) {
      return '${d.inHours}:${(d.inMinutes % 60).toString().padLeft(2, '0')}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
    }
    return '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
  }

  /// Get min and max noise floor values for chart scaling
  ({int min, int max}) get noiseFloorRange {
    if (samples.isEmpty) {
      return (min: -120, max: -60);
    }
    int minVal = samples.first.noiseFloor;
    int maxVal = samples.first.noiseFloor;
    for (final sample in samples) {
      if (sample.noiseFloor < minVal) minVal = sample.noiseFloor;
      if (sample.noiseFloor > maxVal) maxVal = sample.noiseFloor;
    }
    // Add some padding
    return (min: minVal - 5, max: maxVal + 5);
  }
}
