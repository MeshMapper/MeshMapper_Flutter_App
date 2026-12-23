import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/meshcore/crypto_service.dart';
import 'package:mesh_mapper/services/meshcore/mapping_datagram.dart';
import 'package:mesh_mapper/services/meshcore/packet_metadata.dart';
import 'package:mesh_mapper/services/meshcore/packet_validator.dart';
import 'package:mesh_mapper/services/meshcore/tx_tracker.dart';

void main() {
  final codec = MappingCodec.fixture;
  const timestamp = 1781179200;
  final yow = CryptoService.deriveScopeKey('YOW');
  final cases = [
    (
      'YVNPAr5OIw',
      null,
      1,
      '410119001a7ac4f267b014a8b33839fcf68a7e6e4db5d7ec3227cfb936eeb1ab47c1414bc25b63'
    ),
    (
      'YVNPAr5OIw:45.42000,-75.69000',
      yow,
      2,
      '4101182db20000401a241b482cadb1534b18cb570d7fcbe630cf9cf0ef92da6f34d7d4570b0c65efd935173979b1c68c5f712a3c4fc583217aabf0'
    ),
    (
      '2YVNPAr5OIw',
      yow,
      3,
      '4101186ed20000801a38ee0629af6b6e1ffdc6686972d73fb4a1583103d3495afab900c42eea4543b8cc87'
    ),
    (
      '2YVNPAr5OIw:-90.00000,-180.00000',
      null,
      1,
      '410119001af2373b67fcbc2f11f7019f6af2efd2091d147855da4784b66910db74507c0e97b1b64579c13fe41f0e2ecd43423c4e1d3153'
    ),
  ];

  test('server IDs select the radio format and exclude reserved ranges', () {
    for (final invalid in [null, '464', true, 464.0, -1, 255, 0xff00, 65536]) {
      expect(MappingCodec.fromServer(invalid), isNull);
    }
    final current = MappingCodec.fromServer(0x01d0)!;
    final next = MappingCodec.fromServer(0x0200)!;
    final group = current.encode(cases.first.$1, timestamp).group;
    expect(codec.accepts(group), true);
    expect(next.accepts(group), false);
    expect(current.accepts(next.encode(cases.first.$1, timestamp).group), false);
  });

  for (final (body, key, width, hex) in cases) {
    test('reference frame width $width, body length ${body.length}', () {
      final datagram = codec.encode(body, timestamp);
      final command = datagram.command(hopBytes: width, scopeKey: key);
      expect(
          command.map((b) => b.toRadixString(16).padLeft(2, '0')).join(), hex);
      expect(codec.accepts(datagram.group), true);
      expect(() => datagram.group[0] = 0, throwsUnsupportedError);
      for (final index in [0, 1, 2, 3, datagram.group.length - 1]) {
        final changed = Uint8List.fromList(datagram.group);
        changed[index] ^= 1;
        expect(codec.accepts(changed), false);
      }
    });
  }

  test('a valid group MAC does not bypass datagram validation', () {
    // Independently encrypted variants of the first reference payload.
    for (final hex in [
      // Different application ID
      '1a0a47733548c61b028a7570f73431d57d5b81ec3227cfb936eeb1ab47c1414bc25b63',
      // Length beyond plaintext
      '1a61d1eb4996ed0dbb9707eeeb5c9220ada95cec3227cfb936eeb1ab47c1414bc25b63',
      // Unknown version
      '1aed2cd07e7f2a90745bfefa9cbfd88b4a68eeec3227cfb936eeb1ab47c1414bc25b63',
      // Noncanonical tag
      '1ae47bf267b014a8b33839fcf68a7e6e4db5d7321fe430add765f6d639d14a6d6d3876',
      // Nonzero padding
      '1a6eb2f267b014a8b33839fcf68a7e6e4db5d7914311122e762413441941918dab0fab',
      // Extra zero block
      '1a08fcf267b014a8b33839fcf68a7e6e4db5d7ec3227cfb936eeb1ab47c1414bc25b636f72f0d4e941862665e2f641c40ff22a',
    ]) {
      final group = Uint8List.fromList([
        for (int i = 0; i < hex.length; i += 2)
          int.parse(hex.substring(i, i + 2), radix: 16)
      ]);
      expect(codec.accepts(group), false);
    }
  });

  test('only a complete compact tag and bounded suffix are accepted', () {
    expect(codec.accepts(codec.encode('2ABCDEFGHw', timestamp).group), true);
    for (final bad in [
      'MM:2YVNPAr5OIw',
      ' 2YVNPAr5OIw',
      '3YVNPAr5OIw',
      '2YVNPAr5OIx',
      '2YVNPAr5OIw:',
      '2YVNPAr5OIw:1,',
      '2YVNPAr5OIw:-90.00001,0',
      '2YVNPAr5OIw:0,180.1',
      '2YVNPAr5OIw:1,2\n',
      '2YVNPAr5OIw:1,2.12345678901',
      '2YVNPAr5OIw:1,2:junk'
    ]) {
      expect(() => codec.encode(bad, timestamp), throwsFormatException);
    }
  });

  test('passive and echo paths require a real hop and exact flood header',
      () async {
    const tag = '2YVNPAr5OIw';
    final payload = codec.encode(tag, timestamp).group;
    final tracker = TxTracker()..startTracking(payload: payload);
    addTearDown(tracker.dispose);
    MappingCodec? active = codec;
    final validator = PacketValidator(allowedChannels: {}, serverCodec: () => active);
    PacketMetadata packet(List<int> path, {Uint8List? group, double snr = 4}) =>
        PacketMetadata.fromRawPacket(
            raw: Uint8List.fromList([...path, ...group ?? payload]),
            snr: snr,
            rssi: -72);
    for (final header in [
      [0x19, 0],
      [0x59, 1, 10],
      [0x1a, 1, 10],
      [0x19, 0x96, ...List.filled(66, 1)],
      [0x19, 0xc1, 1, 2, 3, 4]
    ]) {
      final rejected = packet(header);
      expect((await validator.validate(rejected)).valid, false);
      expect(await tracker.handlePacket(rejected), TxEchoResult.notEcho);
    }
    final other =
        packet([0x19, 1, 10], group: codec.encode(tag, timestamp + 1).group);
    expect((await validator.validate(other)).valid, true);
    expect((await validator.validate(other)).plaintext, isNull);
    active = MappingCodec.fromServer(0x0234);
    expect((await validator.validate(other)).valid, false);
    final changed = packet([0x19, 1, 10], group: active!.encode(tag, timestamp).group);
    expect((await validator.validate(changed)).valid, true);
    active = null;
    expect((await validator.validate(changed)).valid, false);
    expect(await tracker.handlePacket(other), TxEchoResult.notEcho);
    final heard = packet([0x19, 1, 10]);
    expect(await tracker.handlePacket(heard), TxEchoResult.directEcho);
    await tracker.handlePacket(packet([0x19, 1, 10], snr: 9));
    expect(tracker.repeaters['0A']?.seenCount, 2);
    expect(tracker.repeaters['0A']?.snr, 9);
    expect(await tracker.handlePacket(packet([0x19, 2, 10, 11])),
        TxEchoResult.multiHopEcho);
    expect(tracker.multiHopRepeaters['0B']?.pathHops, ['0A', '0B']);
    tracker.stopTracking();
    expect(tracker.matches(heard), true);
    expect(await tracker.handlePacket(heard), TxEchoResult.notEcho);
  });
}
