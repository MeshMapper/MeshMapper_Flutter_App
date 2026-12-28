import 'package:flutter/material.dart';

import '../../services/server_config.dart';

/// Rounded card grouping related settings tiles, with an optional header.
///
/// Folder pages whose single card would repeat the page title leave [title]
/// null; pages with several cards keep the section titles as headers.
class SettingsSectionCard extends StatelessWidget {
  final String? title;
  final List<Widget> children;

  const SettingsSectionCard({super.key, this.title, required this.children});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (title != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Text(
              title!,
              style: theme.textTheme.titleSmall?.copyWith(
                color: ServerConfig.isAlpha
                    ? (dark ? const Color(0xFF34D399) : const Color(0xFF047857))
                    : colors.primary,
                fontWeight: FontWeight.bold,
              ),
            ),
          )
        else
          const SizedBox(height: 4),
        ...children,
        const SizedBox(height: 4),
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: !ServerConfig.isAlpha
            ? content
            : ListTileTheme.merge(
                contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                horizontalTitleGap: 12,
                minLeadingWidth: 24,
                minVerticalPadding: 9,
                visualDensity: const VisualDensity(vertical: -1),
                iconColor: colors.onSurfaceVariant,
                titleTextStyle: theme.textTheme.bodyLarge?.copyWith(
                    color: colors.onSurface,
                    fontWeight: FontWeight.w500,
                    letterSpacing: 0,
                    height: 1.28),
                subtitleTextStyle: theme.textTheme.bodyMedium?.copyWith(
                    color: colors.onSurfaceVariant,
                    letterSpacing: 0,
                    height: 1.32),
                child: content,
              ),
      ),
    );
  }
}

/// Amber notice shown while auto-ping has some settings locked.
///
/// Shown on the Settings tab and on every folder page that holds locked tiles.
class AutoPingLockBanner extends StatelessWidget {
  const AutoPingLockBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.amber.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.amber.withValues(alpha: 0.3)),
        ),
        child: const Row(
          children: [
            Icon(Icons.lock, size: 16, color: Colors.amber),
            SizedBox(width: 8),
            Expanded(
                child: Text(
              ServerConfig.isAlpha
                  ? 'Some settings are locked during a drive.'
                  : 'Some settings locked during auto-ping',
              style: TextStyle(fontSize: 12, color: Colors.amber),
            )),
          ],
        ),
      ),
    );
  }
}
