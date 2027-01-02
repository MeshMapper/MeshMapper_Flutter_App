import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'packet_metadata.dart';

/// One drive's bounded cache of signed payloads. The server verifies them.
/// Capture happens synchronously before the TX and RX handlers can yield.
class AdvertCollector {
  static const maxRemembered = 512;
  static const maxPerMinute = 50;
  // The upload cache evicts old paths. Keep only a digest for the longer
  // drive-wide count, so a direct upgrade or an evicted replay cannot add one.
  final _heard = <String>{};
  int get heard => _heard.length;
  final _recent = Queue<Duration>();
  final Duration Function() _elapsed;
  final _direct = <String, bool>{};

  AdvertCollector({Duration Function()? elapsed})
      : _elapsed = elapsed ?? _monotonicClock();

  static Duration Function() _monotonicClock() {
    final stopwatch = Stopwatch()..start();
    return () => stopwatch.elapsed;
  }

  void reset() {
    _heard.clear();
    _direct.clear();
    _recent.clear();
  }

  /// Return the packet as received, including the transport codes and path.
  /// A relayed observation may be upgraded once by a zero-hop reception.
  String? collect(PacketMetadata packet,
      {required bool Function(String) isCarpeater, bool canQueue = true}) {
    // Flood, scoped flood, or direct. Transport-direct (0x13) can be a
    // replayed contact share. A direct path is a remaining route.
    if (packet.header != 0x11 &&
        packet.header != 0x10 &&
        !(packet.header == 0x12 && packet.pathLenRaw == 0)) {
      return null;
    }
    if (packet.pathHashSize > 3 || packet.pathBytes.length > 64) return null;

    // Public key, timestamp, signature, then 1..32 bytes of app data.
    final payload = packet.encryptedPayload;
    if (payload.length < 101 || payload.length > 132) return null;
    final flags = payload[100];
    if ((flags & 0x8f) != 0x82) return null;
    final nameStart = 101 +
        ((flags & 0x10) != 0 ? 8 : 0) +
        ((flags & 0x20) != 0 ? 2 : 0) +
        ((flags & 0x40) != 0 ? 2 : 0);
    if (payload.length <= nameStart) return null;
    try {
      final name = utf8.decode(payload.sublist(nameStart));
      if (name.replaceAll('\x00', '').trim().isEmpty) return null;
    } on FormatException {
      return null;
    }

    final key = _hex(payload);
    if (isCarpeater(key.substring(0, 64))) return null;
    final direct = packet.pathHashCount == 0;
    final previous = _direct[key];
    if (previous != null && (previous || !direct)) return null;
    // A full upload queue does not undo a reception. Leave a later copy
    // eligible for upload once there is room.
    _heard.add(sha256.convert(payload).toString());
    if (!canQueue) return null;
    final now = _elapsed();
    while (_recent.isNotEmpty &&
        now - _recent.first >= const Duration(minutes: 1)) {
      _recent.removeFirst();
    }
    if (_recent.length >= maxPerMinute) return null;
    _recent.add(now);
    _direct[key] = direct;
    if (_direct.length > maxRemembered) _direct.remove(_direct.keys.first);
    return _hex(packet.raw);
  }

  static String _hex(Uint8List bytes) => bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join()
      .toUpperCase();
}
