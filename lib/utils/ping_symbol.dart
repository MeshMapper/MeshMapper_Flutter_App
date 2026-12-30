import 'package:flutter/material.dart';

import '../models/noise_floor_session.dart';
import '../services/server_config.dart';
import 'ping_colors.dart';

/// Local activity stays legible independently of the coverage palette.
enum PingSymbol {
  discovery(Icons.radar, 'Discovery', 'A repeater answered a direct check.'),
  flood(Icons.arrow_upward, 'Flood', 'You heard a direct echo.'),
  received(Icons.arrow_downward, 'Received', 'You heard mesh traffic.'),
  trace(Icons.route, 'Trace', 'The target replied.'),
  noReply(Icons.close, 'No reply', 'No eligible reply or echo.'),
  skipped(Icons.circle_outlined, 'Skipped', 'Auto Skip held the ping.');

  const PingSymbol(this.icon, this.label, this.description);
  final IconData icon;
  final String label;
  final String description;

  /// Use the activity accent only on controls and details. The map must
  /// stay legible on every coverage colour, including custom palettes.
  Color accent(BuildContext context) => accentFor(Theme.of(context).brightness);

  Color accentFor(Brightness brightness) {
    if (!ServerConfig.isAlpha ||
        PingColors.currentType != ColorVisionType.none) {
      return switch (this) {
        flood => PingColors.txSuccess,
        received => PingColors.rx,
        discovery => PingColors.discSuccess,
        trace => PingColors.traceSuccess,
        noReply => PingColors.txFail,
        skipped => PingColors.deferred,
      };
    }
    final dark = brightness == Brightness.dark;
    return switch (this) {
      flood => dark ? const Color(0xff69d58e) : const Color(0xff18733c),
      received => dark ? const Color(0xffb89aff) : const Color(0xff7043a9),
      discovery => dark ? const Color(0xff62beff) : const Color(0xff0069ab),
      trace => dark ? const Color(0xff71dded) : const Color(0xff006e7b),
      noReply => dark ? const Color(0xfff7a49e) : const Color(0xffab3232),
      skipped => dark ? const Color(0xffcbd5e1) : const Color(0xff46556b),
    };
  }

  /// Map PingEventType to coverage marker type and success state
  static ({String type, bool success}) historyMarker(PingEventType t) =>
      switch (t) {
        PingEventType.txSuccess => (type: 'tx', success: true),
        PingEventType.txFail => (type: 'tx', success: false),
        PingEventType.rx => (type: 'rx', success: true),
        PingEventType.discSuccess => (type: 'disc', success: true),
        PingEventType.discFail => (type: 'disc', success: false),
        PingEventType.traceSuccess => (type: 'trace', success: true),
        PingEventType.traceFail => (type: 'trace', success: false),
        PingEventType.txMultiHopOnly => (type: 'rx', success: true),
        PingEventType.deferred => (type: 'deferred', success: true),
      };

  static PingSymbol forMarker(String type, bool success) => switch (type) {
        'deferred' => skipped,
        'rx' => received,
        'tx' when success => flood,
        'disc' when success => discovery,
        'trace' when success => trace,
        _ => noReply,
      };

  Widget get sample => Semantics(
        label: label,
        child: CustomPaint(
            size: const Size.square(24), painter: PingSymbolPainter(this)),
      );
}

class PingSymbolPainter extends CustomPainter {
  const PingSymbolPainter(this.symbol);
  final PingSymbol symbol;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final black = Paint()..color = Colors.black;
    final ink = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 1.7;
    if (symbol == PingSymbol.skipped) {
      canvas.drawCircle(
          center,
          9,
          black
            ..style = PaintingStyle.stroke
            ..strokeWidth = 4.5);
      canvas.drawCircle(center, 9, ink..strokeWidth = 2.5);
      return;
    }
    canvas.drawCircle(center, 10, black);
    canvas.drawCircle(center, 10, ink);
    // MapLibre registers these bitmaps once per style. Paint the same
    // Material glyph that Icon uses in the counters, log and detail sheets.
    final icon = symbol.icon;
    final glyph = TextPainter(
      textDirection: TextDirection.ltr,
      text: TextSpan(
        text: String.fromCharCode(icon.codePoint),
        style: TextStyle(
          fontFamily: icon.fontFamily,
          fontSize: symbol == PingSymbol.discovery ? 18 : 16,
          color: Colors.white,
          height: 1,
        ),
      ),
    )..layout();
    glyph.paint(canvas, center - glyph.size.center(Offset.zero));
    glyph.dispose();
  }

  @override
  bool shouldRepaint(PingSymbolPainter old) => old.symbol != symbol;
}
