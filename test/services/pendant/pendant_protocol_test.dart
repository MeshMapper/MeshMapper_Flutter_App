import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/external_surfaces/external_surface_color.dart';
import 'package:mesh_mapper/services/external_surfaces/geo/external_surface_geo_models.dart';
import 'package:mesh_mapper/services/pendant/pendant_protocol.dart';

void main() {
  group('PendantWire.chunk', () {
    test('single chunk carries FIRST and LAST', () {
      final c = PendantWire.chunk(Uint8List.fromList([1, 2, 3]), 20, 5);
      expect(c, hasLength(1));
      expect(c[0][0], PendantWire.chunkFirst | PendantWire.chunkLast | 5);
      expect(c[0].sublist(1), [1, 2, 3]);
    });

    test('splits and reassembles, seq wraps at 64', () {
      final msg = Uint8List.fromList(List.generate(100, (i) => i));
      final c = PendantWire.chunk(msg, 11, 62);
      expect(c, hasLength(10));
      expect(c.first[0] & PendantWire.chunkFirst, isNonZero);
      expect(c.last[0] & PendantWire.chunkLast, isNonZero);
      expect(c[2][0] & 0x3F, 0); // 62, 63, 0
      final joined = c.expand((x) => x.sublist(1)).toList();
      expect(joined, msg);
    });
  });

  test('status encodes header, position and strings', () {
    final bytes = PendantEncoder.status(PendantStatus(
      companionConnected: true,
      sessionActive: false,
      phaseIndex: 3,
      phaseTitle: 'Sending',
      mode: 'Active',
      zone: 'YOW',
      txCount: 7,
      rxCount: 2,
      discCount: 0,
      queueSize: 1,
      heard: const [],
      pingColor: const ExternalSurfaceColor(1, 0, 0),
      you: ExternalSurfacePosition(
          lat: 45.5, lon: -75.25, headingDeg: 90, fixedAt: DateTime(2026)),
    ));
    final d = ByteData.sublistView(bytes);
    expect(bytes[0], PendantWire.msgStatus);
    expect(bytes[1], PendantWire.version);
    expect(bytes[2], 0x01 | 0x04 | 0x08 | 0x10);
    expect(bytes[3], 3);
    expect(bytes.sublist(4, 7), [255, 0, 0]);
    expect(d.getUint16(15, Endian.little), 7); // tx
    expect(d.getInt32(23, Endian.little), 455000000);
    expect(d.getInt32(27, Endian.little), -752500000);
    expect(d.getUint16(31, Endian.little), 900);
    expect(bytes[35], 6); // "Active"
  });

  test('coverage writes palette then cells', () {
    final bytes = PendantEncoder.coverage(
      List.filled(6, 0xFF112233),
      const [
        PendantCell(
            lat0: 45, lon0: -75, latStep: 0.0027, lonStep: 0.00384, st: 1)
      ],
    );
    final d = ByteData.sublistView(bytes);
    expect(bytes[0], PendantWire.msgCoverage);
    expect(bytes.sublist(1, 4), [0x11, 0x22, 0x33]);
    expect(d.getUint16(19, Endian.little), 1);
    expect(d.getUint16(29, Endian.little), 2700);
    expect(d.getUint16(31, Endian.little), 3840);
    expect(bytes[33], 1);
    expect(bytes.length, 34);
  });
}
