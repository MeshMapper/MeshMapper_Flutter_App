import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/drive_activity.dart';
import '../models/noise_floor_session.dart';
import '../providers/app_state_provider.dart';
import '../services/server_config.dart';
import '../utils/alpha_actions.dart';
import '../utils/coverage_tile_palette.dart';
import '../utils/distance_formatter.dart';
import '../utils/dynamic_coverage.dart';
import '../widgets/radio_activity.dart';

Future<void> showDriveResults(BuildContext context, NoiseFloorSession session,
    {bool history = false}) {
  final app = context.read<AppStateProvider>();
  return Navigator.of(context).push<void>(MaterialPageRoute(
    builder: (_) => ChangeNotifierProvider.value(
      value: app,
      child: DriveResults(session: session, history: history),
    ),
  ));
}

class DriveResults extends StatefulWidget {
  const DriveResults({super.key, required this.session, this.history = false});
  final NoiseFloorSession session;
  final bool history;

  @override
  State<DriveResults> createState() => _DriveResultsState();
}

class _DriveResultsState extends State<DriveResults> {
  Map<int, int>? latest;
  bool loading = false;
  bool unavailable = false;

  Future<void> _compare() async {
    setState(() => loading = true);
    final app = context.read<AppStateProvider>();
    final current =
        await app.currentDriveCoverage(widget.session, () => mounted);
    if (!mounted) return;
    setState(() {
      latest = current;
      unavailable = current == null;
      loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final prefs = context.select((AppStateProvider p) => p.preferences);
    final drive = widget.session;
    // The saved drive can receive its first-report confirmation at any time.
    context.select((AppStateProvider p) => (drive.activity?['regions'] as Map?)
        ?.values
        .map((r) => r['count'])
        .join(','));
    final data = drive.activity!;
    final theme = Theme.of(context);
    final positive = AlphaActions.positive(context);
    final canShow =
        drive.markers.any((m) => m.latitude != null && m.longitude != null) ||
            (prefs.showScopeDiscoveryMarkers && drive.scopeRecords.isNotEmpty);
    final cells = drive.coverage!;
    final values = cells.totals;
    final online = prefs.mapTilesEnabled && !prefs.offlineMode;
    final date =
        MaterialLocalizations.of(context).formatShortDate(drive.startTime);
    final time = TimeOfDay.fromDateTime(drive.startTime).format(context);
    final distance = formatKilometers((data['meters'] ?? 0.0) / 1000.0,
        isImperial: prefs.isImperial);
    final regions = data['regions'] as Map?;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: widget.history,
        centerTitle: true,
        title: Row(mainAxisSize: MainAxisSize.min, children: [
          if (!widget.history) ...[
            Icon(Icons.check_circle, color: positive),
            const SizedBox(width: 8),
          ],
          Flexible(
              child: Text(
                  widget.history ? 'Drive Results' : 'Wardriving Complete',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis)),
        ]),
      ),
      body: SafeArea(
          child: Center(
              child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 600),
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              margin: EdgeInsets.zero,
              clipBehavior: Clip.antiAlias,
              child: Column(children: [
                Stack(alignment: Alignment.centerLeft, children: [
                  if (drive.markers.length > 1)
                    Positioned.fill(
                        left: null,
                        child: CustomPaint(
                            size: const Size(125, 80),
                            painter: _Route(drive, positive))),
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(data['zone'] ?? 'Wardriving',
                              style: theme.textTheme.titleLarge),
                          Text('$date · $time'),
                        ]),
                  ),
                ]),
                const Divider(height: 1),
                Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 25,
                        runSpacing: 8,
                        children: [
                          _metric(Icons.route_outlined, distance),
                          _metric(Icons.schedule, drive.durationDisplay),
                        ])),
              ]),
            ),
            if (ServerConfig.dynamicCoverage) ...[
              const SizedBox(height: 10),
              Card(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(children: [
                            Icon(Icons.grid_view_rounded, color: positive),
                            const SizedBox(width: 8),
                            Expanded(
                                child: Text('Coverage',
                                    style: theme.textTheme.titleMedium)),
                            Text('${cells.grid} m'),
                          ]),
                          const SizedBox(height: 10),
                          DriveCoverageBreakdown(
                              values, latest, prefs.colorVisionType),
                          if (cells.cells.isNotEmpty && online)
                            Align(
                                alignment: Alignment.centerLeft,
                                child: TextButton.icon(
                                  onPressed: loading ? null : _compare,
                                  icon: const Icon(Icons.refresh),
                                  label: Text(loading
                                      ? 'Checking coverage…'
                                      : 'Compare with current map'),
                                )),
                          if (unavailable)
                            const Text(
                                'Comparison unavailable. Check your connection and radio preset.'),
                        ]),
                  )),
            ],
            const SizedBox(height: 10),
            RadioActivity(totals: DiscoveryTotals.fromMap(data), drive: data),
            if (regions != null)
              for (final result in regions.values)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Card(
                    margin: EdgeInsets.zero,
                    color: positive.withValues(alpha: .09),
                    child: ListTile(
                      leading: Icon(Icons.add_location_alt_outlined,
                          color: positive),
                      title: Text(
                          '${result['count']} new repeater${result['count'] == 1 ? '' : 's'} discovered',
                          style: TextStyle(
                              color: positive, fontWeight: FontWeight.bold)),
                      subtitle: Text(
                          'First reported in ${result['name']} on this drive.'),
                    ),
                  ),
                ),
          ],
        ),
      ))),
      bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(children: [
              if (canShow) ...[
                Expanded(
                    child: OutlinedButton(
                  onPressed: () {
                    final app = context.read<AppStateProvider>();
                    Navigator.pop(context);
                    app.viewHistorySessionOnMap(drive);
                  },
                  child: const Text('View on Map', textAlign: TextAlign.center),
                )),
                const SizedBox(width: 10),
              ],
              Expanded(
                  child: FilledButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Done'),
              )),
            ]),
          )),
    );
  }

  Widget _metric(IconData icon, String value) =>
      Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 20),
        const SizedBox(width: 6),
        Text(value, style: Theme.of(context).textTheme.titleMedium)
      ]);
}

class DriveCoverageBreakdown extends StatelessWidget {
  const DriveCoverageBreakdown(this.original, this.latest, this.palette,
      {super.key});
  final Map<int, int> original;
  final Map<int, int>? latest;
  final String palette;

  @override
  Widget build(BuildContext context) {
    final colors = {
      for (final st in dynamicCoverageLabels.keys)
        st: Color(int.parse(
                CoverageTilePalette.colorsForStatus(palette, st)
                    .first
                    .substring(1),
                radix: 16) +
            0xff000000)
    };
    int count(Map<int, int> cells) =>
        dynamicCoverageLabels.keys.fold(0, (n, st) => n + (cells[st] ?? 0));
    final total = count(original);
    final current = latest;
    if (total == 0 && current == null) {
      return const Text('No verified map squares saved during this drive.');
    }
    final legend = Table(
      columnWidths: const {
        0: FlexColumnWidth(),
        1: IntrinsicColumnWidth(),
        2: IntrinsicColumnWidth()
      },
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      children: [
        if (current != null)
          TableRow(children: [
            const Text('Squares'),
            _number('Drive'),
            _number('Now'),
          ]),
        for (final entry in dynamicCoverageLabels.entries)
          TableRow(children: [
            Row(children: [
              Container(
                  width: 11,
                  height: 11,
                  decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(2),
                      color: colors[entry.key])),
              const SizedBox(width: 8),
              Expanded(child: Text(entry.value)),
            ]),
            _number('${original[entry.key] ?? 0}'),
            if (current != null) _number('${current[entry.key] ?? 0}'),
          ]),
        if (current != null)
          TableRow(children: [
            const Text('Total'),
            _number('$total'),
            _number('${count(current)}'),
          ]),
      ],
    );
    final ring = CustomPaint(
      painter: _Ring(colors, original, total),
      child: SizedBox.square(
          dimension: 108,
          child: Center(
              child: FittedBox(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text('$total', style: Theme.of(context).textTheme.headlineMedium),
              Text(total == 1 ? 'square' : 'squares'),
            ]),
          ))),
    );
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (current != null)
        legend
      else
        LayoutBuilder(
            builder: (context, bounds) => bounds.maxWidth < 300 ||
                    MediaQuery.textScalerOf(context).scale(14) > 17
                ? Column(children: [ring, const SizedBox(height: 12), legend])
                : Row(children: [
                    ring,
                    const SizedBox(width: 20),
                    Expanded(child: legend)
                  ])),
      if ((original[0] ?? 0) > 0)
        Text('${original[0]} without a saved map result',
            style: Theme.of(context).textTheme.bodySmall),
      if ((current?[0] ?? 0) > 0)
        Text('${current![0]} without a current map result',
            style: Theme.of(context).textTheme.bodySmall),
    ]);
  }

  Widget _number(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(10, 5, 0, 5),
      child: Text(text,
          textAlign: TextAlign.end,
          style: const TextStyle(fontWeight: FontWeight.bold)));
}

class _Ring extends CustomPainter {
  _Ring(this.colors, this.cells, this.total);
  final Map<int, Color> colors;
  final Map<int, int> cells;
  final int total;
  @override
  void paint(Canvas canvas, Size size) {
    if (total == 0) return;
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 11;
    var start = -math.pi / 2;
    for (final entry in colors.entries) {
      final sweep = 2 * math.pi * (cells[entry.key] ?? 0) / total;
      if (sweep > 0) {
        canvas.drawArc((Offset.zero & size).deflate(6), start,
            sweep - math.min(.03, sweep / 3), false, p..color = entry.value);
        start += sweep;
      }
    }
  }

  @override
  bool shouldRepaint(_Ring old) => old.colors != colors || old.cells != cells;
}

/// Miniature of this drive's own marker positions. No map provider or network.
class _Route extends CustomPainter {
  _Route(this.drive, this.color);
  final NoiseFloorSession drive;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final points = [
      for (final m in drive.markers)
        if (m.latitude?.isFinite == true && m.longitude?.isFinite == true)
          Offset(m.longitude!, -m.latitude!)
    ];
    if (points.length < 2) return;
    final bounds = points
        .map((p) => Rect.fromPoints(p, p))
        .reduce((a, b) => a.expandToInclude(b));
    final scale = math.min((size.width - 24) / math.max(bounds.width, .0001),
        (size.height - 24) / math.max(bounds.height, .0001));
    final path = Path();
    Offset? last;
    for (final p in points) {
      final q = (p - bounds.center) * scale + size.center(Offset.zero);
      if (last == null) {
        path.moveTo(q.dx, q.dy);
      } else {
        path.lineTo(q.dx, q.dy);
      }
      last = q;
    }
    canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3
          ..strokeJoin = StrokeJoin.round
          ..color = color.withValues(alpha: .45));
    canvas.drawCircle(last!, 5, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_Route old) => old.drive != drive || old.color != color;
}
