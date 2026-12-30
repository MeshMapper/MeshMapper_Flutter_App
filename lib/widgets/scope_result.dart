import 'package:flutter/material.dart';

import '../models/scope_log_entry.dart';
import '../utils/ping_colors.dart';
import 'repeater_id_chip.dart';

String scopeLabel(String name) => name.startsWith('#') ? name : '#$name';

String scopeStatus(ScopeLogOutcome outcome) => switch (outcome) {
      ScopeLogOutcome.answered ||
      ScopeLogOutcome.withheldHourlyCap =>
        'Replied',
      ScopeLogOutcome.noResponse => 'No reply',
      _ => outcome.label,
    };

/// The same answer appears in the activity log and at the request pin.
class ScopeResult extends StatelessWidget {
  const ScopeResult(
      {super.key,
      required this.entry,
      required this.repeaterId,
      required this.latitude,
      required this.longitude,
      this.pending = false,
      this.detail = false});

  final ScopeLogEntry? entry;
  final String repeaterId;
  final double latitude;
  final double longitude;
  final bool pending;
  final bool detail;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final amber = PingColors.scopesFor(theme.brightness);
    final result = entry;
    final outcome = result?.outcome;
    final withheld = outcome == ScopeLogOutcome.withheldHourlyCap;
    final answered = outcome == ScopeLogOutcome.answered || withheld;
    final names = result?.scopes;
    final status = pending
        ? 'Waiting for a reply…'
        : outcome == null
            ? 'Check interrupted.'
            : scopeStatus(outcome);
    final ok = theme.brightness == Brightness.dark
        ? Colors.greenAccent.shade100
        : Colors.green.shade900;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: detail ? colors.surface : colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          if (result == null)
            Text(repeaterId, style: theme.textTheme.titleSmall)
          else
            InkWell(
                onTap: () => RepeaterIdChip.showRepeaterPopup(
                    context, repeaterId,
                    fullHexId: result.pubkeyHex,
                    fromLatLng: (lat: latitude, lon: longitude)),
                child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child:
                        RepeaterIdChip(repeaterId: repeaterId, fontSize: 16))),
          const SizedBox(width: 8),
          Expanded(
              child: Semantics(
                  liveRegion: true,
                  child: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 3,
                      children: [
                        if (answered) Icon(Icons.check, size: 16, color: ok),
                        Text(status,
                            textAlign: TextAlign.end,
                            style: theme.textTheme.labelLarge?.copyWith(
                                color: answered ? ok : colors.onSurfaceVariant))
                      ]))),
        ]),
        if (names != null && names.isNotEmpty)
          Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Wrap(spacing: 5, runSpacing: 5, children: [
                for (final name in names)
                  Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 3),
                      decoration: BoxDecoration(
                          color: amber.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(5),
                          border:
                              Border.all(color: amber.withValues(alpha: 0.4))),
                      child: Text(scopeLabel(name),
                          style: theme.textTheme.labelMedium
                              ?.copyWith(color: amber))),
              ])),
        if (answered && names != null && names.isEmpty)
          const Text('Carries no scopes'),
        if (withheld) Text(ScopeLogOutcome.withheldHourlyCap.label),
        if (detail && outcome == ScopeLogOutcome.noResponse)
          const Text('This does not affect coverage.'),
      ]),
    );
  }
}
