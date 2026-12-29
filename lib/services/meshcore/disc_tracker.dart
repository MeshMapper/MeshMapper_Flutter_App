import 'dart:async';
import 'dart:typed_data';

import 'package:clock/clock.dart';

import '../../utils/debug_logger_io.dart';
import '../server_config.dart';
import 'packet_validator.dart';
import 'protocol_constants.dart';

/// Discovery response tracker for efficient repeater mapping
/// Listens for 0x8E PUSH_CODE_CONTROL_DATA packets during discovery window
/// Reference: MeshCore discovery protocol
class DiscTracker {
  bool isListening = false;
  DateTime? startTime;

  /// Best SNR per full key in Alpha, per path prefix in earlier builds.
  final Map<String, DiscoveredNode> nodes = {};

  Timer? _windowTimer;

  /// This sweep's own tag and when its command was submitted to the radio.
  /// Only a reply carrying [_ownTag] gets a reply time.
  Uint8List? _ownTag;
  DateTime? _sentAt;

  /// Callback to check if a repeater should be ignored (carpeater filter)
  final bool Function(String repeaterId)? shouldIgnoreRepeater;

  /// Regional CARpeater check on the full 32-byte key a discovery response
  /// carries. A match is a plain drop.
  final bool Function(String pubkeyHex)? isRegionalCarpeaterKey;

  /// When true, skip RSSI carpeater check (user setting)
  final bool disableRssiFilter;

  /// Callback for carpeater drops (for quiet error logging)
  /// Called with repeater ID and reason when a discovery response is dropped due to carpeater detection
  void Function(String repeaterId, String reason)? onCarpeaterDrop;

  /// Callback fired when a new node is discovered
  /// Parameters: (node, isNew) - isNew is true for first time seeing this node
  void Function(DiscoveredNode node, bool isNew)? onNodeDiscovered;

  /// Number of bytes per hop in path hash (1, 2, or 3). Controls repeater ID length.
  final int hopBytes;

  DiscTracker(
      {this.shouldIgnoreRepeater,
      this.isRegionalCarpeaterKey,
      this.disableRssiFilter = false,
      this.hopBytes = 1});

  /// Callback fired when discovery window completes
  void Function(List<DiscoveredNode> discoveredNodes)? onWindowComplete;

  /// Start tracking discovery responses
  ///
  /// @param tag - this sweep's own 4-byte tag
  /// @param sentAt - when the discovery command was submitted to the radio;
  ///   a reply carrying [tag] gets its time after this as
  ///   [DiscoveredNode.discoveryReplyAfter]. Replies to any other tag are
  ///   still accepted, without a reply time.
  /// @param windowDuration - How long to listen (default 7 seconds)
  void startTracking({
    required Uint8List tag,
    DateTime? sentAt,
    Duration windowDuration = const Duration(seconds: 7),
  }) {
    debugLog('[DISC] Starting discovery tracking');
    debugLog(
        '[DISC] Tag: ${tag.map((b) => b.toRadixString(16).padLeft(2, '0')).join('')}');

    isListening = true;
    startTime = DateTime.now();
    nodes.clear();
    _ownTag = Uint8List.fromList(tag);
    _sentAt = sentAt;

    // Start window timer
    _windowTimer?.cancel();
    _windowTimer = Timer(windowDuration, _endWindow);

    debugLog(
        '[DISC] Discovery tracking window started (${windowDuration.inSeconds}s)');
  }

  /// Stop tracking and return collected nodes
  List<DiscoveredNode> stopTracking() {
    debugLog(
        '[DISC] Stopping discovery tracking (discovered ${nodes.length} nodes)');

    final result = nodes.values.toList();

    isListening = false;
    _windowTimer?.cancel();
    _windowTimer = null;

    // Log final results
    if (nodes.isNotEmpty) {
      for (final entry in nodes.entries) {
        debugLog('[DISC] Final: ${entry.value.repeaterId} -> ${entry.value.nodeTypeName}, '
            'localSnr=${entry.value.localSnr}, remoteSnr=${entry.value.remoteSnr}');
      }
    }

    return result;
  }

  /// Handle discovery window completion
  void _endWindow() {
    debugLog('[DISC] Discovery window ended');

    final result = stopTracking();
    onWindowComplete?.call(result);
  }

  /// Handle incoming packet, check if it's a discovery response
  /// Returns true if packet was a valid discovery response
  ///
  /// Discovery response format (0x8E PUSH_CODE_CONTROL_DATA):
  /// Byte 0: Status/padding byte (skip)
  /// Byte 1: Flags (upper 4 bits = 0x9 DISCOVER_RESP, lower 4 bits = node type)
  /// Byte 2: Remote SNR (signed byte, divide by 4 for dB)
  /// Bytes 3-6: Tag (4 bytes)
  /// Bytes 7-38: Public key (32 bytes)
  bool handlePacket(Uint8List rawBytes, double localSnr, int localRssi) {
    if (!isListening) return false;

    try {
      // Minimum packet length: 1 (status) + 1 (flags) + 1 (remoteSnr) + 4 (tag) + 32 (pubkey) = 39 bytes
      if (rawBytes.length < 39) {
        debugLog('[DISC] Packet too short: ${rawBytes.length} bytes (need 39)');
        return false;
      }

      // Skip first byte (status/padding), flags are at byte 1
      final flags = rawBytes[1];
      final upperNibble = flags & 0xF0;
      final lowerNibble = flags & 0x0F;

      // Check if this is a discovery response (upper nibble = 0x90)
      if (upperNibble != DiscoveryConstants.discoverRespFlag) {
        debugLog(
            '[DISC] Not a discovery response: flags=0x${flags.toRadixString(16).padLeft(2, '0')}');
        return false;
      }

      // Check node type (lower nibble must be REPEATER=0x01 or ROOM=0x02)
      if (lowerNibble != DiscoveryConstants.nodeTypeRepeater &&
          lowerNibble != DiscoveryConstants.nodeTypeRoom) {
        debugLog(
            '[DISC] Ignoring node type: 0x${lowerNibble.toRadixString(16)}');
        return false;
      }

      // Extract remote SNR (signed byte at offset 2, divide by 4 for dB)
      final remoteSnrRaw = rawBytes[2].toSigned(8);
      final remoteSnr = remoteSnrRaw / 4.0;

      // Any tag is accepted during the window (another phone's discovery
      // included); only this sweep's own tag gets a reply time.
      final sentAt = _sentAt;
      final ownTag = _ownTag;
      Duration? replyAfter;
      if (sentAt != null &&
          ownTag != null &&
          ownTag.length == 4 &&
          rawBytes[3] == ownTag[0] &&
          rawBytes[4] == ownTag[1] &&
          rawBytes[5] == ownTag[2] &&
          rawBytes[6] == ownTag[3]) {
        replyAfter = clock.now().difference(sentAt);
      }

      // Extract public key (bytes 7-38)
      final pubkey = rawBytes.sublist(7, 39);
      final pubkeyHex = pubkey
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join('')
          .toUpperCase();

      final repeaterId = pubkeyHex.substring(0, ServerConfig.isAlpha ? 6 : hopBytes * 2);
      final identity = ServerConfig.isAlpha ? pubkeyHex : repeaterId;

      // Regional CARpeaters (the shared list), matched on the full key.
      if (isRegionalCarpeaterKey != null &&
          isRegionalCarpeaterKey!(pubkeyHex)) {
        debugLog(
            '[DISC] ❌ DROPPED: ${pubkeyHex.substring(0, 8)} is a regional CARpeater');
        return false;
      }

      // Check if this repeater should be ignored (user carpeater filter)
      if (shouldIgnoreRepeater != null && shouldIgnoreRepeater!(identity)) {
        debugLog(
            '[DISC] Ignoring repeater $repeaterId (user carpeater filter)');
        return false;
      }

      // Check RSSI (carpeater failsafe)
      if (disableRssiFilter) {
        debugLog(
            '[DISC] RSSI filter disabled by user, skipping carpeater check');
      } else if (PacketValidator.isCarpeater(localRssi)) {
        debugLog(
            '[DISC] ❌ DROPPED: RSSI too strong ($localRssi ≥ ${PacketValidator.maxRssiThreshold}) '
            '- possible carpeater, repeater=$repeaterId');
        onCarpeaterDrop?.call(repeaterId, 'RSSI too strong ($localRssi dBm)');
        return false;
      }

      final nodeType = lowerNibble == DiscoveryConstants.nodeTypeRepeater
          ? 'REPEATER'
          : 'ROOM';

      debugLog('[DISC] Received response from $repeaterId ($nodeType): '
          'localSnr=${localSnr.toStringAsFixed(2)}, remoteSnr=${remoteSnr.toStringAsFixed(2)}, '
          'localRssi=$localRssi');

      // Check if we already have this node
      bool isNew = false;
      if (nodes.containsKey(identity)) {
        final existing = nodes[identity]!;
        // Keep the best (highest) local SNR
        if (localSnr > existing.localSnr) {
          debugLog('[DISC] Updating $repeaterId with better localSnr: '
              '${existing.localSnr.toStringAsFixed(2)} -> ${localSnr.toStringAsFixed(2)}');
          nodes[identity] = DiscoveredNode(
            repeaterId: repeaterId,
            nodeType: lowerNibble,
            localSnr: localSnr,
            localRssi: localRssi,
            remoteSnr: remoteSnr,
            pubkeyFull: pubkeyHex,
            // Short ids can collide: a reply time only carries over within
            // the same full key.
            discoveryReplyAfter: replyAfter ??
                (existing.pubkeyFull == pubkeyHex
                    ? existing.discoveryReplyAfter
                    : null),
          );
        } else if (existing.discoveryReplyAfter == null &&
            replyAfter != null &&
            existing.pubkeyFull == pubkeyHex) {
          nodes[identity] = existing.withReplyAfter(replyAfter);
        }
      } else {
        // New node
        isNew = true;
        debugLog('[DISC] Adding new node: $repeaterId ($nodeType)');
        nodes[identity] = DiscoveredNode(
          repeaterId: repeaterId,
          nodeType: lowerNibble,
          localSnr: localSnr,
          localRssi: localRssi,
          remoteSnr: remoteSnr,
          pubkeyFull: pubkeyHex,
          discoveryReplyAfter: replyAfter,
        );
      }

      // Notify callback
      onNodeDiscovered?.call(nodes[identity]!, isNew);

      return true;
    } catch (e, stackTrace) {
      debugError('[DISC] Error processing discovery response: $e');
      debugError('[DISC] Stack trace: $stackTrace');
      return false;
    }
  }

  /// Dispose of resources
  void dispose() {
    stopTracking();
  }
}

/// Discovered node data
class DiscoveredNode {
  final String
      repeaterId; // First N hex chars of pubkey based on hopBytes (e.g., "4E", "4E7A", "4E7A3B")
  final int nodeType; // 0x01 = REPEATER, 0x02 = ROOM
  final double localSnr; // SNR as seen by local device (dB)
  final int localRssi; // RSSI as seen by local device (dBm)
  final double remoteSnr; // SNR as seen by remote node (dB)
  final String
      pubkeyFull; // Full 32-byte public key as hex (sent to the API as public_key on the DISC item)

  /// How long after the discovery command was submitted this node's reply
  /// to it arrived. Null for a reply to another phone's discovery.
  final Duration? discoveryReplyAfter;

  DiscoveredNode({
    required this.repeaterId,
    required this.nodeType,
    required this.localSnr,
    required this.localRssi,
    required this.remoteSnr,
    required this.pubkeyFull,
    this.discoveryReplyAfter,
  });

  /// This node with [after] as its reply time.
  DiscoveredNode withReplyAfter(Duration after) => DiscoveredNode(
        repeaterId: repeaterId,
        nodeType: nodeType,
        localSnr: localSnr,
        localRssi: localRssi,
        remoteSnr: remoteSnr,
        pubkeyFull: pubkeyFull,
        discoveryReplyAfter: after,
      );

  /// Get node type as display string
  String get nodeTypeName =>
      nodeType == DiscoveryConstants.nodeTypeRepeater ? 'REPEATER' : 'ROOM';

  /// Get short display label: "(R)" for REPEATER, "(RM)" for ROOM
  String get nodeTypeLabel =>
      nodeType == DiscoveryConstants.nodeTypeRepeater ? '(R)' : '(RM)';
}
