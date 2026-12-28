part of 'map_settings_page.dart';

// A fixed, local illustration. No tile requests, GPS access or live map state.
class _MapSample extends StatelessWidget {
  const _MapSample(
      {required this.height, this.overlay, this.palette, this.opacity = .7});
  final double height;
  final Widget? overlay;
  final String? palette;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    final appearance = palette != null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: SizedBox(
          height: height,
          child: Stack(fit: StackFit.expand, children: [
            CustomPaint(painter: _SampleStreets(palette, opacity)),
            const Align(
              alignment: Alignment(-.76, -.58),
              child: _PreviewMarker(
                  child: Icon(Icons.cell_tower,
                      color: Color(0xff76e3bb), size: 18)),
            ),
            if (appearance)
              const Align(
                alignment: Alignment(.62, .44),
                child: _PreviewMarker(
                    child: Icon(Icons.cell_tower,
                        color: Color(0xffffcc65), size: 18)),
              ),
            if (overlay != null) overlay!,
            const Positioned(
              right: 8,
              bottom: 8,
              child: DecoratedBox(
                decoration: BoxDecoration(
                    color: Colors.black87,
                    borderRadius: BorderRadius.all(Radius.circular(8))),
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Text('Preview',
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: Colors.white)),
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

class _PreviewMarker extends StatelessWidget {
  const _PreviewMarker({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(5),
        decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: const Color(0xff142233),
            border: Border.all(color: Colors.white, width: 1.5)),
        child: child,
      );
}

Color _tileColor(String palette, int status) {
  final hex = CoverageTilePalette.colorsForStatus(palette, status).first;
  return Color(int.parse('ff${hex.substring(1)}', radix: 16));
}

class _SampleLegend extends StatelessWidget {
  const _SampleLegend(this.palette);
  final String palette;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
        child: Wrap(spacing: 15, runSpacing: 6, children: [
          for (final (status, label) in const [
            (1, 'Connected'),
            (2, 'Direct contact'),
            (3, 'Uplink only'),
            (4, 'Receive only'),
            (6, 'No reply')
          ])
            Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.square_rounded,
                  size: 15, color: _tileColor(palette, status)),
              const SizedBox(width: 5),
              Flexible(
                  child: Text(label,
                      style: Theme.of(context).textTheme.labelMedium)),
            ]),
        ]),
      );
}

class _SampleStreets extends CustomPainter {
  const _SampleStreets(this.palette, this.opacity);
  final String? palette;
  final double opacity;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final paint = Paint()..color = const Color(0xff202a37);
    canvas.drawRect(Offset.zero & size, paint);
    canvas.save();
    canvas.rotate(.27);
    paint.color = const Color(0xff303b47);
    for (double x = 0; x < w + h; x += 32) {
      for (double y = -w; y < h; y += 24) {
        canvas.drawRect(Rect.fromLTWH(x, y, 28, 20), paint);
      }
    }
    canvas.restore();
    final river = Path()
      ..moveTo(0, .22 * h)
      ..cubicTo(.18 * w, .83 * h, .6 * w, .28 * h, .6 * w, h);
    final road = Path()
      ..moveTo(0, h)
      ..cubicTo(.42 * w, .56 * h, .75 * w, .71 * h, .9 * w, 0)
      ..moveTo(.38 * w, 0)
      ..quadraticBezierTo(.3 * w, .72 * h, w, .85 * h);
    paint.style = PaintingStyle.stroke;
    canvas.drawPath(
        river,
        paint
          ..color = const Color(0xff164766)
          ..strokeWidth = 32);
    canvas.drawPath(
        road,
        paint
          ..color = const Color(0xff111b26)
          ..strokeWidth = 7);
    canvas.drawPath(
        road,
        paint
          ..color = const Color(0xff72818f)
          ..strokeWidth = 3);
    final side = w / 20;
    for (var i = 0; i < 20; i++) {
      final status =
          palette == null ? (i < 13 ? 1 : 2) : const [6, 4, 3, 2, 1][i ~/ 4];
      final offset = Offset((i + .5) * side, h * (.9 - .8 * (i ~/ 2) / 9));
      final cell =
          Rect.fromCenter(center: offset, width: side - 1, height: side - 1);
      paint.style = PaintingStyle.fill;
      paint.color =
          _tileColor(palette ?? 'none', status).withValues(alpha: opacity);
      canvas.drawRRect(
          RRect.fromRectAndRadius(cell, const Radius.circular(2)), paint);
      if (palette != null && i % 4 == 1) {
        canvas.drawCircle(offset, 6, paint..color = Colors.white);
        canvas.drawCircle(offset, 4.5, paint..color = const Color(0xff142233));
      }
    }
  }

  @override
  bool shouldRepaint(_SampleStreets old) =>
      old.opacity != opacity || old.palette != palette;
}

class _TopHeardSample extends StatelessWidget {
  const _TopHeardSample(this.prefs);
  final UserPreferences prefs;
  static const _rows = [
    ('3F921A', 'Cedar Hill', 9.5),
    ('8BA7C4', 'Grove', 6.0),
    ('16BC52', 'West End', 3.5),
    ('15C830', 'Mill Rd', 2.0),
    ('78C246', 'Lake Ave', 1.0),
    ('912D6E', 'Eastbank', 0.5),
    ('CE4721', 'Harbor', -1.0),
    ('A804EF', 'Island', -2.0),
  ];

  @override
  Widget build(BuildContext context) {
    final large = prefs.largerTopRepeaters;
    final text = TextStyle(
      fontSize: large ? 17 : 11,
      fontWeight: FontWeight.w600,
      fontFamily: 'monospace',
      color: Colors.white,
    );
    final rows = [
      ..._rows.take(prefs.topHeardRows),
      ('BF2C08', 'Pine River', 4.0)
    ];
    return Padding(
      padding: const EdgeInsets.all(8),
      child: Align(
        alignment: Alignment.topLeft,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Container(
            padding: EdgeInsets.symmetric(
                horizontal: large ? 15 : 10, vertical: large ? 9 : 6),
            decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: .7),
                borderRadius: BorderRadius.circular(large ? 12 : 8)),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Top Heard',
                  style: TextStyle(
                      color: Colors.white54,
                      fontSize: large ? 14 : 9,
                      fontWeight: FontWeight.w500,
                      letterSpacing: .5)),
              const SizedBox(height: 2),
              Table(
                defaultColumnWidth: const IntrinsicColumnWidth(),
                defaultVerticalAlignment: TableCellVerticalAlignment.middle,
                children: [
                  for (final (id, name, snr) in rows)
                    TableRow(children: [
                      Padding(
                        padding: EdgeInsets.only(right: large ? 6 : 4),
                        child: Icon(Icons.circle,
                            size: large ? 9 : 6,
                            color: id == rows.last.$1
                                ? PingColors.rx
                                : PingColors.discSuccess),
                      ),
                      Padding(
                        padding:
                            EdgeInsets.symmetric(vertical: large ? 1.5 : 1),
                        child: Text(prefs.topHeardShowNames ? name : id,
                            style: text),
                      ),
                      SizedBox(width: large ? 12 : 8),
                      Text(snr.toStringAsFixed(1),
                          textAlign: TextAlign.right,
                          style:
                              text.copyWith(color: PingColors.snrColor(snr))),
                    ]),
                ],
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
