import 'package:flutter/material.dart';

/// Local activity stays legible independently of the coverage palette.
enum PingSymbol {
  discovery('Discovery', 'A repeater answered a direct check.'),
  flood('Flood', 'You heard a direct echo.'),
  received('Received', 'You heard mesh traffic.'),
  trace('Trace', 'The target replied.'),
  noReply('No reply', 'No eligible reply or echo.'),
  skipped('Skipped', 'Auto Skip held the ping.');

  const PingSymbol(this.label, this.description);
  final String label;
  final String description;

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
    final navy = Paint()..color = const Color(0xff101d31);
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
          navy
            ..style = PaintingStyle.stroke
            ..strokeWidth = 4.5);
      canvas.drawCircle(center, 9, ink..strokeWidth = 2.5);
      return;
    }
    canvas.drawCircle(center, 10, navy);
    canvas.drawCircle(center, 10, ink);
    canvas.save();
    canvas.translate(center.dx, center.dy);
    switch (symbol) {
      case PingSymbol.discovery:
        canvas.drawCircle(Offset.zero, 5, ink);
        canvas.drawCircle(Offset.zero, 1.6, ink..style = PaintingStyle.fill);
      case PingSymbol.received:
      case PingSymbol.flood:
        if (symbol == PingSymbol.received) canvas.scale(1, -1);
        canvas.drawLine(const Offset(0, 5), const Offset(0, -5), ink);
        canvas.drawPath(
            Path()
              ..moveTo(-4, -1)
              ..lineTo(0, -5)
              ..lineTo(4, -1),
            ink);
      case PingSymbol.trace:
        canvas.drawPath(
            Path()
              ..moveTo(-5, -3)
              ..lineTo(-5, 3)
              ..cubicTo(-5, 7, 0, 7, 0, 3)
              ..lineTo(0, -3)
              ..cubicTo(0, -7, 5, -7, 5, -3)
              ..lineTo(5, 3),
            ink..strokeWidth = 1.4);
        ink.style = PaintingStyle.fill;
        canvas.drawCircle(const Offset(-5, -4), 1.8, ink);
        canvas.drawCircle(const Offset(5, 4), 1.8, ink);
      case PingSymbol.noReply:
        canvas.drawLine(const Offset(-4, -4), const Offset(4, 4), ink);
        canvas.drawLine(const Offset(-4, 4), const Offset(4, -4), ink);
      case PingSymbol.skipped:
        break;
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(PingSymbolPainter old) => old.symbol != symbol;
}
