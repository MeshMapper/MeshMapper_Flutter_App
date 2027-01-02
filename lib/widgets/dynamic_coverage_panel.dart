import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../models/repeater.dart';
import '../utils/dynamic_coverage.dart';
import '../utils/ping_colors.dart';

const _strong = TextStyle(fontWeight: FontWeight.w600);

Color coverageSwatch(int st) => switch (st) {
      1 => PingColors.coverageBidir,
      2 => PingColors.coverageDisc,
      3 => PingColors.coverageTx,
      4 => PingColors.coverageRx,
      _ => PingColors.coverageDrop,
    };

Widget _status(int st, [String? label]) => Row(
      children: [
        Icon(Icons.square_rounded, size: 14, color: coverageSwatch(st)),
        const SizedBox(width: 8),
        Expanded(
            child: Text(label ?? dynamicCoverageLabels[st]!, style: _strong)),
      ],
    );

const coverageDescriptions = {
  1: 'Two-way traffic was confirmed here, or a repeater reached here belongs to a qualifying mesh.',
  2: 'A repeater replied directly. Its mesh connection is unconfirmed.',
  3: 'An observer received the flood. The mapper heard no direct echo.',
  4: 'The mapper heard mesh traffic. An outgoing path is unconfirmed.',
  6: 'A Discovery had no eligible reply, or a flood had no direct echo or observer report.',
};

/// Present the same verified result in the shared square and below an event.
/// Only an explicit server answer can confirm an empty square.
class CoverageResult extends StatelessWidget {
  const CoverageResult(this.square, {super.key, this.compact = false});
  final CoverageJson square;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final raw = square['st'];
    if (raw is! int || raw < 1 || raw > 6) {
      return Text(square['no_location_pings'] is List && raw == null
          ? 'No coverage recorded'
          : 'Coverage unavailable');
    }
    final st = dynamicDisplayStatus(raw, square['dc'] == true);
    if (compact) return _status(st);
    final explanation = square['explanation'];
    final source = switch (square['source']) {
      'discovery' => 'Discovery',
      'echo' => 'Flood echo',
      'scope' => 'Scope reply',
      'trace' => 'Trace',
      _ => null,
    };
    return Semantics(
      liveRegion: true,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _status(st),
        if (raw == 1)
          const Text('Two-way traffic · Observed')
        else ...[
          if (raw == 5) ...[
            const Text('Recorded as · Flood echo'),
            Text(st == 1
                ? 'Inferred · The repeater belongs to a qualifying mesh. No observer confirmed this flood.'
                : 'The repeater replied directly. Onward connectivity is unconfirmed.'),
          ] else if (source != null)
            Text(st == 1
                ? '$source · Inferred'
                : raw == 6 && source == 'Discovery'
                    ? 'Discovery · No eligible reply'
                    : source),
          if (explanation is String && explanation.trim().isNotEmpty)
            Text(explanation)
          else if (raw != 5)
            Text(switch (st) {
              2 => 'Mesh connection unconfirmed',
              1 => 'Connected through a mesh of 5+ repeaters',
              _ => coverageDescriptions[st]!,
            }),
        ],
      ]),
    );
  }
}

class PingCoverage extends StatelessWidget {
  const PingCoverage(
      {super.key,
      required this.result,
      required this.grid,
      required this.preset,
      required this.open});
  final Future<CoverageJson?>? result;
  final int grid;
  final String? preset;
  final VoidCallback open;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Divider(height: 32),
          const Text('Current coverage', style: _strong),
          Text(
              'Shared map · $grid m · ${Repeater.formatPreset(preset) ?? 'All presets'}',
              style: Theme.of(context).textTheme.bodySmall),
          FutureBuilder<CoverageJson?>(
            future: result,
            builder: (_, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting) {
                return const Text('Checking coverage…');
              }
              final data = snapshot.connectionState == ConnectionState.done
                  ? snapshot.data
                  : null;
              if (data == null || !data.containsKey('square')) {
                return const Text('Coverage unavailable');
              }
              final square = data['square'];
              if (square == null) return const Text('No coverage recorded');
              if (square is! CoverageJson ||
                  (!dynamicCoverageLabels.containsKey(square['st']) &&
                      square['st'] != 5 &&
                      square['no_location_pings'] is! List)) {
                return const Text('Coverage unavailable');
              }
              return Semantics(
                button: true,
                hint: 'Open square details',
                child: InkWell(
                  onTap: open,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Row(children: [
                      Expanded(child: CoverageResult(square)),
                      const Icon(Icons.chevron_right),
                    ]),
                  ),
                ),
              );
            },
          ),
        ],
      );
}

class DynamicCoverageLegend extends StatelessWidget {
  final bool supportsSightings;
  const DynamicCoverageLegend({super.key, required this.supportsSightings});

  @override
  Widget build(BuildContext context) {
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
          for (final item in coverageDescriptions.entries) ...[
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
        const Text('Current coverage', style: _strong),
        CoverageResult(square),
        for (final (key, label) in const [
          ('contact_at', 'Contact'),
          ('witness_at', 'Observer evidence')
        ])
          if (_age(square[key]) != null)
            Text(
                '$label · ${DateFormat.yMMMd().add_jm().format(DateTime.fromMillisecondsSinceEpoch((square[key] as int) * 1000))}',
                style: note),
        if ((raw == 2 || raw == 5) &&
            total is int &&
            total > 0 &&
            connected is int &&
            connected >= 0 &&
            connected <= total &&
            responders.isNotEmpty)
          _Disclosure(
            initial: expanded,
            changed: onExpanded,
            title: Text(
                '$connected of $total ${total == 1 ? 'repeater' : 'repeaters'} ${connected == 1 ? 'provides' : 'provide'} connected coverage',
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
                Text(signal.isEmpty ? '–' : signal.join(' · '),
                    semanticsLabel: signal.isEmpty
                        ? 'No signal readings'
                        : signal
                            .join(', ')
                            .replaceFirst('RX ', 'Received by companions, ')
                            .replaceFirst('TX ', 'Received by the repeater, ')),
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
  // Sheet-local disclosure state only. Evidence always comes from fresh data.
  final Set<(String, String)>? expandedPeers;
  final ValueChanged<bool> onExpanded;
  const RepeaterCoveragePanel(
      {super.key,
      required this.data,
      this.contactPreset,
      this.expanded,
      this.expandedPeers,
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
        if (_rows(p['neighbours']).isNotEmpty)
          _VerifiedNeighbours(
              key: ValueKey(p['preset']),
              preset: p['preset'],
              expandedPeers: expandedPeers,
              peers: _rows(p['neighbours']).toList()),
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

/// Shares the current repeater evaluation. Opening a row never queries the radio.
class _VerifiedNeighbours extends StatelessWidget {
  const _VerifiedNeighbours(
      {super.key,
      required this.peers,
      required this.preset,
      required this.expandedPeers});
  final List<CoverageJson> peers;
  final String preset;
  final Set<(String, String)>? expandedPeers;

  void _remember(String id, bool open) {
    if (open) {
      expandedPeers?.add((preset, id));
    } else {
      expandedPeers?.remove((preset, id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final names = <String>{};
    final duplicates = <String>{};
    final ids = <String>{};
    final ambiguous = <String>{};
    for (final peer in peers) {
      final name = peer['name'];
      if (name is String && !names.add(name)) duplicates.add(name);
      final id = peer['id'];
      if (id is String && !ids.add(id)) ambiguous.add(id);
    }
    String label(CoverageJson peer) {
      final name = peer['name'];
      final id = peer['id'];
      if (name is! String || name.trim().isEmpty) {
        return id?.toString() ?? 'Repeater';
      }
      return duplicates.contains(name) && id is String ? '$name · $id' : name;
    }

    return _Disclosure(
      title: Text('Verified neighbours (${peers.length})', style: _strong),
      initial: expandedPeers?.contains((preset, '')) ?? false,
      changed: (open) => _remember('', open),
      body: () => [
        for (final (i, peer) in peers.indexed)
          _Disclosure(
            key: ValueKey((peer['id'], peer['name'], i)),
            title: Text(label(peer)),
            initial: peer['id'] is String &&
                !ambiguous.contains(peer['id']) &&
                (expandedPeers?.contains((preset, peer['id'] as String)) ??
                    false),
            changed: (open) {
              final id = peer['id'];
              if (id is String && id.isNotEmpty && !ambiguous.contains(id)) {
                _remember(id, open);
              }
            },
            body: () => [
              if (peer['sent'] case final CoverageJson sent)
                ..._direction(context, 'Sent to this neighbour', sent),
              if (peer['received'] case final CoverageJson received)
                ..._direction(context, 'Heard from this neighbour', received),
            ],
          )
      ],
    );
  }

  List<Widget> _direction(
      BuildContext context, String title, CoverageJson evidence) {
    final hours = evidence['hours'];
    final small = Theme.of(context).textTheme.bodySmall;
    return [
      Text(title, style: _strong),
      if (hours is int && hours > 0)
        Text('Seen in $hours distinct hours over the last 7 days',
            style: small),
      for (final (field, source) in const [
        ('reported', 'Observer report'),
        ('uploaded', 'App report')
      ])
        if (evidence[field] case final CoverageJson report) ...[
          Text(source, style: Theme.of(context).textTheme.labelMedium),
          for (final (prefix, label) in const [
            ('heard', 'Last heard'),
            ('qualified', 'Last qualified')
          ])
            if (_age(report['${prefix}_at']) case final String age)
              Text(
                  [
                    label,
                    if (report[prefix == 'heard' ? 'snr' : 'qualified_snr']
                        case final num signal)
                      _db(signal),
                    age
                  ].join(' · '),
                  style: small),
        ],
      const SizedBox(height: 8)
    ];
  }
}

class _Disclosure extends StatefulWidget {
  final bool initial;
  final Widget title;
  final List<Widget> Function() body;
  final ValueChanged<bool> changed;
  const _Disclosure(
      {super.key,
      required this.initial,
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

class PingSectionHeading extends StatelessWidget {
  const PingSectionHeading({super.key});
  @override
  Widget build(BuildContext context) => Semantics(
        header: true,
        child: const Padding(
          padding: EdgeInsets.only(bottom: 12),
          child: Text('Your ping', style: _strong),
        ),
      );
}
