import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/fix_altitude.dart';
import 'package:mesh_mapper/services/meshcore/advert_collector.dart';
import 'package:mesh_mapper/services/meshcore/packet_metadata.dart';
import 'package:mesh_mapper/services/meshcore/packet_validator.dart';
import 'package:mesh_mapper/services/meshcore/rx_logger.dart';
import 'package:mesh_mapper/services/meshcore/tx_tracker.dart';
import 'package:mesh_mapper/services/meshcore/unified_rx_handler.dart';

import 'advert_test_support.dart';

/// A wardriver beside a repeater no observer can hear picks up its advert.
/// The collector reports each repeater or room server advert once, with how
/// it arrived, and leaves everything else alone.
void main() {
  late List<AdvertObservation> heard;
  late bool enabled;
  late bool hasFix;

  AdvertCollector collector({
    bool Function(String)? isCarpeaterKey,
    bool Function(String)? isCarpeaterHop,
  }) =>
      AdvertCollector(
        isEnabled: () => enabled,
        getGpsLocation: () => hasFix
            ? (lat: 39.40, lon: -76.60, altitude: const FixAltitude.unknown())
            : null,
        onAdvert: heard.add,
        isCarpeaterKey: isCarpeaterKey,
        isCarpeaterHop: isCarpeaterHop,
        now: () => DateTime.fromMillisecondsSinceEpoch(1765500200000),
      );

  setUp(() {
    heard = [];
    enabled = true;
    hasFix = true;
  });

  PacketMetadata meta(Uint8List raw, {double snr = 9.5, int rssi = -92}) =>
      PacketMetadata.fromRawPacket(raw: raw, snr: snr, rssi: rssi);

  Uint8List repeaterPayload({int lead = 0x97, int timestamp = 1765500000}) =>
      advertPayload(
        key: testKey(lead),
        timestamp: timestamp,
        appData: advertAppData(lat: 39.4015, lon: -76.6019, name: 'Osler'),
      );

  test('a zero-hop advert is reported as heard directly, packet included', () {
    final raw = advertPacket(route: 2, payload: repeaterPayload());

    expect(collector().handlePacket(meta(raw)), isTrue);

    final o = heard.single;
    expect(o.hopCount, 0);
    expect(o.heardVia, isNull);
    expect(o.snr, 9.5);
    expect(o.rssi, -92);
    expect(o.packet, raw);
    expect(o.toWireFields(), {
      'packet': raw
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join()
          .toUpperCase(),
      'public_key': '97${'11' * 31}',
      'advert_timestamp': 1765500000,
      'node_type': 'REPEATER',
      'name': 'Osler',
      'advert_lat': closeTo(39.4015, 1e-6),
      'advert_lon': closeTo(-76.6019, 1e-6),
      'hops': 0,
      'snr': 9.5,
      'rssi': -92,
    });
  });

  test('a flooded advert names the last hop as who was heard', () {
    final raw =
        advertPacket(route: 1, hops: [0x4E, 0x77], payload: repeaterPayload());

    collector().handlePacket(meta(raw));

    expect(heard.single.hopCount, 2);
    expect(heard.single.heardVia, '77');
  });

  test('the same advert is reported once, a newer one again', () {
    final c = collector();
    final direct = advertPacket(route: 1, payload: repeaterPayload());
    final relayed =
        advertPacket(route: 1, hops: [0x4E], payload: repeaterPayload());
    final newer =
        advertPacket(route: 1, payload: repeaterPayload(timestamp: 1765503600));

    expect(c.handlePacket(meta(direct)), isTrue);
    expect(c.handlePacket(meta(relayed)), isFalse);
    expect(c.handlePacket(meta(newer)), isTrue);
    expect(heard.map((o) => o.hopCount), [0, 0]);
  });

  test('companion and sensor adverts are never reported', () {
    final c = collector();
    for (final type in [0, 1, 4]) {
      final payload = advertPayload(
          key: testKey(0x40 + type),
          appData: advertAppData(type: type, lat: 39.4, lon: -76.6, name: 'P'));
      expect(c.handlePacket(meta(advertPacket(payload: payload))), isFalse);
    }
    expect(heard, isEmpty);
  });

  test('a room server advert is reported', () {
    final payload = advertPayload(
        key: testKey(0x33), appData: advertAppData(type: 3, name: 'Room'));

    collector().handlePacket(meta(advertPacket(payload: payload)));

    expect(heard.single.toWireFields()['node_type'], 'ROOM');
    expect(heard.single.toWireFields().containsKey('advert_lat'), isFalse);
  });

  test('a direct-routed advert that still has a path is ignored', () {
    final raw =
        advertPacket(route: 2, hops: [0x4E], payload: repeaterPayload());

    expect(collector().handlePacket(meta(raw)), isFalse);
    expect(heard, isEmpty);
  });

  test('nothing is reported while collection is off', () {
    enabled = false;

    expect(
        collector()
            .handlePacket(meta(advertPacket(payload: repeaterPayload()))),
        isFalse);
    expect(heard, isEmpty);
  });

  test('an advert heard with no fix is not lost: a later copy still counts',
      () {
    final c = collector();
    final raw = advertPacket(payload: repeaterPayload());

    hasFix = false;
    expect(c.handlePacket(meta(raw)), isFalse);
    hasFix = true;
    expect(c.handlePacket(meta(raw)), isTrue);
  });

  test("a CARpeater's own advert is never reported", () {
    final c = collector(isCarpeaterKey: (key) => key.startsWith('97'));

    expect(c.handlePacket(meta(advertPacket(payload: repeaterPayload()))),
        isFalse);
    expect(heard, isEmpty);
  });

  test('an advert delivered by a CARpeater keeps its contents, not the signal',
      () {
    final c = collector(isCarpeaterHop: (hop) => hop == '77');
    final raw =
        advertPacket(route: 1, hops: [0x4E, 0x77], payload: repeaterPayload());

    c.handlePacket(meta(raw));

    final fields = heard.single.toWireFields();
    expect(fields['hops'], 2);
    expect(fields.containsKey('heard_via'), isFalse);
    expect(fields['snr'], isNull);
    expect(fields['rssi'], isNull);
    expect(fields['name'], 'Osler');
  });

  test('a truncated advert and a non-advert packet are ignored', () {
    final c = collector();
    final short =
        advertPacket(payload: Uint8List.sublistView(repeaterPayload(), 0, 90));
    // Header 0x15: flood GRP_TXT.
    final groupText = Uint8List.fromList([0x15, 0x00, 1, 2, 3, 4]);

    expect(c.handlePacket(meta(short)), isFalse);
    expect(c.handlePacket(meta(groupText)), isFalse);
    expect(heard, isEmpty);
  });

  group('through the unified RX handler', () {
    late RxLogger logger;
    late UnifiedRxHandler handler;

    setUp(() {
      logger = RxLogger(
        onRxEntry: (_) async {},
        getGpsLocation: () =>
            (lat: 39.40, lon: -76.60, altitude: const FixAltitude.unknown()),
      );
      handler = UnifiedRxHandler(
        txTracker: TxTracker(),
        rxLogger: logger,
        validator: PacketValidator(allowedChannels: const {}),
      )..advertCollector = collector();
    });

    test('a zero-hop advert, which the RX logger drops, is collected',
        () async {
      logger.startWardriving();

      await handler.handlePacket(
          advertPacket(route: 2, payload: repeaterPayload()), 9.5, -92);

      expect(heard.single.hopCount, 0);
    });

    test('nothing is collected outside a wardriving session', () async {
      await handler.handlePacket(
          advertPacket(route: 2, payload: repeaterPayload()), 9.5, -92);

      expect(heard, isEmpty);
    });
  });
}
