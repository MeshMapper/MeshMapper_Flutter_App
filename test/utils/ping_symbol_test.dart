import 'dart:ui';

import 'package:flutter/material.dart'
    show Icons, MaterialApp, SizedBox, ThemeData;
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/noise_floor_session.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/ping_colors.dart';
import 'package:mesh_mapper/utils/ping_symbol.dart';

void main() {
  test('live and history map the same activity and misses', () {
    expect(PingSymbol.forMarker('disc', true), PingSymbol.discovery);
    expect(PingSymbol.forMarker('trace', true), PingSymbol.trace);
    expect(PingSymbol.forMarker('rx', true), PingSymbol.received);
    expect(PingSymbol.forMarker('tx', true), PingSymbol.flood);
    expect(PingSymbol.forMarker('deferred', true), PingSymbol.skipped);
    for (final type in ['disc', 'trace', 'tx']) {
      expect(PingSymbol.forMarker(type, false), PingSymbol.noReply);
    }
  });

  test('history keeps indirect receptions, misses and skips distinct', () {
    PingSymbol marker(PingEventType type) {
      final event = PingSymbol.historyMarker(type);
      return PingSymbol.forMarker(event.type, event.success);
    }

    expect(marker(PingEventType.txMultiHopOnly), PingSymbol.received);
    expect(marker(PingEventType.discSuccess).icon, Icons.radar);
    expect(marker(PingEventType.traceSuccess).icon, Icons.route);
    expect(marker(PingEventType.deferred).icon, Icons.circle_outlined);
    for (final type in [
      PingEventType.txFail,
      PingEventType.discFail,
      PingEventType.traceFail
    ]) {
      expect(marker(type).icon, Icons.close);
    }
  });

  testWidgets('activity accents respect the selected palette', (tester) async {
    final previous = PingColors.currentType;
    addTearDown(() => PingColors.setColorVisionType(previous));
    await tester.pumpWidget(
        MaterialApp(theme: ThemeData.dark(), home: const SizedBox.shrink()));
    final context = tester.element(find.byType(SizedBox).last);
    for (final palette in ColorVisionType.values) {
      PingColors.setColorVisionType(palette);
      expect(
          PingSymbol.discovery.accent(context),
          ServerConfig.isAlpha && palette == ColorVisionType.none
              ? const Color(0xff62beff)
              : PingColors.discSuccess);
    }
  });

  test('only skipped markers are transparent in the center', () async {
    for (final symbol in PingSymbol.values) {
      final recorder = PictureRecorder();
      PingSymbolPainter(symbol).paint(Canvas(recorder), const Size.square(40));
      final picture = recorder.endRecording();
      final image = await picture.toImage(40, 40);
      final data = await image.toByteData();
      final pixels = data!.buffer.asUint8List();
      for (var i = 0; i < pixels.length; i += 4) {
        if (pixels[i] != pixels[i + 1] || pixels[i] != pixels[i + 2]) {
          fail('${symbol.label} has a coloured map pixel at ${i ~/ 4}');
        }
      }
      expect(data.getUint8((20 * 40 + 20) * 4 + 3),
          symbol == PingSymbol.skipped ? 0 : 255,
          reason: symbol.label);
      image.dispose();
      picture.dispose();
    }
  });
}
