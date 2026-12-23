import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:pointycastle/export.dart' show AESEngine, KeyParameter;

import '../server_config.dart';
import 'protocol_constants.dart';

/// An immutable, complete group payload shared by the raw send and echo tracker.
class MappingDatagram {
  MappingDatagram._(this.codec, Uint8List bytes)
      : group = bytes.asUnmodifiableView();

  final MappingCodec codec;
  final Uint8List group;

  Uint8List command({required int hopBytes, required Uint8List? scopeKey}) {
    RangeError.checkValueInInterval(hopBytes, 1, 3);
    final frame = BytesBuilder()..add([CommandCodes.sendRawPacket, 1]);
    if (scopeKey == null) {
      frame.addByte(0x19);
    } else {
      if (scopeKey.length != 16 || scopeKey.every((b) => b == 0)) {
        throw const FormatException('Invalid flood scope');
      }
      final digest =
          Hmac(sha256, scopeKey).convert([PayloadType.grpData, ...group]).bytes;
      final code = (digest[0] + digest[1] * 256).clamp(1, 0xfffe);
      frame.add([0x18, code & 255, code >> 8, 0, 0]);
    }
    frame.addByte((hopBytes - 1) << 6);
    frame.add(group);
    return frame.takeBytes();
  }
}

/// Public MeshCore group envelope. The group MAC is a framing check only.
/// Session attribution and coverage authorization happen on the server.
class MappingCodec {
  const MappingCodec._(this._id);
  final int _id;

  // Set only after allocation. A build flag cannot enable a development
  // ID in a release, profile build, or on the live server.
  static const int? _allocatedId = null;
  static MappingCodec? _production(int? id) =>
      id != null && id >= 0x0100 && id < 0xff00 ? MappingCodec._(id) : null;
  static final _assigned = _production(_allocatedId);
  static const _development = MappingCodec._(0xff4d);
  static MappingCodec? get active => kDebugMode &&
          const bool.fromEnvironment('MESHMAPPER_GRP_DATA_DEV') &&
          ServerConfig.isDev
      ? _development
      : _assigned;

  @visibleForTesting
  static MappingCodec get fixture {
    if (!kDebugMode) throw UnsupportedError('Debug fixtures only');
    return _development;
  }

  static final _key = Uint8List.fromList(sha256
      .convert(ascii.encode('MeshMapper/GRP_DATA/v1'))
      .bytes
      .sublist(0, 16));
  static final _hash = sha256.convert(_key).bytes.first;
  static List<int> _mac(Uint8List cipher) =>
      Hmac(sha256, [..._key, ...Uint8List(16)]).convert(cipher).bytes;

  // Ten characters are always legacy, including a leading 2. The canonical
  // final character fixes the four unused bits of the seven-byte payload.
  static final _body = RegExp(
      r'^(2?[A-Za-z0-9_-]{9}[AQgw])(?::(-?[0-9]{1,2}(?:\.[0-9]{1,10})?),(-?[0-9]{1,3}(?:\.[0-9]{1,10})?))?$');
  static bool _valid(String body) {
    final match = _body.firstMatch(body);
    if (match == null || match.end != body.length) return false;
    return match[2] == null ||
        double.parse(match[2]!).abs() <= 90 &&
            double.parse(match[3]!).abs() <= 180;
  }

  static Uint8List _crypt(Uint8List input, bool encrypt) {
    final aes = AESEngine()..init(encrypt, KeyParameter(_key));
    final output = Uint8List(input.length);
    for (var i = 0; i < input.length; i += 16) {
      aes.processBlock(input, i, output, i);
    }
    return output;
  }

  MappingDatagram encode(String body, int timestamp) {
    if (!_valid(body) || timestamp < 0 || timestamp > 0xffffffff) {
      throw const FormatException('Invalid mapping datagram');
    }
    final plain = Uint8List(((8 + body.length + 15) ~/ 16) * 16);
    ByteData.sublistView(plain)
      ..setUint16(0, _id, Endian.little)
      ..setUint8(2, 5 + body.length)
      ..setUint8(3, 1)
      ..setUint32(4, timestamp, Endian.little);
    plain.setAll(8, ascii.encode(body));
    final cipher = _crypt(plain, true);
    return MappingDatagram._(
        this, Uint8List.fromList([_hash, ..._mac(cipher).take(2), ...cipher]));
  }

  /// Only expose acceptance to passive RX. Never forward the decoded location.
  bool accepts(Uint8List group) {
    if ((group.length != 35 && group.length != 51 && group.length != 67) ||
        group[0] != _hash) {
      return false;
    }
    final cipher = Uint8List.sublistView(group, 3);
    final mac = _mac(cipher);
    if (((mac[0] ^ group[1]) | (mac[1] ^ group[2])) != 0) return false;
    final plain = _crypt(cipher, false);
    final end = 3 + plain[2];
    if (ByteData.sublistView(plain).getUint16(0, Endian.little) != _id ||
        plain[3] != 1 ||
        end < 18 ||
        end > plain.length ||
        plain.length - end >= 16 ||
        plain.skip(end).any((b) => b != 0)) {
      return false;
    }
    return _valid(String.fromCharCodes(plain, 8, end));
  }
}
