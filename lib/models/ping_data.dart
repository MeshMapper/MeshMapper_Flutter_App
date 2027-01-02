import 'package:hive/hive.dart';

import '../services/server_config.dart';
import 'drive_activity.dart';

part 'ping_data.g.dart';

/// Type of ping (TX = transmitted, RX = received from repeater)
@HiveType(typeId: 0)
enum PingType {
  @HiveField(0)
  tx,

  @HiveField(1)
  rx,
}

/// TX mapping ping and repeater echoes
@HiveType(typeId: 1)
class TxPing {
  @HiveField(0)
  final double latitude;

  @HiveField(1)
  final double longitude;

  @HiveField(2)
  final int power;

  @HiveField(3)
  final DateTime timestamp;

  @HiveField(4)
  final String deviceId;

  /// Heard repeaters (populated after echo tracking window ends)
  /// Not persisted to Hive - transient runtime data
  final List<HeardRepeater> heardRepeaters;

  TxPing({
    required this.latitude,
    required this.longitude,
    required this.power,
    required this.timestamp,
    required this.deviceId,
    List<HeardRepeater>? heardRepeaters,
  }) : heardRepeaters = heardRepeaters ?? [];

  Map<String, dynamic> toApiJson() {
    return {
      'type': 'TX',
      'lat': latitude,
      'lon': longitude,
      'power': power,
      'timestamp': timestamp.millisecondsSinceEpoch,
      'device_id': deviceId,
    };
  }
}

/// RX ping data - received from repeater echoes
@HiveType(typeId: 2)
class RxPing {
  @HiveField(0)
  final double latitude;

  @HiveField(1)
  final double longitude;

  @HiveField(2)
  final String repeaterId;

  @HiveField(3)
  final DateTime timestamp;

  @HiveField(4)
  final double snr;

  @HiveField(5)
  final int rssi;

  /// Display path hops, origin → ... → us. Already CARpeater-stripped.
  /// Transient (not persisted to Hive); empty when reloaded from disk.
  final List<String> pathHops;

  const RxPing({
    required this.latitude,
    required this.longitude,
    required this.repeaterId,
    required this.timestamp,
    required this.snr,
    required this.rssi,
    this.pathHops = const [],
  });

  Map<String, dynamic> toApiJson() {
    return {
      'type': 'RX',
      'lat': latitude,
      'lon': longitude,
      'repeater_id': repeaterId,
      'timestamp': timestamp.millisecondsSinceEpoch,
      'snr': snr,
      'rssi': rssi,
    };
  }
}

/// Repeater that heard a TX ping (from echo tracking)
class HeardRepeater {
  final String repeaterId; // Hex ID (e.g., "4e", "77")
  final double? snr; // Best SNR observed (null for CARpeater pass-through)
  final int? rssi; // RSSI in dBm (null for CARpeater pass-through)
  final int seenCount; // How many times this repeater was heard
  final List<String>? pathHops; // null = direct echo, non-null = multi-hop

  const HeardRepeater({
    required this.repeaterId,
    this.snr,
    this.rssi,
    this.seenCount = 1,
    this.pathHops,
  });
}

/// Information about a known repeater
class RepeaterInfo {
  final String id;
  final String name;

  const RepeaterInfo({
    required this.id,
    required this.name,
  });
}

/// Ping statistics
class PingStats {
  final int txCount;
  final int rxCount;
  final DiscoveryTotals discovery;
  final int scopedSends;
  final int skipped;
  final int discCount; // Windows with at least one observation.

  /// The Alpha map, watch and Live Activity all show requests sent.
  int get displayedDiscoveryCount =>
      ServerConfig.isAlpha ? discovery.sent : discCount;
  final int traceCount; // Trace count (Targeted Mode)

  /// Scope requests a repeater answered with its scope list (Discovery/Hybrid
  /// scope discovery), one per answering repeater, counted whether or not the
  /// hourly cap let the answer upload. Lives here, not on the scope log, so
  /// it resets with TX/DISC/Trace (`PingService.resetStats`, a new
  /// connection) and is not cut by Clear logs or the log's 500-entry cap.
  final int scopeCount;
  final int successfulUploads;
  final int failedUploads;
  final int queuedCount;

  const PingStats({
    this.txCount = 0,
    this.rxCount = 0,
    this.discovery = const DiscoveryTotals(),
    this.scopedSends = 0,
    this.skipped = 0,
    this.discCount = 0,
    this.traceCount = 0,
    this.scopeCount = 0,
    this.successfulUploads = 0,
    this.failedUploads = 0,
    this.queuedCount = 0,
  });

  PingStats copyWith({
    int? txCount,
    int? rxCount,
    DiscoveryTotals? discovery,
    int? scopedSends,
    int? skipped,
    int? discCount,
    int? traceCount,
    int? scopeCount,
    int? successfulUploads,
    int? failedUploads,
    int? queuedCount,
  }) {
    return PingStats(
      txCount: txCount ?? this.txCount,
      rxCount: rxCount ?? this.rxCount,
      discovery: discovery ?? this.discovery,
      scopedSends: scopedSends ?? this.scopedSends,
      skipped: skipped ?? this.skipped,
      discCount: discCount ?? this.discCount,
      traceCount: traceCount ?? this.traceCount,
      scopeCount: scopeCount ?? this.scopeCount,
      successfulUploads: successfulUploads ?? this.successfulUploads,
      failedUploads: failedUploads ?? this.failedUploads,
      queuedCount: queuedCount ?? this.queuedCount,
    );
  }

  double get successRate {
    final total = successfulUploads + failedUploads;
    if (total == 0) return 0;
    return successfulUploads / total;
  }
}
