import 'dart:collection';
import 'dart:typed_data';

import '../../utils/debug_logger_io.dart';
import '../fix_altitude.dart';
import 'advert_decoder.dart';
import 'packet_metadata.dart';
import 'protocol_constants.dart';

/// One repeater or room server advert heard while wardriving, with where the
/// phone was and how the packet arrived.
class AdvertObservation {
  /// The advert's contents as the bytes claim them (unverified).
  final DecodedAdvert advert;

  /// The whole packet as heard on air (header, path, payload), so the
  /// receiver can verify the signature itself.
  final Uint8List packet;

  /// Signal of the transmission the phone heard: the advertising node itself
  /// when [hopCount] is 0, otherwise the repeater named by [heardVia]. Null
  /// when the packet was delivered by a CARpeater, whose signal says nothing
  /// about this position.
  final double? snr;
  final int? rssi;

  /// How many repeaters the advert passed through before the phone heard
  /// it. 0 means the phone heard the advertising node directly.
  final int hopCount;

  /// The last hop's ID (upper-case hex), the repeater the phone actually
  /// heard. Null when [hopCount] is 0, and when that hop was a CARpeater.
  final String? heardVia;

  final double lat;
  final double lon;
  final FixAltitude altitude;

  /// The phone's clock when the packet was heard.
  final DateTime heardAt;

  const AdvertObservation({
    required this.advert,
    required this.packet,
    required this.snr,
    required this.rssi,
    required this.hopCount,
    required this.heardVia,
    required this.lat,
    required this.lon,
    required this.altitude,
    required this.heardAt,
  });

  /// The advert-specific fields of an `ADVERT` API item. The decoded fields
  /// are a convenience copy of what `packet` says; `packet` is the evidence.
  Map<String, dynamic> toWireFields() {
    final a = advert;
    return {
      'packet': bytesToUpperHex(packet),
      'public_key': a.publicKeyHex,
      'advert_timestamp': a.timestamp,
      'node_type': AdvertNodeType.wireName(a.nodeType),
      if (a.name != null) 'name': a.name,
      if (a.latitude != null && a.longitude != null) ...{
        'advert_lat': a.latitude,
        'advert_lon': a.longitude,
      },
      'hops': hopCount,
      if (heardVia != null) 'heard_via': heardVia,
      'snr': snr,
      'rssi': rssi,
    };
  }
}

/// Picks repeater and room server adverts out of the packets the radio
/// hears, so a wardriver passing a repeater no observer can hear still
/// reports who it is and where it says it is.
///
/// It only collects: an advert is signed by the node that sent it, so the
/// packet is handed on whole and the server decides what it proves. Each
/// advert (public key plus its own timestamp) is reported once, the first
/// copy heard, which for a nearby node is the direct one.
class AdvertCollector {
  /// How many adverts are remembered for de-duplication.
  static const int maxRemembered = 512;

  /// Whether collection is on right now (see the provider's gate).
  final bool Function() isEnabled;

  final ({double lat, double lon, FixAltitude altitude})? Function()
      getGpsLocation;

  /// Called once per new advert.
  final void Function(AdvertObservation observation) onAdvert;

  /// True when a full public key (64 upper-case hex) is a CARpeater, the
  /// user's own or one on the region's list. Its advert is never reported:
  /// it rides in a car, so its position is not a place.
  final bool Function(String publicKeyHex)? isCarpeaterKey;

  /// True when a path hop is a CARpeater. The advert is still reported, but
  /// without the signal or the hop.
  final bool Function(String hopHex)? isCarpeaterHop;

  final DateTime Function() _now;

  final LinkedHashSet<String> _seen = LinkedHashSet<String>();

  AdvertCollector({
    required this.isEnabled,
    required this.getGpsLocation,
    required this.onAdvert,
    this.isCarpeaterKey,
    this.isCarpeaterHop,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// Offer one received packet. Returns true when it was reported.
  bool handlePacket(PacketMetadata metadata) {
    if (!metadata.isAdvert || !isEnabled()) return false;

    // A direct-routed packet's path is the route it still has to travel,
    // not the hops it came through, so only a zero-hop one says who was
    // heard. Flood paths are the hops already travelled.
    final isDirect = metadata.routeType == RouteType.direct ||
        metadata.routeType == RouteType.reserved2;
    if (isDirect && metadata.pathHashCount > 0) {
      debugLog('[RX] Advert ignored: direct-routed with a path');
      return false;
    }

    final advert = decodeAdvertPayload(metadata.encryptedPayload);
    if (advert == null) {
      debugLog('[RX] Advert ignored: payload too short');
      return false;
    }
    if (AdvertNodeType.wireName(advert.nodeType) == null) {
      // Companions and sensors are people and things, not infrastructure.
      return false;
    }

    final keyHex = advert.publicKeyHex;
    if (isCarpeaterKey?.call(keyHex) ?? false) {
      debugLog('[RX] Advert ignored: ${keyHex.substring(0, 8)} is a CARpeater');
      return false;
    }

    final dedupeKey = '$keyHex:${advert.timestamp}';
    if (_seen.contains(dedupeKey)) return false;

    // Checked before the advert is remembered, so a copy heard once the fix
    // is back still counts.
    final gps = getGpsLocation();
    if (gps == null) {
      debugLog('[RX] Advert not collected: no GPS fix');
      return false;
    }

    _seen.add(dedupeKey);
    if (_seen.length > maxRemembered) _seen.remove(_seen.first);

    final hopCount = metadata.pathHashCount;
    String? heardVia = metadata.lastHopHex;
    double? snr = metadata.snr;
    int? rssi = metadata.rssi;
    if (heardVia != null && (isCarpeaterHop?.call(heardVia) ?? false)) {
      heardVia = null;
      snr = null;
      rssi = null;
    }

    debugLog('[RX] Advert collected: ${keyHex.substring(0, 8)} '
        '"${advert.name ?? ''}" hops=$hopCount '
        'via=${heardVia ?? (hopCount == 0 ? 'direct' : 'CARpeater')} '
        'snr=${snr ?? 'null'}');

    onAdvert(AdvertObservation(
      advert: advert,
      packet: metadata.raw,
      snr: snr,
      rssi: rssi,
      hopCount: hopCount,
      heardVia: heardVia,
      lat: gps.lat,
      lon: gps.lon,
      altitude: gps.altitude,
      heardAt: _now(),
    ));
    return true;
  }
}
