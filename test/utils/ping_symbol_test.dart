import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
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

  test('only skipped markers are transparent in the center', () async {
    for (final symbol in PingSymbol.values) {
      final recorder = PictureRecorder();
      PingSymbolPainter(symbol).paint(Canvas(recorder), const Size.square(40));
      final picture = recorder.endRecording();
      final image = await picture.toImage(40, 40);
      final data = await image.toByteData();
      expect(data!.getUint8((20 * 40 + 20) * 4 + 3),
          symbol == PingSymbol.skipped ? 0 : 255,
          reason: symbol.label);
      image.dispose();
      picture.dispose();
    }
  });
}
