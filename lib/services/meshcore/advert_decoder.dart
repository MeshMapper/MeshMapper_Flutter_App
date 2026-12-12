import 'dart:convert';
import 'dart:typed_data';

/// Node types a MeshCore advert can declare (the low nibble of the app-data
/// flags byte). Reference: `ADV_TYPE_*` in MeshCore's AdvertDataHelpers.h.
class AdvertNodeType {
  AdvertNodeType._();

  static const int none = 0;
  static const int chat = 1;
  static const int repeater = 2;
  static const int room = 3;
  static const int sensor = 4;

  /// The wire name the API uses for [type], matching the DISC item's
  /// `node_type`. Null for a type the app does not report.
  static String? wireName(int type) {
    switch (type) {
      case repeater:
        return 'REPEATER';
      case room:
        return 'ROOM';
      default:
        return null;
    }
  }
}

/// The contents of one advert payload.
///
/// Nothing here is verified: the app does not check the Ed25519 signature,
/// so every field is only what the bytes claim. Whoever acts on an advert
/// must verify [signature] over [signedMessage] with [publicKey] first.
class DecodedAdvert {
  /// The advertising node's 32-byte public key.
  final Uint8List publicKey;

  /// The node's own clock when it built the advert (Unix seconds). A radio
  /// whose clock was never set reports a time in mid-2024.
  final int timestamp;

  /// The 64-byte Ed25519 signature over [signedMessage].
  final Uint8List signature;

  /// The app data exactly as sent (flags byte first), at most 32 bytes.
  final Uint8List appData;

  /// One of [AdvertNodeType].
  final int nodeType;

  /// The advertised position in decimal degrees. Null when the advert
  /// carries none, carries exactly 0,0 (a position that was never set), or
  /// carries one outside the valid range.
  final double? latitude;
  final double? longitude;

  /// The advertised name, or null when the advert carries none.
  final String? name;

  const DecodedAdvert({
    required this.publicKey,
    required this.timestamp,
    required this.signature,
    required this.appData,
    required this.nodeType,
    required this.latitude,
    required this.longitude,
    required this.name,
  });

  /// [publicKey] as 64 upper-case hex characters.
  String get publicKeyHex => bytesToUpperHex(publicKey);

  /// The bytes the signature covers: public key, timestamp (little-endian)
  /// and app data. Reference: `PAYLOAD_TYPE_ADVERT` in MeshCore's Mesh.cpp.
  Uint8List get signedMessage {
    final out = BytesBuilder(copy: false)
      ..add(publicKey)
      ..add([
        timestamp & 0xFF,
        (timestamp >> 8) & 0xFF,
        (timestamp >> 16) & 0xFF,
        (timestamp >> 24) & 0xFF,
      ])
      ..add(appData);
    return out.toBytes();
  }
}

/// Upper-case hex of [bytes], no separators.
String bytesToUpperHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join().toUpperCase();

const int _pubKeySize = 32;
const int _timestampSize = 4;
const int _signatureSize = 64;
const int _appDataOffset = _pubKeySize + _timestampSize + _signatureSize;

/// The firmware signs and reads at most this much app data.
const int maxAdvertDataSize = 32;

const int _latLonMask = 0x10;
const int _feat1Mask = 0x20;
const int _feat2Mask = 0x40;
const int _nameMask = 0x80;

/// Decodes an advert packet's payload (the bytes after the header and path):
/// `[32 public key][4 timestamp][64 signature][app data]`, where app data is
/// `[1 flags][8 lat/lon if 0x10][2 if 0x20][2 if 0x40][name if 0x80]`.
///
/// Returns null when the payload ends before the fields its flags announce.
/// Reference: `AdvertDataParser` in MeshCore's AdvertDataHelpers.cpp.
DecodedAdvert? decodeAdvertPayload(Uint8List payload) {
  if (payload.length <= _appDataOffset) return null;

  final view = ByteData.sublistView(payload);
  final timestamp = view.getUint32(_pubKeySize, Endian.little);

  var appDataLen = payload.length - _appDataOffset;
  if (appDataLen > maxAdvertDataSize) appDataLen = maxAdvertDataSize;
  final appData = Uint8List.fromList(
      payload.sublist(_appDataOffset, _appDataOffset + appDataLen));
  final app = ByteData.sublistView(appData);

  final flags = appData[0];
  var i = 1;

  double? latitude;
  double? longitude;
  if ((flags & _latLonMask) != 0) {
    if (appDataLen < i + 8) return null;
    final latMicro = app.getInt32(i, Endian.little);
    final lonMicro = app.getInt32(i + 4, Endian.little);
    i += 8;
    final lat = latMicro / 1e6;
    final lon = lonMicro / 1e6;
    final unset = latMicro == 0 && lonMicro == 0;
    if (!unset && lat.abs() <= 90 && lon.abs() <= 180) {
      latitude = lat;
      longitude = lon;
    }
  }
  if ((flags & _feat1Mask) != 0) i += 2;
  if ((flags & _feat2Mask) != 0) i += 2;
  if (appDataLen < i) return null;

  String? name;
  if ((flags & _nameMask) != 0 && appDataLen > i) {
    final decoded = utf8
        .decode(appData.sublist(i), allowMalformed: true)
        .replaceAll(RegExp(r'\x00+$'), '')
        .trim();
    if (decoded.isNotEmpty) name = decoded;
  }

  return DecodedAdvert(
    publicKey: Uint8List.fromList(payload.sublist(0, _pubKeySize)),
    timestamp: timestamp,
    signature: Uint8List.fromList(
        payload.sublist(_pubKeySize + _timestampSize, _appDataOffset)),
    appData: appData,
    nodeType: flags & 0x0F,
    latitude: latitude,
    longitude: longitude,
    name: name,
  );
}
