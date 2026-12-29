import 'dart:async';
import 'package:flutter/foundation.dart' show listEquals;
import 'dart:typed_data';

import '../../utils/debug_logger_io.dart';
import 'packet_metadata.dart';
import 'packet_validator.dart';

/// TX echo tracker for repeater detection during 5-second window
/// Reference: handleTxLogging() in wardrive.js (lines 3561-3710)
class TxTracker {
  bool isListening = false;
  DateTime? sentTimestamp;
  Uint8List? sentPayload;

  bool matches(PacketMetadata metadata) =>
      metadata.isMappingFlood &&
      listEquals(sentPayload, metadata.encryptedPayload);

  /// Map of repeaterId (hex) -> RepeaterEcho (direct 1-hop echoes)
  final Map<String, RepeaterEcho> repeaters = {};

  /// Map of repeaterId (hex) -> RepeaterEcho (multi-hop 2+ hop echoes)
  final Map<String, RepeaterEcho> multiHopRepeaters = {};

  Timer? _windowTimer;

  /// CARpeater prefix — when set, multi-hop packets with this firstHop are stripped
  /// to report the underlying repeater with null SNR/RSSI
  String? carpeaterPrefix;
  Iterable<String> carpeaterKeys = const [];

  bool _personalHop(String hop) =>
      (carpeaterPrefix != null &&
          PacketValidator.isCarpeaterIdMatch(hop, carpeaterPrefix!)) ||
      carpeaterKeys.any((key) => PacketValidator.isCarpeaterIdMatch(hop, key));

  /// Callback fired when a direct echo is received (for real-time UI updates)
  /// Parameters: (repeaterId, snr, rssi, isNew) - isNew is true for first time seeing this repeater
  /// snr/rssi are nullable for CARpeater pass-through (signal data is meaningless)
  void Function(String repeaterId, double? snr, int? rssi, bool isNew)?
      onEchoReceived;

  /// Callback fired when a multi-hop echo is received (for real-time UI updates)
  void Function(String repeaterId, double? snr, int? rssi,
      List<String> pathHops, bool isNew)? onMultiHopEchoReceived;

  /// Callback for carpeater drops (for quiet error logging)
  /// Called with repeater ID and reason when an echo is dropped due to carpeater detection
  void Function(String repeaterId, String reason)? onCarpeaterDrop;

  /// Function to check if a repeater ID should be ignored (user carpeater filter)
  /// Returns true if the repeater should be filtered out
  bool Function(String repeaterId)? shouldIgnoreRepeater;

  /// Regional CARpeater check (the region's shared list). A hop that matches
  /// is a plain drop, unlike the user's own CARpeater, which is stripped.
  bool Function(String hopHex)? isRegionalCarpeater;

  /// When true, skip RSSI carpeater check (user setting)
  bool disableRssiFilter = false;

  /// Arm only when the transport actually submits the immutable group bytes.
  void startTracking({
    required Uint8List payload,
    Duration windowDuration = const Duration(seconds: 5),
  }) {
    isListening = true;
    sentTimestamp = DateTime.now();
    sentPayload = payload;
    repeaters.clear();
    multiHopRepeaters.clear();

    // Start window timer
    _windowTimer?.cancel();
    _windowTimer = Timer(windowDuration, stopTracking);

    debugLog(
        '[TX LOG] Echo tracking window started (${windowDuration.inSeconds}s)');
  }

  /// Stop tracking echoes
  void stopTracking() {
    debugLog(
        '[TX LOG] Stopping echo tracking (heard ${repeaters.length} direct, '
        '${multiHopRepeaters.length} multi-hop repeaters)');

    isListening = false;
    _windowTimer?.cancel();
    _windowTimer = null;

    // Log final results
    if (repeaters.isNotEmpty) {
      for (final entry in repeaters.entries) {
        debugLog(
            '[TX LOG] Final direct: ${entry.key} -> SNR=${entry.value.snr ?? 'null'}, seen=${entry.value.seenCount}x');
      }
    }
    if (multiHopRepeaters.isNotEmpty) {
      for (final entry in multiHopRepeaters.entries) {
        debugLog(
            '[TX LOG] Final multi-hop: ${entry.key} -> SNR=${entry.value.snr ?? 'null'}, '
            'hops=${entry.value.pathHops.length}, seen=${entry.value.seenCount}x');
      }
    }
  }

  /// Handle incoming packet, check if it's an echo
  /// Returns TxEchoResult indicating whether packet was consumed and how
  Future<TxEchoResult> handlePacket(PacketMetadata metadata) async {
    if (!isListening || !matches(metadata)) return TxEchoResult.notEcho;

    try {
      // Extract first hop (first repeater) for use in validation and logging
      var pathHex = metadata.firstHopHex!;

      // CARpeater pass-through: strip CARpeater hop and report underlying repeater
      bool carpeaterStripped = false;
      double? reportedSnr = metadata.snr;
      int? reportedRssi = metadata.rssi;

      if (_personalHop(pathHex)) {
        if (metadata.pathHashCount < 2) {
          debugLog('[TX LOG] CARpeater pass-through: single-hop, dropping');
          return TxEchoResult.notEcho;
        }
        // Multi-hop: strip CARpeater, report underlying repeater (second hop)
        final underlyingHex = metadata.getHopHex(1)!;
        debugLog(
            '[TX LOG] CARpeater pass-through: stripped $pathHex, reporting underlying repeater $underlyingHex');
        pathHex = underlyingHex;
        // A second saved car cannot be credited as a fixed repeater.
        if (carpeaterKeys.isNotEmpty && _personalHop(underlyingHex)) {
          return TxEchoResult.notEcho;
        }
        carpeaterStripped = true;
        reportedSnr = null;
        reportedRssi = null;
      }

      // Determine if this is a multi-hop echo (2+ hops, not CARpeater-stripped)
      final bool isMultiHop = !carpeaterStripped && metadata.pathHashCount > 1;

      // For multi-hop: use lastHop as reporting repeater, build display path
      List<String> displayHops = const [];
      if (isMultiHop) {
        pathHex = metadata.lastHopHex!;
        if (carpeaterKeys.isNotEmpty && _personalHop(pathHex)) {
          return TxEchoResult.notEcho;
        }
        displayHops = [
          for (var i = 0; i < metadata.pathHashCount; i++)
            metadata.getHopHex(i)!,
        ];
        debugLog(
            '[TX LOG] Multi-hop echo (pathHashCount=${metadata.pathHashCount}): '
            'reporting repeater=$pathHex, path=${displayHops.join(' → ')}');
      }

      // Regional CARpeaters (the shared list) are a plain drop, checked on
      // the repeater about to be credited AFTER the own-CARpeater strip: a
      // packet can arrive as someone else's CARpeater into ours, and the
      // strip would otherwise credit the other car. The first hop is checked
      // too, because a CARpeater that heard our ping says nothing about fixed
      // coverage. Debug log only: a car followed for ten minutes would flood
      // the error log.
      if (isRegionalCarpeater != null &&
          (isRegionalCarpeater!(pathHex) ||
              isRegionalCarpeater!(metadata.firstHopHex!))) {
        debugLog(
            '[TX LOG] ❌ DROPPED: echo via regional CARpeater (first=${metadata.firstHopHex}, credited=$pathHex)');
        return TxEchoResult.notEcho;
      }

      // VALIDATION STEP 2: Check user carpeater filter
      if (!carpeaterStripped &&
          shouldIgnoreRepeater != null &&
          shouldIgnoreRepeater!(pathHex.toUpperCase())) {
        debugLog(
            '[TX LOG] ❌ DROPPED: Repeater $pathHex ignored by user carpeater filter');
        return TxEchoResult.notEcho;
      }

      // VALIDATION STEP 2.5: Check RSSI (carpeater failsafe)
      if (carpeaterStripped) {
        debugLog('[TX LOG] RSSI check skipped (CARpeater pass-through)');
      } else if (disableRssiFilter) {
        debugLog(
            '[TX LOG] RSSI filter disabled by user, skipping carpeater check');
      } else if (PacketValidator.isCarpeater(metadata.rssi)) {
        debugLog(
            '[TX LOG] ❌ DROPPED: RSSI too strong (${metadata.rssi} ≥ ${PacketValidator.maxRssiThreshold}) '
            '- possible carpeater (RSSI failsafe), repeater=$pathHex');
        debugLog(
            '[TX LOG] onCarpeaterDrop callback is ${onCarpeaterDrop != null ? "SET" : "NULL"}');
        onCarpeaterDrop?.call(
            pathHex, 'RSSI too strong (${metadata.rssi} dBm)');
        return TxEchoResult.notEcho;
      } else {
        debugLog(
            '[TX LOG] ✓ RSSI OK (${metadata.rssi} < ${PacketValidator.maxRssiThreshold})');
      }

      // --- Validation passed, store the echo ---

      final targetMap = isMultiHop ? multiHopRepeaters : repeaters;
      final echoType = isMultiHop ? 'multi-hop' : 'direct';

      debugLog(
          '[PING] Repeater echo accepted ($echoType): repeater=$pathHex, SNR=$reportedSnr, '
          'full_path_length=${metadata.pathHashCount}${carpeaterStripped ? ' (CARpeater stripped)' : ''}');

      // Deduplication: check if we already have this repeater
      bool isNewRepeater = false;
      if (targetMap.containsKey(pathHex)) {
        final existing = targetMap[pathHex]!;
        debugLog('[PING] Deduplication ($echoType): path $pathHex already seen '
            '(existing SNR=${existing.snr}, new SNR=$reportedSnr)');

        final shouldUpdate = reportedSnr != null && existing.snr != null
            ? reportedSnr > existing.snr!
            : reportedSnr != null && existing.snr == null;
        if (shouldUpdate) {
          debugLog(
              '[PING] Deduplication decision: updating path $pathHex with better SNR: '
              '${existing.snr} -> $reportedSnr');
          targetMap[pathHex] = RepeaterEcho(
            repeaterId: pathHex,
            snr: reportedSnr,
            rssi: reportedRssi,
            seenCount: existing.seenCount + 1,
            isMultiHop: isMultiHop,
            pathHops: displayHops,
          );
        } else {
          debugLog(
              '[PING] Deduplication decision: keeping existing SNR for path $pathHex '
              '(existing ${existing.snr} >= new $reportedSnr)');
          existing.seenCount++;
        }
      } else {
        isNewRepeater = true;
        debugLog(
            '[PING] Adding new $echoType echo: path=$pathHex, SNR=$reportedSnr, RSSI=$reportedRssi');
        targetMap[pathHex] = RepeaterEcho(
          repeaterId: pathHex,
          snr: reportedSnr,
          rssi: reportedRssi,
          seenCount: 1,
          isMultiHop: isMultiHop,
          pathHops: displayHops,
        );
      }

      // Notify appropriate callback
      final best = targetMap[pathHex]!;
      if (isMultiHop) {
        debugLog('[TX LOG] Invoking onMultiHopEchoReceived callback');
        onMultiHopEchoReceived?.call(
            pathHex, best.snr, best.rssi, displayHops, isNewRepeater);
      } else {
        debugLog(
            '[TX LOG] Invoking onEchoReceived callback (callback=${onEchoReceived != null ? "SET" : "NULL"})');
        if (onEchoReceived != null) {
          onEchoReceived!(pathHex, best.snr, best.rssi, isNewRepeater);
          debugLog('[TX LOG] onEchoReceived callback invoked successfully');
        }
      }

      debugLog('[TX LOG] ✅ Echo tracked successfully ($echoType)');
      return isMultiHop ? TxEchoResult.multiHopEcho : TxEchoResult.directEcho;
    } catch (error, stackTrace) {
      debugError('[TX LOG] Error processing rx_log entry: $error');
      debugError('[TX LOG] Stack trace: $stackTrace');
      return TxEchoResult.notEcho;
    }
  }

  /// Dispose of resources
  void dispose() {
    stopTracking();
  }
}

/// Result of TxTracker.handlePacket()
enum TxEchoResultType { notEcho, directEcho, multiHopEcho }

class TxEchoResult {
  final TxEchoResultType type;

  const TxEchoResult._(this.type);
  static const notEcho = TxEchoResult._(TxEchoResultType.notEcho);
  static const directEcho = TxEchoResult._(TxEchoResultType.directEcho);
  static const multiHopEcho = TxEchoResult._(TxEchoResultType.multiHopEcho);
}

/// Repeater echo data
class RepeaterEcho {
  final String repeaterId; // Hex string
  double? snr; // Best SNR seen (null for CARpeater pass-through)
  int? rssi; // RSSI value (dBm) (null for CARpeater pass-through)
  int seenCount; // Times observed
  final bool isMultiHop;
  final List<String> pathHops;

  RepeaterEcho({
    required this.repeaterId,
    this.snr,
    this.rssi,
    this.seenCount = 1,
    this.isMultiHop = false,
    this.pathHops = const [],
  });
}
