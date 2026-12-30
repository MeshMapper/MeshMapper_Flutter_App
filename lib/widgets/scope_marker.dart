import 'package:flutter/material.dart';

import '../models/scope_marker.dart';
import '../utils/ping_colors.dart';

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
          final scopes = marker.result?.scopes;
          final status = marker.pending
              ? 'Waiting for a reply…'
              : marker.timedOut
                  ? 'No reply. This does not affect coverage.'
                  : !marker.visible
                      ? 'Check interrupted.'
                      : scopes == null || scopes.isEmpty
                          ? 'Answered. This repeater carries no scopes.'
                          : 'Answered';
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
                    Text('Repeater ${marker.repeaterId}',
                        style: theme.textTheme.titleMedium),
                    const SizedBox(height: 6),
                    Semantics(liveRegion: true, child: Text(status)),
                    if (scopes != null && scopes.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Wrap(spacing: 6, runSpacing: 4, children: [
                        for (final name in scopes) Chip(label: Text(name)),
                      ]),
                    ],
                    const SizedBox(height: 16),
                    Text('Request location',
                        style: theme.textTheme.labelMedium),
                    Text(
                        '${marker.latitude.toStringAsFixed(5)}, ${marker.longitude.toStringAsFixed(5)}'),
                    const SizedBox(height: 12),
                    Text('Earlier Discovery signal',
                        style: theme.textTheme.labelMedium),
                    Text(
                        'SNR ${marker.discoverySnr.toStringAsFixed(1)} dB   ·   RSSI ${marker.discoveryRssi} dBm'),
                  ]),
            ),
          );
        },
      );
}
