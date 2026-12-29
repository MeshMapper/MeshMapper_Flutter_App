import 'package:flutter/material.dart';

import '../services/server_config.dart';
import '../utils/slots_chip.dart';

/// Card displaying regional configuration (zone + channels)
/// Shows the current zone and RX channels available for monitoring
class RegionalConfigCard extends StatelessWidget {
  final String? zoneName;
  final String? zoneCode;

  /// Full code of the region group the zone belongs to, or null when the
  /// zone stands alone. The compact card shows it beside the member
  /// [zoneCode] in a Region row.
  final String? groupCode;
  final List<String> channels;
  final String? scope;
  final bool canChooseScope;
  final String? personalScope;
  final bool isOfflineMode;
  final bool compact;
  final SlotsChipState? slots;
  final VoidCallback? explainFloods;

  const RegionalConfigCard({
    super.key,
    this.zoneName,
    this.zoneCode,
    this.groupCode,
    this.channels = const [],
    this.scope,
    this.canChooseScope = false,
    this.personalScope,
    this.isOfflineMode = false,
    this.compact = false,
    this.slots,
    this.explainFloods,
  });

  @override
  Widget build(BuildContext context) {
    if (compact) {
      if (ServerConfig.isAlpha) return _buildAlpha(context);
      return _buildCompact(context);
    }

    // When offline mode is enabled, show "-" for zone fields
    final displayZoneName =
        isOfflineMode ? '-' : (zoneName ?? 'Not configured');
    final displayZoneCode = isOfflineMode ? '-' : zoneCode;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header
            Row(
              children: [
                Icon(
                  isOfflineMode ? Icons.cloud_off : Icons.public,
                  color: isOfflineMode
                      ? Colors.orange
                      : Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Text(
                  'Regional Configuration',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                ),
                if (isOfflineMode) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.orange,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: const Text(
                      'OFFLINE',
                      style: TextStyle(
                        fontSize: 9,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const Divider(height: 24),

            // Zone info
            _buildInfoRow(context, Icons.location_on, 'Zone', displayZoneName,
                isOffline: isOfflineMode),
            const SizedBox(height: 8),
            _buildInfoRow(context, Icons.flight, 'IATA', displayZoneCode ?? '-',
                isOffline: isOfflineMode),
            const SizedBox(height: 12),

            // Scope
            _buildInfoRow(
              context,
              Icons.filter_alt,
              'Scope',
              isOfflineMode ? '-' : (scope ?? 'Radio default'),
              isOffline: isOfflineMode,
            ),
            const SizedBox(height: 12),

            // Channels header
            _buildInfoRow(context, Icons.tag, 'Receive filters', null),
            const SizedBox(height: 8),

            // Channel chips - show Public and #wardriving when offline
            Padding(
              padding: const EdgeInsets.only(left: 26),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _buildChannelChip(context, 'Public', isDefault: true),
                  _buildChannelChip(context, '#wardriving', isDefault: true),
                  if (!isOfflineMode)
                    ...channels.map((c) => _buildChannelChip(context, c)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAlpha(BuildContext context) {
    final theme = Theme.of(context);
    final fixed = !isOfflineMode && scope != null;
    final label = isOfflineMode
        ? 'Offline'
        : fixed
            ? '#$scope'
            : !canChooseScope
                ? 'Unavailable'
                : personalScope != null
                    ? '#$personalScope'
                    : 'Choose in Advanced';
    final colors = theme.colorScheme;
    final muted = TextStyle(fontSize: 14, color: colors.onSurfaceVariant);
    final disabled = slots?.kind == SlotsChipKind.floodOff;
    final filters = {'Public', '#wardriving', if (!isOfflineMode) ...channels};
    final location = isOfflineMode ? null : zoneName;
    final codes = [groupCode, zoneCode].nonNulls.toList();
    final showSlots = !isOfflineMode && slots != null &&
        slots!.kind != SlotsChipKind.unknown;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 10),
          child: Text('Regional configuration',
              style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600, letterSpacing: -0.2)),
        ),
        Material(
          color: colors.surface,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!isOfflineMode && (location != null || codes.isNotEmpty)) ...[
                  SizedBox(
                    width: double.infinity,
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 10,
                      runSpacing: 6,
                      children: [
                        if (location != null)
                          Row(mainAxisSize: MainAxisSize.min, children: [
                            Icon(Icons.location_on_outlined, size: 20,
                                color: colors.onSurfaceVariant),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(location, style: const TextStyle(
                                  fontSize: 15, fontWeight: FontWeight.w600)),
                            ),
                          ]),
                        Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 3,
                          children: [
                            for (final code in codes) ...[
                              if (code != codes.first)
                                Icon(Icons.chevron_right, size: 16,
                                    color: colors.onSurfaceVariant),
                              Text(code, style: muted.copyWith(
                                  fontWeight: FontWeight.w600)),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                  Divider(height: 26, color: colors.outline),
                ],
                Row(children: [
                  const Expanded(child: Text('Wardriving scope')),
                  Expanded(child: Text(label, textAlign: TextAlign.end,
                      style: const TextStyle(fontWeight: FontWeight.w600))),
                  if (fixed) ...[
                    const SizedBox(width: 5),
                    Icon(Icons.lock_outline, size: 16, color: colors.onSurfaceVariant,
                        semanticLabel: zoneCode == null ? 'Set by your region' : 'Set by $zoneCode'),
                  ],
                ]),
                if (showSlots)
                  InkWell(
                    onTap: disabled ? explainFloods : null,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: disabled ? 48 : 42),
                      child: Row(children: [
                        const Expanded(child: Text('Flood slots')),
                        Expanded(child: Text(slots!.label,
                            textAlign: TextAlign.end, style: muted)),
                        if (disabled) ...[
                          const SizedBox(width: 6),
                          Icon(Icons.info_outline, size: 18, color: colors.onSurfaceVariant),
                        ],
                      ]),
                    ),
                  ),
                if (!showSlots) const SizedBox(height: 14),
                const Text('Receive filters'),
                const SizedBox(height: 7),
                Wrap(spacing: 12, runSpacing: 4, children: [
                  for (final filter in filters) Text(filter, style: muted),
                ]),
                if (isOfflineMode) ...[
                  const SizedBox(height: 12),
                  Text('Drives are saved on this device for later upload to MeshMapper Development.',
                      style: muted),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// Compact mode: "Regional Settings" header, scope row, channel chips
  Widget _buildCompact(BuildContext context) {
    final displayZone = isOfflineMode ? null : zoneName;
    final displayScope = isOfflineMode ? '-' : (scope ?? 'Radio default');

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header
            Row(
              children: [
                Icon(
                  Icons.public,
                  size: 18,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Text(
                  'Regional Settings',
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
                const Spacer(),
                if (displayZone != null)
                  Text(
                    displayZone,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
              ],
            ),
            const SizedBox(height: 10),

            // Region row: the group's full code and the member zone
            if (!isOfflineMode && groupCode != null) ...[
              _buildCompactRow(context, 'Region', [
                _buildChannelChip(context, groupCode!, isDefault: true),
                if (zoneCode != null) _buildChannelChip(context, zoneCode!),
              ]),
              const SizedBox(height: 8),
            ],

            // Scope row
            _buildCompactRow(context, 'Scope', [
              _buildChannelChip(context, displayScope, isDefault: true),
            ]),
            const SizedBox(height: 8),

            // Channels row
            _buildCompactRow(context, 'RX filters', [
              _buildChannelChip(context, 'Public', isDefault: true),
              _buildChannelChip(context, '#wardriving', isDefault: true),
              if (!isOfflineMode)
                ...channels.map((c) => _buildChannelChip(context, c)),
            ]),
          ],
        ),
      ),
    );
  }

  /// Compact labeled row: small label on left, chips on right
  Widget _buildCompactRow(
      BuildContext context, String label, List<Widget> chips) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 70,
          child: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
        Expanded(
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: chips,
          ),
        ),
      ],
    );
  }

  Widget _buildInfoRow(
      BuildContext context, IconData icon, String label, String? value,
      {bool isOffline = false}) {
    return Row(
      children: [
        Icon(icon, size: 18, color: isOffline ? Colors.orange : Colors.grey),
        const SizedBox(width: 8),
        Text(label, style: const TextStyle(fontWeight: FontWeight.w500)),
        if (value != null) ...[
          const SizedBox(width: 8),
          Expanded(
            child: Text(value,
                style: TextStyle(
                  color: isOffline
                      ? Colors.orange.shade700
                      : Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.7),
                )),
          ),
        ],
      ],
    );
  }

  Widget _buildChannelChip(BuildContext context, String name,
      {bool isDefault = false}) {
    // Public channel doesn't use # prefix; scope/plain values pass through as-is
    final displayName =
        name == 'Public' ? name : (name.startsWith('#') ? name : '#$name');
    // If it doesn't look like a channel name, show raw value (e.g. scope "Global")
    final isChannel = name.startsWith('#') || name == 'Public';
    final label = isChannel ? displayName : name;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: isDefault
            ? Colors.grey.withValues(alpha: 0.15)
            : Theme.of(context).colorScheme.primaryContainer,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isDefault
              ? Colors.grey.withValues(alpha: 0.4)
              : Theme.of(context).colorScheme.primary.withValues(alpha: 0.4),
        ),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w500,
          color: isDefault
              ? Colors.grey
              : Theme.of(context).colorScheme.onPrimaryContainer,
        ),
      ),
    );
  }
}
