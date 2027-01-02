import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/drive_activity.dart';
import '../providers/app_state_provider.dart';
import '../utils/ping_symbol.dart';

Future<void> showDiscoveryPanel(BuildContext context) {
  final app = context.read<AppStateProvider>();
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 22),
        child: ListenableBuilder(
          listenable: app,
          builder: (_, __) => DiscoveryPanel(app.pingStats.discovery),
        ),
      ),
    ),
  );
}

Color _cyan(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? const Color(0xff54d3e6)
        : const Color(0xff006d7d);

class DiscoveryPanel extends StatelessWidget {
  const DiscoveryPanel(this.totals, {super.key});
  final DiscoveryTotals totals;

  @override
  Widget build(BuildContext context) {
    final cyan = _cyan(context);
    final n = totals.sent;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: cyan.withValues(alpha: .12),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(PingSymbol.discovery.icon, color: cyan),
        ),
        const SizedBox(width: 14),
        Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Discovery', style: Theme.of(context).textTheme.titleLarge),
          Text('$n request${n == 1 ? '' : 's'} sent this drive'),
        ])),
      ]),
      const SizedBox(height: 16),
      RadioActivity(totals: totals),
      const SizedBox(height: 14),
      const Text('Several repeaters can reply to one request.'),
    ]);
  }
}

/// The map sheet and end-of-drive report share one rate and breakdown.
class RadioActivity extends StatelessWidget {
  const RadioActivity({super.key, required this.totals, this.drive});
  final DiscoveryTotals totals;
  final Map<String, dynamic>? drive;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cyan = _cyan(context);
    final fraction = '${totals.answered} of ${totals.completed} '
        'request${totals.completed == 1 ? '' : 's'} answered';
    final activity = drive;
    final percent = totals.percent;
    final details = <(IconData, String, int)>[
      if (activity == null) ...[
        (Icons.cell_tower, 'Repeater replies', totals.replies),
        (
          Icons.signal_cellular_off,
          'Requests without a reply',
          totals.completed - totals.answered
        ),
      ] else ...[
        (PingSymbol.discovery.icon, 'Discovery replies', totals.replies),
        (Icons.hub_outlined, 'Unique responders', totals.unique),
        (Icons.cell_tower, 'Adverts heard', activity['adverts'] ?? 0),
        if ((activity['scope'] ?? 0) > 0)
          (Icons.travel_explore, 'Scope requests sent', activity['scope']),
        if ((activity['floods'] ?? 0) > 0)
          (PingSymbol.flood.icon, 'Scoped floods sent', activity['floods']),
        if ((activity['skipped'] ?? 0) > 0)
          (Icons.skip_next_outlined, 'Checks skipped', activity['skipped']),
      ]
    ];
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (activity != null) ...[
            Row(children: [
              Icon(Icons.sensors, color: cyan),
              const SizedBox(width: 8),
              Expanded(
                  child: Text('Radio Activity',
                      style: theme.textTheme.titleMedium)),
            ]),
            const SizedBox(height: 10),
          ],
          if (percent == null)
            const Text('No completed requests yet')
          else ...[
            Row(children: [
              Text('$percent%',
                  style: theme.textTheme.headlineMedium
                      ?.copyWith(color: cyan, fontWeight: FontWeight.w800)),
              const SizedBox(width: 14),
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    if (activity != null)
                      const Text('Discovery response rate',
                          style: TextStyle(fontWeight: FontWeight.bold)),
                    Text(fraction,
                        style: activity == null
                            ? const TextStyle(fontWeight: FontWeight.bold)
                            : theme.textTheme.bodyMedium),
                  ])),
            ]),
            const SizedBox(height: 10),
            ExcludeSemantics(
              child: Row(spacing: 4, children: [
                for (var i = 0; i < 10; i++)
                  Expanded(
                      child: LinearProgressIndicator(
                    borderRadius: BorderRadius.circular(3),
                    value: (10 * totals.answered / totals.completed - i)
                        .clamp(0, 1)
                        .toDouble(),
                    minHeight: 7,
                    color: cyan,
                    backgroundColor:
                        theme.colorScheme.onSurface.withValues(alpha: .18),
                  )),
              ]),
            ),
          ],
          const SizedBox(height: 10),
          for (final (icon, title, n) in details) ...[
            if (activity == null || title != details.first.$2)
              const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(children: [
                Icon(icon, size: 18, color: theme.colorScheme.onSurfaceVariant),
                const SizedBox(width: 10),
                Expanded(child: Text(title)),
                const SizedBox(width: 6),
                Text('$n', style: const TextStyle(fontWeight: FontWeight.bold)),
              ]),
            ),
          ],
        ]),
      ),
    );
  }
}
