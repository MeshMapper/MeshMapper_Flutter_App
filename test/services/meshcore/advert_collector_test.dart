import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/meshcore/advert_collector.dart';
import 'package:mesh_mapper/services/meshcore/packet_metadata.dart';

Uint8List advertPayload(
    {int timestamp = 1, int type = 2, String name = 'Hill'}) {
  final ts = ByteData(4)..setUint32(0, timestamp, Endian.little);
  return Uint8List.fromList([
    0xAF,
    ...List.filled(31, 0x11),
    ...ts.buffer.asUint8List(),
    ...List.filled(64, 0xEE),
    0x80 | type,
    ...name.codeUnits,
  ]);
}

void main() {
  late AdvertCollector collector;
  setUp(() => collector = AdvertCollector());
  String? hear(List<int> prefix,
      {int type = 2, int timestamp = 1, bool car = false, bool canQueue = true, List<int>? payload}) {
    final data = payload ?? advertPayload(type: type, timestamp: timestamp);
    return collector.collect(
        PacketMetadata.fromRawPacket(
            raw: Uint8List.fromList([...prefix, ...data]), snr: 1, rssi: -80),
        canQueue: canQueue,
        isCarpeater: (key) => car && key.startsWith('AF'));
  }

  test('scoped multibyte relay, distinct route duplicate, then direct upgrade',
      () {
    expect(hear([0x10, 1, 2, 3, 4, 0x42, 5, 6, 7, 8]),
        startsWith('10010203044205060708AF'));
    expect(hear([0x11, 1, 9]), isNull);
    expect(hear([0x12, 0]), startsWith('1200AF'));
    expect(hear([0x11, 0]), isNull);
    expect(hear([0x11, 1, 9]), isNull);
    expect(collector.heard, 1);
    collector.reset();
    expect(collector.heard, 0);
    expect(hear([0x11, 0]), isNotNull);
  });

  test(
      'reject shares, direct routes with hops, non-repeaters and CARpeater origins',
      () {
    expect(hear([0x13, 1, 2, 3, 4, 0]), isNull);
    expect(hear([0x12, 1, 1]), isNull);
    expect(hear([0x12, 0x40]), isNull);
    expect(hear([0x11, 0xc0]), isNull);
    expect(hear([0x11, 0x61, ...List.filled(66, 1)]), isNull);
    expect(hear([0x11, 0], payload: advertPayload(name: '')), isNull);
    expect(hear([0x11, 0], payload: advertPayload(name: '   ')), isNull);
    expect(hear([0x11, 0], payload: List.filled(104, 2)), isNull);
    for (final type in [0, 1, 3, 4]) {
      expect(hear([0x11, 0], type: type), isNull);
    }
    expect(hear([0x11, 0], car: true), isNull);
    expect(hear([0x11, 0], payload: List.filled(100, 2)), isNull);
    expect(hear([0x11, 0], payload: List.filled(133, 2)), isNull);
    expect(hear([0x11, 0], payload: List.filled(101, 0x12)), isNull);
    expect(hear([0x11, 0]), isNotNull);
  });

  test('queue pause counts reception once and leaves retry eligible', () {
    expect(hear([0x11, 0], canQueue: false), isNull);
    expect(collector.heard, 1);
    expect(hear([0x11, 0]), isNotNull);
    expect(collector.heard, 1);
  });

  test('rate limit expires without poisoning the next reception', () {
    var now = Duration.zero;
    collector = AdvertCollector(elapsed: () => now);
    for (int i = 1; i <= AdvertCollector.maxPerMinute; i++) {
      expect(hear([0x11, 0], timestamp: i), isNotNull);
    }
    expect(hear([0x11, 0], timestamp: 99), isNull);
    expect(collector.heard, AdvertCollector.maxPerMinute + 1);
    now = const Duration(minutes: 1);
    expect(hear([0x11, 0], timestamp: 99), isNotNull);
  });

  test('signature changes and cache eviction allow another reception', () {
    int tick = 0;
    collector = AdvertCollector(elapsed: () => Duration(seconds: 2 * tick++));
    final data = advertPayload();
    data[40]++;
    expect(hear([0x11, 0], payload: data), isNotNull);
    expect(hear([0x11, 0]), isNotNull);
    for (int i = 2; i <= AdvertCollector.maxRemembered + 1; i++) {
      hear([0x11, 0], timestamp: i);
    }
    final count = collector.heard;
    expect(hear([0x11, 0]), isNotNull);
    expect(collector.heard, count);
  });
}
