import 'package:flutter/material.dart';

import '../models/scope_marker.dart';
import '../utils/ping_colors.dart';
import 'scope_result.dart';
import 'activity_signal_chip.dart';

/// The centre of a timed-out marker is clear. Outline the globe as well as
/// the rim so the hollow version still reads over white streets.
class ScopeMarkerPainter extends CustomPainter {
  const ScopeMarkerPainter({required this.hollow});
  final bool hollow;

  @override
  void paint(Canvas canvas, Size size) {
    final centre = size.center(Offset.zero);
    final rim = Paint()..color = Colors.black;
    if (hollow) {
      rim
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4;
    }
    canvas.drawCircle(centre, 10, rim);
    rim
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.7;
    canvas.drawCircle(centre, 10, rim);

    void globe(Paint ink) {
      const icon = Icons.travel_explore;
      final glyph = TextPainter(
        textDirection: TextDirection.ltr,
        text: TextSpan(
          text: String.fromCharCode(icon.codePoint),
          style: TextStyle(
              fontFamily: icon.fontFamily,
              fontSize: 16,
              height: 1,
              foreground: ink),
        ),
      )..layout();
      glyph.paint(canvas, centre - glyph.size.center(Offset.zero));
      glyph.dispose();
    }

    if (hollow) {
      globe(Paint()
        ..color = Colors.black
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round);
    }
    globe(Paint()..color = Colors.white);
  }

  @override
  bool shouldRepaint(ScopeMarkerPainter oldDelegate) =>
      oldDelegate.hollow != hollow;
}

class ScopeMarkerDetails extends StatelessWidget {
  const ScopeMarkerDetails(this.marker, {super.key});
  final ScopeMarker marker;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: marker,
        builder: (context, _) {
          final theme = Theme.of(context);
          final amber = PingColors.scopesFor(theme.brightness);
          final time = marker.sentAt.toLocal();
          String two(int n) => n.toString().padLeft(2, '0');
          return SafeArea(
            top: false,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: amber.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(12),
                          border:
                              Border.all(color: amber.withValues(alpha: 0.4)),
                        ),
                        child: Icon(Icons.travel_explore, color: amber),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                            Text('Scope Discovery',
                                style: theme.textTheme.titleLarge),
                            Text(
                                '${two(time.hour)}:${two(time.minute)}:${two(time.second)}',
                                style: theme.textTheme.bodySmall),
                          ])),
                      const CloseButton(),
                    ]),
                    const SizedBox(height: 16),
                    ScopeResult(
                        entry: marker.result,
                        repeaterId: marker.repeaterId,
                        latitude: marker.latitude,
                        longitude: marker.longitude,
                        pending: marker.pending,
                        detail: true),
                    const SizedBox(height: 16),
                    Text('Earlier Discovery signal',
                        style: theme.textTheme.labelMedium),
                    const SizedBox(height: 6),
                    Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                            color: theme.colorScheme.surface,
                            borderRadius: BorderRadius.circular(10)),
                        child: Wrap(
                            alignment: WrapAlignment.spaceBetween,
                            spacing: 12,
                            runSpacing: 8,
                            children: [
                              for (final (label, value, color) in [
                                (
                                  'SNR',
                                  '${marker.discoverySnr.toStringAsFixed(1)} dB',
                                  PingColors.snrColor(marker.discoverySnr)
                                ),
                                (
                                  'RSSI',
                                  '${marker.discoveryRssi} dBm',
                                  PingColors.rssiColor(marker.discoveryRssi)
                                ),
                              ])
                                Row(mainAxisSize: MainAxisSize.min, children: [
                                  Text(label,
                                      style: theme.textTheme.labelMedium),
                                  const SizedBox(width: 8),
                                  Flexible(
                                      child: ActivitySignalChip(value, color)),
                                ])
                            ])),
                    const SizedBox(height: 14),
                    Wrap(spacing: 10, children: [
                      Text('Request location',
                          style: theme.textTheme.labelMedium),
                      Text(
                          '${marker.latitude.toStringAsFixed(5)}, ${marker.longitude.toStringAsFixed(5)}',
                          style: theme.textTheme.bodySmall),
                    ]),
                  ]),
            ),
          );
        },
      );
}
