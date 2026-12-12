import 'dart:convert';
import 'dart:typed_data';

/// Builds advert packets the way MeshCore's `AdvertDataBuilder` and
/// `Mesh::createAdvert` lay them out, for the advert decoder and collector
/// tests. The signature is filler: the app never verifies it.

/// A 32-byte public key whose every byte is [fill] except the first, [lead].
Uint8List testKey(int lead, [int fill = 0x11]) =>
    Uint8List.fromList([lead, ...List.filled(31, fill)]);

/// App data: `[flags][lat,lon][feat1][feat2][name]`.
Uint8List advertAppData({
  int type = 2,
  double? lat,
  double? lon,
  int? feat1,
  int? feat2,
  String? name,
}) {
  final out = BytesBuilder();
  var flags = type & 0x0F;
  final body = BytesBuilder();
  if (lat != null && lon != null) {
    flags |= 0x10;
    final b = ByteData(8)
      ..setInt32(0, (lat * 1e6).round(), Endian.little)
      ..setInt32(4, (lon * 1e6).round(), Endian.little);
    body.add(b.buffer.asUint8List());
  }
  for (final (mask, feat) in [(0x20, feat1), (0x40, feat2)]) {
    if (feat == null) continue;
    flags |= mask;
    body.add([feat & 0xFF, (feat >> 8) & 0xFF]);
  }
  if (name != null) {
    flags |= 0x80;
    body.add(utf8.encode(name));
  }
  out
    ..addByte(flags)
    ..add(body.toBytes());
  return out.toBytes();
}

/// An advert payload: `[32 key][4 timestamp][64 signature][app data]`.
Uint8List advertPayload({
  required Uint8List key,
  int timestamp = 1765500000,
  required Uint8List appData,
}) {
  final ts = ByteData(4)..setUint32(0, timestamp, Endian.little);
  return Uint8List.fromList([
    ...key,
    ...ts.buffer.asUint8List(),
    ...List.filled(64, 0xEE),
    ...appData,
  ]);
}

/// A whole packet: header, path length byte, path, payload. [route] is 1
/// for flood and 2 for direct; [hops] are 1-byte hop IDs.
Uint8List advertPacket({
  int route = 1,
  List<int> hops = const [],
  required Uint8List payload,
}) =>
    Uint8List.fromList([
      (0x04 << 2) | route,
      hops.length,
      ...hops,
      ...payload,
    ]);
