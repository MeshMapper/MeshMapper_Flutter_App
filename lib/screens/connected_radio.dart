import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/connection_state.dart';
import '../providers/app_state_provider.dart';
import 'settings/connection_antenna.dart';

/// Companion identity and reporting controls on the Alpha Connection tab.
class ConnectedRadio extends StatelessWidget {
  const ConnectedRadio({
    super.key,
    required this.app,
    required this.name,
    required this.hardware,
    required this.version,
    required this.platform,
    required this.power,
    required this.editPower,
    required this.explainAuth,
  });

  final AppStateProvider app;
  final String name, power;
  final Widget hardware;
  final Widget? version, platform;
  final VoidCallback? editPower;
  final ValueChanged<String> explainAuth;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final red = colors.brightness == Brightness.dark
        ? const Color(0xFFFF8989)
        : const Color(0xFFB91C1C);
    final prefs = app.preferences;
    final powerMode = prefs.autoPowerSet
        ? 'Auto'
        : prefs.powerLevelSet && app.deviceModel != null
            ? 'Override'
            : null;
    final (icon, transport) = switch (app.selectedTransport) {
      TransportType.ble => (Icons.bluetooth_connected, 'Bluetooth'),
      TransportType.tcp => (Icons.lan, 'TCP'),
      TransportType.usbSerial => (Icons.usb, 'USB'),
    };
    final config = app.radioConfigDisplay?.split(' · ') ?? [];
    final key = app.devicePublicKey;
    final auth = app.offlineMode ? null : app.authType;
    final restriction = app.offlineMode
        ? null
        : app.mappingRestriction ??
            (app.listeningOnly
                ? 'Listening only. Mapping pings are paused.'
                : null);

    void choose() => showAntennaPositionPicker(context, app);

    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 9),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(icon,
                  semanticLabel: transport, color: Colors.green, size: 21),
              const SizedBox(width: 8),
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    Text(name,
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.w600)),
                    Text('Connected',
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: Colors.green)),
                  ])),
            ]),
            const SizedBox(height: 8),
            Wrap(spacing: 6, runSpacing: 4, children: [
              hardware,
              if (version != null) version!,
              if (platform != null) platform!
            ]),
            if (restriction != null)
              Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child:
                      Text(restriction, style: TextStyle(color: colors.error))),
          ]),
        ),
        if (!prefs.externalAntennaSet)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Material(
              color: colors.error.withValues(alpha: .105),
              shape: RoundedRectangleBorder(
                  side: BorderSide(color: colors.error.withValues(alpha: .58)),
                  borderRadius: BorderRadius.circular(10)),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: choose,
                child: Padding(
                    padding: const EdgeInsets.fromLTRB(11, 9, 8, 9),
                    child: Row(children: [
                      Icon(Icons.warning_amber_rounded, color: red, size: 24),
                      const SizedBox(width: 10),
                      Expanded(
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                            Text('Set antenna position',
                                style: TextStyle(
                                    color: red,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600)),
                            const SizedBox(height: 1),
                            const Text('Required before wardriving',
                                style: TextStyle(fontSize: 13)),
                          ])),
                      Icon(Icons.chevron_right, color: red, size: 22),
                    ])),
              ),
            ),
          )
        else ...[
          Divider(height: 1, indent: 14, endIndent: 14, color: colors.outline),
          _RadioRow(
              icon: Icons.settings_input_antenna,
              title: 'Antenna position',
              value: prefs.externalAntenna ? 'In the open' : 'Enclosed',
              onTap: choose),
          Divider(height: 1, indent: 48, endIndent: 14, color: colors.outline),
        ],
        _RadioRow(
            icon: Icons.bolt,
            title: 'Reported power',
            value: power,
            suffix: powerMode,
            onTap: editPower),
        if (config.isNotEmpty || key != null || auth != null) ...[
          Divider(height: 1, indent: 14, endIndent: 14, color: colors.outline),
          ExpansionTile(
            shape: const Border(),
            collapsedShape: const Border(),
            tilePadding: const EdgeInsets.symmetric(horizontal: 14),
            minTileHeight: 46,
            dense: true,
            iconColor: colors.onSurfaceVariant,
            collapsedIconColor: colors.onSurfaceVariant,
            textColor: colors.onSurface,
            title: _RadioLabel(Icons.radio_outlined, 'Radio details',
                config.isEmpty ? '' : config.first),
            children: [
              if (config.length > 1)
                _RadioRow(
                    title: 'LoRa settings', value: config.skip(1).join(' · ')),
              if (key != null)
                _RadioRow(
                    title: 'Public key',
                    value: key.length <= 16
                        ? key
                        : '${key.substring(0, 8)}…${key.substring(key.length - 8)}',
                    action: Icons.copy_outlined,
                    onTap: () async {
                      await Clipboard.setData(ClipboardData(text: key));
                      if (context.mounted) {
                        ScaffoldMessenger.of(context)
                            .showSnackBar(const SnackBar(
                          behavior: SnackBarBehavior.floating,
                          margin: EdgeInsets.fromLTRB(16, 0, 16, 76),
                          content: Text('Public key copied to clipboard'),
                          duration: Duration(seconds: 2),
                        ));
                      }
                    }),
              if (auth != null)
                _RadioRow(
                    title: 'Registered via',
                    value: auth,
                    action: Icons.info_outline,
                    onTap: () => explainAuth(auth)),
            ],
          ),
        ],
        const SizedBox(height: 3),
      ]),
    );
  }
}

class _RadioRow extends StatelessWidget {
  const _RadioRow(
      {this.icon,
      required this.title,
      required this.value,
      this.suffix,
      this.action = Icons.chevron_right,
      this.onTap});
  final String title, value;
  final IconData? icon;
  final String? suffix;
  final IconData action;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        constraints: BoxConstraints(
            minHeight: icon == null ? (onTap == null ? 30 : 40) : 46),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
        child: Row(children: [
          Expanded(child: _RadioLabel(icon, title, value, suffix: suffix)),
          if (onTap != null) ...[
            SizedBox(width: icon == null ? 6 : 16),
            Icon(action,
                size: icon == null ? 16 : 22,
                color: action == Icons.copy_outlined
                    ? Theme.of(context).colorScheme.primary
                    : Theme.of(context).colorScheme.onSurfaceVariant),
          ],
        ]),
      ),
    );
  }
}

class _RadioLabel extends StatelessWidget {
  const _RadioLabel(this.icon, this.title, this.value, {this.suffix});
  final String? suffix;
  final String title, value;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final label = Text(title,
        style: TextStyle(
            fontSize: icon == null ? 14 : 15,
            fontWeight: FontWeight.w500,
            color: colors.onSurface));
    final detail = value == 'API' && icon == null
        ? Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.cloud_done, size: 17, color: Colors.blue.shade400),
            const SizedBox(width: 5),
            Text(value,
                style: TextStyle(fontSize: 14, color: Colors.blue.shade400)),
          ])
        : Text.rich(
            TextSpan(text: value, children: [
              if (suffix != null)
                TextSpan(
                    text: ' $suffix',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: colors.primary)),
            ]),
            style: TextStyle(fontSize: 14, color: colors.onSurfaceVariant));
    return Row(children: [
      if (icon != null) ...[
        Icon(icon, size: 21, color: colors.onSurfaceVariant),
        const SizedBox(width: 12),
      ],
      Expanded(child: LayoutBuilder(builder: (context, constraints) {
        if (constraints.maxWidth <
            MediaQuery.textScalerOf(context).scale(250)) {
          return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [label, if (value.isNotEmpty) detail]);
        }
        return Row(children: [
          label,
          const SizedBox(width: 8),
          Expanded(
              child: Align(alignment: Alignment.centerRight, child: detail))
        ]);
      })),
    ]);
  }
}
