import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../external_surfaces/external_surface_color.dart';
import '../external_surfaces/geo/external_surface_geo_models.dart';

/// Wire contract for the round ESP32-S3 pendant display.
///
/// The spec is `docs/PENDANT_DISPLAY.md`; the pendant firmware implements
/// the same messages. Change them together, and bump [version] for any
/// change an older pendant would misread.
class PendantWire {
  PendantWire._();

  static const int version = 1;

  static const String serviceUuid = '6d6d7064-0001-4d4d-8000-6d6573686d70';
  static const String rxCharUuid = '6d6d7064-0002-4d4d-8000-6d6573686d70';
  static const String txCharUuid = '6d6d7064-0003-4d4d-8000-6d6573686d70';
  static const String namePrefix = 'MM-Pendant';

  static const int msgStatus = 0x01;
  static const int msgPings = 0x02;
  static const int msgRepeaters = 0x03;
  static const int msgCoverage = 0x04;
  static const int msgHello = 0x05;

  static const int evtBattery = 0x81;
  static const int evtRefresh = 0x82;

  static const int maxPings = 60;
  static const int maxRepeaters = 20;
  static const int maxHeard = 4;
  static const int maxCells = 600;
  static const int maxMessageBytes = 16 * 1024;

  static const int chunkFirst = 0x80;
  static const int chunkLast = 0x40;

  /// Split [message] into BLE writes of at most [maxWrite] bytes each,
  /// each prefixed with the chunk header described in PROTOCOL.md.
  static List<Uint8List> chunk(Uint8List message, int maxWrite, int seqStart) {
    final payloadPerChunk = math.max(1, maxWrite - 1);
    final chunks = <Uint8List>[];
    var offset = 0;
    var seq = seqStart;
    do {
      final end = math.min(message.length, offset + payloadPerChunk);
      var header = seq & 0x3F;
      if (offset == 0) header |= chunkFirst;
      if (end >= message.length) header |= chunkLast;
      final out = Uint8List(1 + end - offset);
      out[0] = header;
      out.setRange(1, out.length, message, offset);
      chunks.add(out);
      offset = end;
      seq++;
    } while (offset < message.length);
    return chunks;
  }
}

/// Small little-endian byte builder.
class _W {
  final BytesBuilder _b = BytesBuilder(copy: false);

  void u8(int v) => _b.addByte(v & 0xFF);
  void u16(int v) {
    v = v.clamp(0, 0xFFFF);
    _b.add([v & 0xFF, (v >> 8) & 0xFF]);
  }

  void i16(int v) {
    v = v.clamp(-32768, 32767);
    final d = ByteData(2)..setInt16(0, v, Endian.little);
    _b.add(d.buffer.asUint8List());
  }

  void u32(int v) {
    v = v.clamp(0, 0xFFFFFFFF);
    final d = ByteData(4)..setUint32(0, v, Endian.little);
    _b.add(d.buffer.asUint8List());
  }

  void i32(int v) {
    final d = ByteData(4)..setInt32(0, v, Endian.little);
    _b.add(d.buffer.asUint8List());
  }

  void coord(double deg) => i32((deg * 1e7).round());

  void rgb(ExternalSurfaceColor? c) {
    if (c == null) {
      _b.add(const [0, 0, 0]);
      return;
    }
    _b.add([
      (c.r * 255).round().clamp(0, 255),
      (c.g * 255).round().clamp(0, 255),
      (c.b * 255).round().clamp(0, 255),
    ]);
  }

  void rgbInt(int argb) =>
      _b.add([(argb >> 16) & 0xFF, (argb >> 8) & 0xFF, argb & 0xFF]);

  void str(String? s) {
    var bytes = utf8.encode(s ?? '');
    if (bytes.length > 255) bytes = bytes.sublist(0, 255);
    u8(bytes.length);
    _b.add(bytes);
  }

  Uint8List take() => _b.takeBytes();
}

/// Everything the pendant's status bar needs.
class PendantStatus {
  const PendantStatus({
    required this.companionConnected,
    required this.sessionActive,
    required this.phaseIndex,
    required this.phaseTitle,
    required this.mode,
    required this.zone,
    required this.txCount,
    required this.rxCount,
    required this.discCount,
    required this.queueSize,
    required this.heard,
    this.pingColor,
    this.phaseRemainingMs = 0,
    this.phaseDurationMs = 0,
    this.you,
  });

  final bool companionConnected;
  final bool sessionActive;
  final int phaseIndex;
  final String phaseTitle;
  final String mode;
  final String zone;
  final ExternalSurfaceColor? pingColor;
  final int phaseRemainingMs;
  final int phaseDurationMs;
  final int txCount;
  final int rxCount;
  final int discCount;
  final int queueSize;
  final ExternalSurfacePosition? you;
  final List<ExternalSurfaceHeardNode> heard;
}

/// One coverage grid rectangle, already resolved to degrees.
class PendantCell {
  const PendantCell({
    required this.lat0,
    required this.lon0,
    required this.latStep,
    required this.lonStep,
    required this.st,
  });

  final double lat0;
  final double lon0;
  final double latStep;
  final double lonStep;
  final int st;

  double get centerLat => lat0 + latStep / 2;
  double get centerLon => lon0 + lonStep / 2;
}

class PendantEncoder {
  PendantEncoder._();

  static Uint8List hello() =>
      Uint8List.fromList([PendantWire.msgHello, PendantWire.version]);

  static Uint8List status(PendantStatus s) {
    final w = _W();
    final you = s.you;
    final heading = you?.headingDeg;
    w.u8(PendantWire.msgStatus);
    w.u8(PendantWire.version);
    w.u8((s.companionConnected ? 0x01 : 0) |
        (s.sessionActive ? 0x02 : 0) |
        (you != null ? 0x04 : 0) |
        (s.pingColor != null ? 0x08 : 0) |
        (heading != null && heading >= 0 ? 0x10 : 0));
    w.u8(s.phaseIndex);
    w.rgb(s.pingColor);
    w.u32(s.phaseRemainingMs);
    w.u32(s.phaseDurationMs);
    w.u16(s.txCount);
    w.u16(s.rxCount);
    w.u16(s.discCount);
    w.u16(s.queueSize);
    w.coord(you?.lat ?? 0);
    w.coord(you?.lon ?? 0);
    w.u16(heading == null || heading < 0 ? 0 : ((heading % 360) * 10).round());
    w.u16((you?.accuracyM ?? 0).round());
    w.str(s.mode);
    w.str(s.phaseTitle);
    w.str(s.zone);
    final heard = s.heard.take(PendantWire.maxHeard).toList();
    w.u8(heard.length);
    for (final h in heard) {
      w.str(h.id);
      final snr = h.snr;
      w.i16(snr == null ? 0x7FFF : (snr * 10).round());
      w.rgb(h.typeColor);
    }
    return w.take();
  }

  static int _kindCode(String kind) => switch (kind) {
        'tx' => 0,
        'rx' => 1,
        'disc' => 2,
        'trace' => 3,
        _ => 255,
      };

  static Uint8List pings(List<ExternalSurfacePing> pings) {
    final list = pings.length > PendantWire.maxPings
        ? pings.sublist(pings.length - PendantWire.maxPings)
        : pings;
    final w = _W();
    w.u8(PendantWire.msgPings);
    w.u8(list.length);
    for (final p in list) {
      w.coord(p.lat);
      w.coord(p.lon);
      w.rgb(p.color);
      w.u8(_kindCode(p.kind));
    }
    return w.take();
  }

  static Uint8List repeaters(List<ExternalSurfaceRepeater> repeaters) {
    final list = repeaters.take(PendantWire.maxRepeaters).toList();
    final w = _W();
    w.u8(PendantWire.msgRepeaters);
    w.u8(list.length);
    for (final r in list) {
      w.coord(r.lat);
      w.coord(r.lon);
      w.rgb(r.color);
      w.u8(r.heardThisCycle ? 0x01 : 0);
      w.str(r.hexId);
    }
    return w.take();
  }

  /// [palette] is six 0xAARRGGBB fill colours for st 1..6.
  static Uint8List coverage(List<int> palette, List<PendantCell> cells) {
    final list = cells.take(PendantWire.maxCells).toList();
    final w = _W();
    w.u8(PendantWire.msgCoverage);
    for (var i = 0; i < 6; i++) {
      w.rgbInt(i < palette.length ? palette[i] : 0xFF808080);
    }
    w.u16(list.length);
    for (final c in list) {
      w.coord(c.lat0);
      w.coord(c.lon0);
      w.u16((c.latStep * 1e6).round());
      w.u16((c.lonStep * 1e6).round());
      w.u8(c.st);
    }
    return w.take();
  }
}
