import 'package:flutter/material.dart';

import '../models/scope_marker.dart';
import '../models/scope_log_entry.dart';
import 'repeater_id_chip.dart';
import 'log_table_cell_fit.dart';
import '../utils/ping_colors.dart';
import 'scope_result.dart';
import 'activity_signal_chip.dart';
import 'dynamic_coverage_panel.dart';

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

String scopeTime(ScopeMarker marker) {
  final t = marker.sentAt.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

String _status(ScopeMarker marker) {
  if (marker.pending) return 'Waiting for a reply…';
  if (marker.timedOut) return 'No reply';
  if (!marker.visible) return 'Check interrupted.';
  final count = marker.result?.scopes?.length ?? 0;
  return count == 0
      ? 'Carries no scopes'
      : '$count scope${count == 1 ? '' : 's'}';
}

class ScopeMarkerSummary extends StatelessWidget {
  const ScopeMarkerSummary(this.marker, {super.key});
  final ScopeMarker marker;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: marker,
      builder: (context, _) {
        final signal = marker.replySignal;
        return DefaultTextStyle(
            style: Theme.of(context).textTheme.bodySmall!.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant),
            child: Wrap(spacing: 12, runSpacing: 6, children: [
              Text(marker.repeaterId),
              Text(_status(marker)),
              if (signal != null) ...[
                Text('${signal.snr.toStringAsFixed(1)} SNR',
                    style: TextStyle(color: PingColors.snrColor(signal.snr))),
                Text('${signal.rssi} dBm',
                    style: TextStyle(color: PingColors.rssiColor(signal.rssi))),
              ]
            ]));
      });
}

class ScopeMarkerDetails extends StatelessWidget {
  const ScopeMarkerDetails(this.marker, {super.key, this.coverage});
  final Widget? coverage;
  final ScopeMarker marker;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: marker,
      builder: (context, _) {
        final theme = Theme.of(context);
        final colors = theme.colorScheme;
        final amber = PingColors.scopesFor(theme.brightness);
        final reply = marker.replySignal;
        final snr = reply?.snr ?? marker.discoverySnr;
        final rssi = reply?.rssi ?? marker.discoveryRssi;
        final entry = marker.result;
        final names = entry?.scopes ?? const <String>[];
        final box = BoxDecoration(
            color: colors.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: colors.outline.withValues(alpha: 0.5)));
        final label = TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: colors.onSurfaceVariant);
        final node =
            RepeaterIdChip(repeaterId: marker.repeaterId, fontSize: 15);
        return SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
                20, 24, 20, 32 + MediaQuery.viewPaddingOf(context).bottom),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (coverage != null) const PingSectionHeading(),
                  Row(children: [
                    Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                            color: amber.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                                color: amber.withValues(alpha: 0.4))),
                        child:
                            Icon(Icons.travel_explore, color: amber, size: 24)),
                    const SizedBox(width: 12),
                    Expanded(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                          Text('Scope Discovery',
                              style: theme.textTheme.titleLarge
                                  ?.copyWith(fontWeight: FontWeight.w600)),
                          Text(scopeTime(marker),
                              style: TextStyle(
                                  fontSize: 13,
                                  color: colors.onSurfaceVariant)),
                        ])),
                    IconButton(
                        tooltip: 'Minimize',
                        icon: const Icon(Icons.keyboard_arrow_down, size: 20),
                        onPressed: () => Navigator.pop(context, true)),
                    IconButton(
                        tooltip: 'Close',
                        icon: const Icon(Icons.close, size: 20),
                        onPressed: () => Navigator.pop(context, false)),
                  ]),
                  const SizedBox(height: 20),
                  Container(
                      decoration: box,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      child: Row(children: [
                        Icon(Icons.location_on,
                            size: 16,
                            color: colors.onSurfaceVariant,
                            semanticLabel: 'Request location'),
                        const SizedBox(width: 8),
                        Expanded(
                            child: Text(
                                '${marker.latitude.toStringAsFixed(5)}, ${marker.longitude.toStringAsFixed(5)}',
                                style: const TextStyle(
                                    fontSize: 13, fontFamily: 'monospace'))),
                      ])),
                  if (names.isEmpty) ...[
                    const SizedBox(height: 16),
                    Semantics(
                        liveRegion: true,
                        child: Wrap(spacing: 7, runSpacing: 4, children: [
                          Text(_status(marker),
                              style: theme.textTheme.titleSmall),
                          if (marker.timedOut)
                            Text('This does not affect coverage.',
                                style: TextStyle(
                                    color: colors.onSurfaceVariant,
                                    fontSize: 13)),
                        ])),
                  ],
                  const SizedBox(height: 16),
                  Text(
                      reply == null
                          ? 'Earlier Discovery signal'
                          : 'Scope reply signal',
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          letterSpacing: 0.5,
                          color: colors.onSurfaceVariant)),
                  const SizedBox(height: 12),
                  Container(
                      decoration: box,
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 10),
                                child: Row(children: [
                                  SizedBox(
                                      width: 88,
                                      child: Text('Node', style: label)),
                                  for (final column in ['SNR', 'RSSI'])
                                    Expanded(
                                        child: Center(
                                            child: Text(column, style: label))),
                                ])),
                            const Divider(height: 1),
                            InkWell(
                                onTap: entry == null
                                    ? null
                                    : () => RepeaterIdChip.showRepeaterPopup(
                                            context, marker.repeaterId,
                                            fullHexId: entry.pubkeyHex,
                                            fromLatLng: (
                                              lat: marker.latitude,
                                              lon: marker.longitude
                                            )),
                                child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 12, vertical: 12),
                                    child: Row(children: [
                                      SizedBox(
                                          width: 88,
                                          child: LogTableCellFit(
                                              alignment: Alignment.centerLeft,
                                              child: entry == null
                                                  ? Text(marker.repeaterId)
                                                  : node)),
                                      Expanded(
                                          child: Semantics(
                                              label: 'SNR in dB',
                                              child: ActivitySignalChip(
                                                  snr.toStringAsFixed(1),
                                                  PingColors.snrColor(snr)))),
                                      Expanded(
                                          child: Semantics(
                                              label: 'RSSI in dBm',
                                              child: ActivitySignalChip('$rssi',
                                                  PingColors.rssiColor(rssi)))),
                                    ]))),
                            if (names.isNotEmpty) ...[
                              const Divider(height: 1),
                              Padding(
                                  padding: const EdgeInsets.all(12),
                                  child: Semantics(
                                      liveRegion: true,
                                      label: 'Replied',
                                      child: ScopeChips(names))),
                            ],
                          ])),
                  if (entry?.outcome == ScopeLogOutcome.withheldHourlyCap)
                    Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(ScopeLogOutcome.withheldHourlyCap.label)),
                  if (coverage != null && !marker.pending && !marker.timedOut && marker.visible) coverage!,
                ]));
      });
}
