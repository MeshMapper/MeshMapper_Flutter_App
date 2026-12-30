import 'package:flutter/material.dart';

import 'log_table_cell_fit.dart';

/// Compact signal cell shared by the activity tables. Keep a missing
/// measurement neutral, including when the underlying model defaults to zero.
class ActivitySignalChip extends StatelessWidget {
  const ActivitySignalChip(this.value, this.color, {super.key});

  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final ink =
        value == '-' ? Theme.of(context).colorScheme.onSurfaceVariant : color;
    return LogTableCellFit(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: ink.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: ink.withValues(alpha: 0.4)),
        ),
        child: Text(
          value,
          semanticsLabel: value == '-' ? 'Unavailable' : null,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: ink,
            fontFamily: 'monospace',
          ),
        ),
      ),
    );
  }
}
