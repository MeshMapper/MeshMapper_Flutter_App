part of 'map_settings_page.dart';

Widget _sampleGpsMarker(String shape, String color) => CustomPaint(
      // Map bitmaps are immutable. Recreate on colour changes too.
      key: ValueKey((shape, color)),
      size: const Size.square(32),
      painter: (gpsMarkerPainters[shape] ??
          gpsMarkerPainters['arrow']!)(GpsMarkerColors.forStyle(shape, color)),
    );

// A fixed, local neighbourhood. No tile requests, GPS access or live map state.
class _MapSample extends StatelessWidget {
  const _MapSample({
    required this.height,
    required this.prefs,
    this.overlay,
    this.showPings = false,
  });

  final double height;
  final UserPreferences prefs;
  final Widget? overlay;
  final bool showPings;

  @override
  Widget build(BuildContext context) {
    final palette = prefs.colorVisionType;
    final colors = ColorPalettes.forType(ColorVisionType.values.firstWhere(
        (type) => type.name == palette,
        orElse: () => ColorVisionType.none));
    final topHeard = overlay is _TopHeardSample;

    Widget chip(String hex, Color accent) => MapRepeaterChip(
          hex: hex,
          accent: accent,
          isNew: false,
          scale: RepeaterMarkerStyle.iconScale,
          bodyRadius: RepeaterMarkerStyle.chipCornerRadius,
        );

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: SizedBox(
          height: height,
          child: Stack(fit: StackFit.expand, children: [
            const RepaintBoundary(
                child: CustomPaint(painter: _SampleStreets())),
            CustomPaint(
              painter: _SampleCoverage(palette, prefs.coverageOverlayOpacity,
                  showPings && prefs.showRepeaterCoverageLines),
            ),
            if (showPings)
              for (final (offset, symbol) in const [
                (Offset(-120, 45), PingSymbol.noReply),
                (Offset(-72, 28), PingSymbol.flood),
                (Offset(-24, 10), PingSymbol.received),
                (Offset(24, -7), PingSymbol.trace),
                (Offset(72, -24), PingSymbol.discovery),
                (Offset(119, -42), PingSymbol.skipped),
              ])
                Center(
                    child: Transform.translate(
                        offset: offset, child: symbol.sample)),
            Align(
              alignment:
                  topHeard ? const Alignment(.85, -.68) : Alignment.center,
              child: Transform.translate(
                offset: topHeard ? Offset.zero : _SampleCoverage.repeater,
                child: chip('3F921A', colors.repeaterActive),
              ),
            ),
            if (showPings)
              Center(
                child: Transform.translate(
                  offset: const Offset(76, 33),
                  child: chip('8BA7C4', colors.repeaterBackbone),
                ),
              ),
            if (topHeard)
              Align(
                alignment: const Alignment(.65, .2),
                child: _sampleGpsMarker(prefs.gpsMarkerStyle,
                    GpsMarkerColors.normalize(prefs.gpsMarkerColor)),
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

Color _tileColor(String palette, int status, {bool border = false}) {
  final hex =
      CoverageTilePalette.colorsForStatus(palette, status)[border ? 1 : 0];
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

// A light street map stays visible through the squares even in dark mode.
class _SampleStreets extends CustomPainter {
  const _SampleStreets();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.rotate(-.34);
    final extent = size.longestSide;
    final fill = Paint();
    canvas.drawColor(const Color(0xfff1efe9), BlendMode.srcOver);
    final streets = Path();
    for (double x = -(extent / 80).ceil() * 80.0; x < extent; x += 80) {
      streets.moveTo(x, -extent);
      streets.lineTo(x, extent);
      for (double y = -216; y < extent; y += 54) {
        if (x == 0 && y == -54) {
          canvas.drawRect(Rect.fromLTWH(x, y, 80, 54),
              fill..color = const Color(0xffc3e8b7));
          continue;
        }
        for (var i = 0; i < 5; i++) {
          final left = x + 7 + i * 14;
          fill.color = const Color(0xffdedad5);
          canvas.drawRect(Rect.fromLTWH(left, y + 8, 10, 10 + i % 3), fill);
          canvas.drawRect(Rect.fromLTWH(left, y + 34, 9, 12 - i % 3), fill);
        }
      }
    }
    for (double y = -216; y < extent; y += 54) {
      streets.moveTo(-extent, y);
      streets.lineTo(extent, y);
    }
    final road = Paint()..style = PaintingStyle.stroke;
    void drawRoad(Path path, double width, Color color) {
      canvas.drawPath(
          path,
          road
            ..strokeWidth = width + 1.5
            ..color = const Color(0xffccc7be));
      canvas.drawPath(
          path,
          road
            ..strokeWidth = width
            ..color = color);
    }

    drawRoad(streets, 5, Colors.white);
    drawRoad(
        Path()
          ..moveTo(-extent, 0)
          ..lineTo(extent, 0),
        11,
        Colors.white);
    drawRoad(
        Path()
          ..moveTo(-170, -extent)
          ..cubicTo(-170, -65, -96, -60, -96, 15)
          ..lineTo(-96, extent),
        12,
        const Color(0xffffe3a0));

    void label(String name, double x, double y) {
      final text = TextPainter(
        text: TextSpan(
            text: name,
            style: const TextStyle(fontSize: 10, color: Color(0xff596056))),
        textDirection: TextDirection.ltr,
      )..layout();
      text.paint(canvas, Offset(x - text.width / 2, y - text.height / 2));
      text.dispose();
    }

    label('Cedar Hill Park', 40, -27);
    label('Lake Avenue', 80, 0);
    label('Pine Street', -36, 54);
    label('Grove Lane', -40, -54);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SampleStreets old) => false;
}

class _SampleCoverage extends CustomPainter {
  const _SampleCoverage(this.palette, this.opacity, this.lines);
  final String palette;
  final double opacity;
  final bool lines;

  // CoverageTilePalette status numbers. Zero leaves the street map exposed.
  static const _cells = [
    '0001111200010',
    '0011211110111',
    '0211111411110',
    '1111011111622',
    '1111111122660',
    '1121111111100',
    '1144211111110',
    '0441113310111',
    '0111103311111',
    '1112000100114',
    '1120000111111',
  ];
  static const repeater = Offset(-80, -38);

  @override
  void paint(Canvas canvas, Size size) {
    // Repeat horizontally on tablets so the same rows remain visible.
    const side = 32.0;
    final columns = (size.width / (2 * side)).ceil();
    final origin = size.center(Offset.zero);
    final fill = Paint()..isAntiAlias = false;
    final border = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = .5;
    for (int y = 0; y < _cells.length; y++) {
      for (int x = -columns; x <= columns; x++) {
        final status = int.parse(_cells[y][(x + 6) % _cells[y].length]);
        if (status == 0) continue;
        final center = origin + Offset(x * side, (y - 5) * side);
        final cell = Rect.fromCenter(center: center, width: side, height: side);
        if (!cell.overlaps(Offset.zero & size)) continue;
        fill.color = _tileColor(palette, status).withValues(alpha: opacity);
        border.color = _tileColor(palette, status, border: true)
            .withValues(alpha: opacity * .65);
        canvas.drawRect(cell, fill);
        canvas.drawRect(cell, border);
      }
    }
    if (lines) {
      final dash = Paint()
        ..strokeWidth = 1.5
        ..strokeCap = StrokeCap.round;
      for (final (x, y) in const [(1, -2), (2, 0), (0, 2), (-2, 2)]) {
        final target = Offset(x * side, y * side);
        final delta = target - repeater;
        dash.color = _tileColor(palette, int.parse(_cells[y + 5][x + 6]));
        final unit = delta / delta.distance;
        for (double d = 0; d < delta.distance; d += 9) {
          final start = origin + repeater + unit * d;
          canvas.drawLine(start, start + unit * 3, dash);
        }
      }
    }
  }

  @override
  bool shouldRepaint(_SampleCoverage old) =>
      old.opacity != opacity || old.palette != palette || old.lines != lines;
}

class _TopHeardSample extends StatelessWidget {
  const _TopHeardSample(this.prefs);
  final UserPreferences prefs;
  static const _rows = [
    ('3F921A', 'Cedar Hill', 9.5),
    ('8BA7C4', 'Eastbank', 6.0),
    ('16BC52', 'Grove St', 3.5),
    ('15C830', 'Pine River', 1.0),
    ('78C246', 'Mill Road', -1.5),
    ('912D6E', 'West End', -4.0),
    ('CE4721', 'Oak Ridge', -6.5),
    ('A804EF', 'Lakeside', -9.0),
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
      ('BF2C08', 'Park View', 4.0)
    ];
    return Padding(
      padding: const EdgeInsets.all(8),
      child: Align(
        alignment: Alignment.topLeft,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              GpsInfoChip(
                readings: GpsChipReadings(
                  hasGps: true,
                  accuracy: 4,
                  distanceFromLastPing: 122,
                  altitude: 86,
                  isImperial: prefs.isImperial,
                ),
              ),
              const SizedBox(height: 6),
              Container(
                padding: EdgeInsets.symmetric(
                    horizontal: large ? 15 : 10, vertical: large ? 9 : 6),
                decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: .7),
                    borderRadius: BorderRadius.circular(large ? 12 : 8)),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Top Heard',
                          style: TextStyle(
                              color: Colors.white54,
                              fontSize: large ? 14 : 9,
                              fontWeight: FontWeight.w500,
                              letterSpacing: .5)),
                      const SizedBox(height: 2),
                      Table(
                        defaultColumnWidth: const IntrinsicColumnWidth(),
                        defaultVerticalAlignment:
                            TableCellVerticalAlignment.middle,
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
                                padding: EdgeInsets.symmetric(
                                    vertical: large ? 1.5 : 1),
                                child: Text(prefs.topHeardShowNames ? name : id,
                                    style: text),
                              ),
                              SizedBox(width: large ? 12 : 8),
                              Text(snr.toStringAsFixed(1),
                                  textAlign: TextAlign.right,
                                  style: text.copyWith(
                                      color: PingColors.snrColor(snr))),
                            ]),
                        ],
                      ),
                    ]),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
