import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/meshcore/advert_decoder.dart';

import 'advert_test_support.dart';

/// The advert payload layout, against MeshCore's `AdvertDataParser`:
/// `[32 key][4 timestamp][64 signature][flags][lat,lon][feat1][feat2][name]`.
void main() {
  final key = testKey(0x97);

  test('a repeater advert with position and name decodes in full', () {
    final appData =
        advertAppData(type: 2, lat: 39.4015, lon: -76.6019, name: 'Osler');
    final advert = decodeAdvertPayload(
        advertPayload(key: key, timestamp: 1765500123, appData: appData))!;

    expect(advert.publicKeyHex, '97${'11' * 31}');
    expect(advert.timestamp, 1765500123);
    expect(advert.nodeType, AdvertNodeType.repeater);
    expect(advert.latitude, closeTo(39.4015, 1e-6));
    expect(advert.longitude, closeTo(-76.6019, 1e-6));
    expect(advert.name, 'Osler');
    expect(advert.signature, List.filled(64, 0xEE));
  });

  test('the signed message is key, little-endian timestamp, app data', () {
    final appData = advertAppData(type: 3, name: 'Room');
    final advert = decodeAdvertPayload(
        advertPayload(key: key, timestamp: 0x01020304, appData: appData))!;

    expect(advert.signedMessage, [...key, 0x04, 0x03, 0x02, 0x01, ...appData]);
  });

  test('the two feature words are skipped before the name', () {
    final appData = advertAppData(
        type: 2, lat: 1.5, lon: 2.5, feat1: 0xBEEF, feat2: 0xCAFE, name: 'N');
    final advert =
        decodeAdvertPayload(advertPayload(key: key, appData: appData))!;

    expect(advert.name, 'N');
    expect(advert.latitude, closeTo(1.5, 1e-6));
  });

  test('no position flag, a 0,0 position and an impossible one are all null',
      () {
    DecodedAdvert decode(Uint8List appData) =>
        decodeAdvertPayload(advertPayload(key: key, appData: appData))!;

    final none = decode(advertAppData(name: 'A'));
    final unset = decode(advertAppData(lat: 0, lon: 0, name: 'B'));
    final bad = decode(advertAppData(lat: 91, lon: 10, name: 'C'));

    for (final a in [none, unset, bad]) {
      expect(a.latitude, isNull);
      expect(a.longitude, isNull);
    }
    // The name after a discarded position is still read from the right place.
    expect(unset.name, 'B');
    expect(bad.name, 'C');
  });

  test('no name flag, or an empty name, is a null name', () {
    final noFlag = decodeAdvertPayload(
        advertPayload(key: key, appData: advertAppData(lat: 1, lon: 1)))!;
    final empty = decodeAdvertPayload(
        advertPayload(key: key, appData: advertAppData(name: '\x00\x00')))!;

    expect(noFlag.name, isNull);
    expect(empty.name, isNull);
  });

  test('a payload that ends before what its flags announce is refused', () {
    final full = advertPayload(
        key: key, appData: advertAppData(lat: 39.4, lon: -76.6, name: 'X'));

    // No app data at all (ends at the signature).
    expect(decodeAdvertPayload(Uint8List.sublistView(full, 0, 100)), isNull);
    // Flags say lat/lon, but only 3 of the 8 bytes arrived.
    expect(decodeAdvertPayload(Uint8List.sublistView(full, 0, 104)), isNull);
    expect(decodeAdvertPayload(Uint8List(0)), isNull);
  });

  test('app data past the firmware limit is not read', () {
    final appData = advertAppData(name: 'N' * 60);
    final advert =
        decodeAdvertPayload(advertPayload(key: key, appData: appData))!;

    expect(advert.appData.length, maxAdvertDataSize);
    expect(advert.name, 'N' * (maxAdvertDataSize - 1));
  });

  test('only repeaters and room servers have a wire name', () {
    expect(AdvertNodeType.wireName(AdvertNodeType.repeater), 'REPEATER');
    expect(AdvertNodeType.wireName(AdvertNodeType.room), 'ROOM');
    expect(AdvertNodeType.wireName(AdvertNodeType.chat), isNull);
    expect(AdvertNodeType.wireName(AdvertNodeType.sensor), isNull);
  });
}
