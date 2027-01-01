import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../models/repeater.dart';
import '../utils/dynamic_coverage.dart';
import '../utils/ping_colors.dart';

const _strong = TextStyle(fontWeight: FontWeight.w600);

Color _color(int st) => switch (st) {
      1 => PingColors.coverageBidir,
      2 => PingColors.coverageDisc,
      3 => PingColors.coverageTx,
      4 => PingColors.coverageRx,
      _ => PingColors.coverageDrop,
    };

Widget _status(int st, [String? label]) => Row(
      children: [
        Icon(Icons.square_rounded, size: 14, color: _color(st)),
        const SizedBox(width: 8),
        Expanded(
            child: Text(label ?? dynamicCoverageLabels[st]!, style: _strong)),
      ],
    );

class DynamicCoverageLegend extends StatelessWidget {
  final bool supportsSightings;
  const DynamicCoverageLegend({super.key, required this.supportsSightings});

  @override
  Widget build(BuildContext context) {
    const description = {
      1: 'A confirmed route, or direct contact with a repeater in a verified mesh.',
      2: 'A repeater replied. Its mesh connection is unconfirmed.',
      3: 'A repeater heard the transmission.',
      4: 'The companion heard a repeater.',
      6: 'No response was recorded.',
    };
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Dynamic Coverage', style: _strong),
          const SizedBox(height: 4),
          const Text(
              'The map checks mesh connections hourly. Inferred coverage needs two-way paths between at least 5 repeaters, 3 sites over 250 m apart and an observer hearing in the last 7 days. Tap a square for its evidence.'),
          if (supportsSightings) ...[
            const SizedBox(height: 4),
            const Text(
                'Press and hold an uncoloured area to check for pings with no repeater location.'),
          ],
          for (final item in description.entries) ...[
            const Divider(),
            _status(item.key),
            Text(item.value),
          ],
        ],
      ),
    );
  }
}

String? _age(dynamic seconds) {
  if (seconds is! int || seconds <= 0 || seconds > 8640000000000) return null;
  final elapsed = DateTime.now()
      .difference(DateTime.fromMillisecondsSinceEpoch(seconds * 1000));
  if (elapsed.isNegative) return null;
  if (elapsed.inMinutes == 0) return 'just now';
  final (n, unit) = elapsed.inDays > 0
      ? (elapsed.inDays, 'day')
      : elapsed.inHours > 0
          ? (elapsed.inHours, 'hour')
          : (elapsed.inMinutes, 'minute');
  return '$n $unit${n == 1 ? '' : 's'} ago';
}

String _db(num value) =>
    '${value < 0 ? '−' : value > 0 ? '+' : ''}${value.abs().toString().replaceFirst(RegExp(r'\.0$'), '')} dB';

Iterable<CoverageJson> _rows(dynamic values) =>
    values is List ? values.whereType<CoverageJson>() : const [];
List<CoverageJson> _presets(CoverageJson data) => _rows(data['presets'])
    .where((p) =>
        p['connected'] is bool &&
        p['preset'] is String &&
        (p['preset'] as String).isNotEmpty)
    .toList();

/// The server supplies sorted rows, counts and decisions. A contact's actual
/// preset is passed through unchanged, even if the radio has since moved.
class SquareCoveragePanel extends StatelessWidget {
  final CoverageJson square;
  final String? Function(String) nameFor;
  final void Function(String, String) open;
  final bool expanded;
  final ValueChanged<bool> onExpanded;

  const SquareCoveragePanel(
      {super.key,
      required this.square,
      required this.nameFor,
      required this.open,
      required this.expanded,
      required this.onExpanded});

  @override
  Widget build(BuildContext context) {
    final raw = square['st'];
    if (raw is! int || raw < 1 || raw > 6) return const SizedBox.shrink();
    final st = dynamicDisplayStatus(raw, square['dc'] == true);
    final explanation = square['explanation'];
    final source = switch (square['source']) {
      'discovery' => 'Discovery',
      'echo' => 'Flood echo',
      'scope' => 'Scope reply',
      'trace' => 'Trace',
      _ => null,
    };
    final total = square['total_repeaters'];
    final connected = square['connected_repeaters'];
    final responders = _rows(square['responders'])
        .where((r) =>
            r['id'] is String &&
            isRepeaterKey(r['id']) &&
            _presets(r).isNotEmpty)
        .toList();
    final note = Theme.of(context).textTheme.bodySmall;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _status(st),
        if (source != null)
          Text(st == 1 && raw != 1 ? '$source · Inferred' : source,
              style: note),
        if (explanation is String && explanation.trim().isNotEmpty)
          Text(explanation)
        else if (st == 2)
          const Text('Mesh connection unconfirmed'),
        for (final (key, label) in const [
          ('contact_at', 'Contact'),
          ('witness_at', 'Observer evidence')
        ])
          if (_age(square[key]) != null)
            Text(
                '$label · ${DateFormat.yMMMd().add_jm().format(DateTime.fromMillisecondsSinceEpoch((square[key] as int) * 1000))}',
                style: note),
        if (total is int &&
            total > 0 &&
            connected is int &&
            connected >= 0 &&
            connected <= total &&
            responders.isNotEmpty)
          _Disclosure(
            initial: expanded,
            changed: onExpanded,
            title: Text(
                '$connected of $total ${total == 1 ? 'repeater provides' : 'repeaters provide'} connected coverage',
                style: _strong),
            body: () => [
              const Text('Median SNR', style: _strong),
              Text('RX heard by companions · TX heard by the repeater',
                  style: note),
              for (final r in responders) ..._responder(r, _presets(r), note),
            ],
          ),
        const Divider(),
      ],
    );
  }

  Iterable<Widget> _responder(
      CoverageJson row, List<CoverageJson> presets, TextStyle? note) sync* {
    final id = row['id'] as String;
    final name = nameFor(id);
    final fallback = row['name'];
    final label = fallback is String && fallback.isNotEmpty
        ? fallback
        : id.substring(0, 8).toUpperCase();
    yield const Divider();
    yield Text(name == null || name.isEmpty ? label : name, style: _strong);
    for (final p in presets) {
      final preset = p['preset'] as String;
      final signal = [
        if (p['rx_snr'] case final num rx) 'RX ${_db(rx)}',
        if (p['tx_snr'] case final num tx) 'TX ${_db(tx)}',
      ];
      final n = p['count'];
      final details = [
        if (signal.isNotEmpty && n is int && n > 0)
          '$n ${n == 1 ? 'observation' : 'observations'}',
        if (_age(p['last_heard']) case final age?) 'Last heard $age',
      ];
      yield InkWell(
        key: ValueKey((id, preset)),
        onTap: name == null ? null : () => open(id, preset),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(children: [
            Expanded(
                child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (presets.length > 1) Text(Repeater.formatPreset(preset)!),
                _status(p['connected'] == true ? 1 : 2),
                Text(signal.isEmpty ? '–' : signal.join(' · ')),
                if (details.isNotEmpty) Text(details.join(' · '), style: note),
              ],
            )),
            if (name != null) const Icon(Icons.chevron_right, size: 20),
          ]),
        ),
      );
    }
  }
}

/// The server has already applied visibility rules. Use its public labels
/// directly, without trying to resolve a Ghost against the local catalogue.
class NoLocationPings extends StatelessWidget {
  final CoverageJson square;
  final bool expanded;
  final ValueChanged<bool> onExpanded;

  const NoLocationPings({
    super.key,
    required this.square,
    required this.expanded,
    required this.onExpanded,
  });

  @override
  Widget build(BuildContext context) {
    final groups = square['no_location_pings'];
    if (groups is! List) return const SizedBox.shrink();
    final pings = <List<CoverageJson>>[];
    for (final group in groups) {
      final visible = _rows(group).where((row) {
        final label = row['repeater'];
        return label is String &&
            label.trim().isNotEmpty &&
            (row['status'] == 'Ghost' || row['status'] == 'No location');
      }).toList();
      if (visible.isNotEmpty) pings.add(visible);
    }
    final count = pings.length;
    if (count == 0) return const SizedBox.shrink();

    return _Disclosure(
      initial: expanded,
      changed: onExpanded,
      title: Text(
          'No Repeater Location ($count ${count == 1 ? 'ping' : 'pings'})',
          style: _strong),
      body: () => [
        const Text('These pings do not contribute to coverage.'),
        for (final (index, ping) in pings.indexed) ...[
          const Divider(),
          if (count > 1)
            Text('Ping ${index + 1}',
                style: Theme.of(context).textTheme.bodySmall),
          for (final row in ping) ...[
            const SizedBox(height: 6),
            Text(row['repeater'], style: _strong),
            Wrap(spacing: 12, children: [
              Text(row['status']),
              if (row['snr'] case final num snr when snr.isFinite)
                Text('SNR ${_db(snr)}'),
            ]),
          ],
        ],
      ],
    );
  }
}

class RepeaterCoveragePanel extends StatelessWidget {
  final CoverageJson data;
  final String? contactPreset;
  final bool? expanded;
  final ValueChanged<bool> onExpanded;
  const RepeaterCoveragePanel(
      {super.key,
      required this.data,
      this.contactPreset,
      this.expanded,
      required this.onExpanded});

  Widget _connection(bool ok) =>
      _status(ok ? 1 : 2, ok ? 'Mesh connected' : 'Direct contact only');

  @override
  Widget build(BuildContext context) {
    final presets = _presets(data);
    if (presets.isEmpty) return const SizedBox.shrink();
    final selected = presets.any((p) => p['preset'] == contactPreset);
    return _Disclosure(
      title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _connection(presets.any((p) => p['connected'] == true)),
        if (data['graph_previous'] == true && _age(data['graph_as_of']) != null)
          Text(
              'Mesh data as of ${DateFormat.yMMMd().add_jm().format(DateTime.fromMillisecondsSinceEpoch((data['graph_as_of'] as int) * 1000))}',
              style: Theme.of(context).textTheme.bodySmall),
      ]),
      initial: expanded ?? selected,
      changed: onExpanded,
      body: () => [
        for (final p in presets)
          _checks(context, p, presets.length > 1, p['preset'] == contactPreset),
      ],
    );
  }

  Widget _checks(
      BuildContext context, CoverageJson p, bool multiple, bool used) {
    final n = p['members'];
    final spaced = p['spaced'];
    final age = _age(p['witness_at']);
    final item = Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        color: used
            ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.12)
            : null,
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (used) const Text('Used for this contact', style: _strong),
        Text(Repeater.formatPreset(p['preset'])!, style: _strong),
        if (multiple) _connection(p['connected']),
        if (n is int)
          _check(n >= 5,
              n >= 5 ? '$n interconnected repeaters' : '$n of 5 repeaters'),
        if (spaced is bool)
          _check(
              spaced,
              spaced
                  ? '3+ sites over 250 m apart'
                  : '3 separated sites not verified'),
        if (age != null)
          _check(true, 'Observer heard this mesh $age')
        else if (p.containsKey('witness_at') && p['witness_at'] == null)
          _check(false, 'No observer evidence in the last 7 days'),
      ]),
    );
    if (!used || expanded != null) return item;
    return Builder(builder: (ctx) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (ctx.mounted) Scrollable.ensureVisible(ctx, alignment: 0.2);
      });
      return item;
    });
  }

  Widget _check(bool ok, String label) => Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(ok ? Icons.check : Icons.close,
              size: 18, semanticLabel: ok ? 'Verified' : 'Unconfirmed'),
          const SizedBox(width: 6),
          Expanded(child: Text(label)),
        ]),
      );
}

class _Disclosure extends StatefulWidget {
  final bool initial;
  final Widget title;
  final List<Widget> Function() body;
  final ValueChanged<bool> changed;
  const _Disclosure(
      {required this.initial,
      required this.title,
      required this.body,
      required this.changed});
  @override
  State<_Disclosure> createState() => _DisclosureState();
}

class _DisclosureState extends State<_Disclosure> {
  late bool expanded = widget.initial;
  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            button: true,
            expanded: expanded,
            child: InkWell(
              onTap: () {
                setState(() => expanded = !expanded);
                widget.changed(expanded);
              },
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Row(children: [
                  Expanded(child: widget.title),
                  Icon(expanded ? Icons.expand_less : Icons.expand_more),
                ]),
              ),
            ),
          ),
          if (expanded) ...widget.body(),
        ],
      );
}
