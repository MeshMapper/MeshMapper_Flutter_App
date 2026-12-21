import 'package:flutter/material.dart';

import '../models/repeater_scope.dart';
import '../utils/repeater_format.dart';

/// The repeater detail sheet's Scopes row: one chip per scope, the default
/// starred, folded after [kRepeaterScopeChipsShown] behind a "+N more" chip.
/// Tapping a chip says where it came from. Pure display: it reads the chips
/// it is given and changes no app state.
class RepeaterScopeChips extends StatefulWidget {
  final List<RepeaterScopeChip> chips;

  /// Last successful check across all phones, in Unix seconds.
  final int? checkedAt;

  const RepeaterScopeChips({super.key, required this.chips, this.checkedAt});

  static bool hasCheck(int? ts) =>
      ts != null &&
      ts > 0 &&
      ts <= DateTime.now().millisecondsSinceEpoch ~/ 1000;

  @override
  State<RepeaterScopeChips> createState() => _RepeaterScopeChipsState();
}

class _RepeaterScopeChipsState extends State<RepeaterScopeChips> {
  bool _expanded = false;

  static const Color _star = Color(0xFFE8B923);

  void _showDetails(RepeaterScopeChip chip) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(chip.label == '?' ? 'Default scope' : chip.label),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final line in chip.details)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(line),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Widget _chip(BuildContext context, Widget child, {VoidCallback? onTap}) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surfaceContainerHighest,
      shape: StadiumBorder(
        side: BorderSide(color: scheme.outlineVariant),
      ),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontSize: 12),
            child: child,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final chips = widget.chips;
    final age = RepeaterScopeChips.hasCheck(widget.checkedAt)
        ? daysAgo(widget.checkedAt).toLowerCase()
        : '';
    final folded = !_expanded && chips.length > kRepeaterScopeChipsShown;
    final shown =
        folded ? chips.take(kRepeaterScopeChipsShown).toList() : chips;
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final c in shown)
          _chip(
            context,
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (c.label != '?') Text(c.label),
                if (c.isDefault)
                  Padding(
                    padding: EdgeInsets.only(left: c.label == '?' ? 0 : 3),
                    child: const Text('★', style: TextStyle(color: _star)),
                  ),
                if (c.label == '?') const Text(' ?'),
              ],
            ),
            onTap: () => _showDetails(c),
          ),
        if (folded)
          _chip(
            context,
            Text('+${chips.length - kRepeaterScopeChipsShown} more'),
            onTap: () => setState(() => _expanded = true),
          ),
        if (age.isNotEmpty)
          Text('Scopes checked $age',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
      ],
    );
  }
}
