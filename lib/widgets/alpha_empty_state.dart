import 'package:flutter/material.dart';

import '../utils/alpha_actions.dart';

/// The parent owns scrolling so this also works inside a settings section.
class AlphaEmptyState extends StatelessWidget {
  const AlphaEmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.compact = false,
  });

  final IconData icon;
  final String title;
  final String message;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ink = theme.colorScheme.onSurfaceVariant;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Padding(
          padding: EdgeInsets.all(compact ? 16 : 24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon,
                size: compact ? 28 : 42,
                color: icon == Icons.cloud_done
                    ? AlphaActions.positive(context)
                    : ink),
            SizedBox(height: compact ? 8 : 14),
            Text(title,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: 5),
            Text(message,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(color: ink)),
          ]),
        ),
      ),
    );
  }
}
