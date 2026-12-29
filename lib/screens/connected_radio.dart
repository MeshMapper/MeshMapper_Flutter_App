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
  final String name, hardware, power;
  final String? version, platform;
  final VoidCallback? editPower;
  final ValueChanged<String> explainAuth;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final signal = colors.brightness == Brightness.dark
        ? const Color(0xFF5EE2BC)
        : const Color(0xFF047857);
    final prefs = app.preferences;
    final antenna = !prefs.externalAntennaSet
        ? 'Set antenna'
        : prefs.externalAntenna
            ? 'In the open'
            : 'Enclosed';
    final powerMode = prefs.autoPowerSet
        ? 'Auto'
        : prefs.powerLevelSet && app.deviceModel != null
            ? 'Override'
            : null;
    final transport = switch (app.selectedTransport) {
      TransportType.ble => 'Bluetooth',
      TransportType.tcp => 'TCP',
      TransportType.usbSerial => 'USB',
    };
    final specs =
        [hardware, version, platform].nonNulls.where((s) => s.isNotEmpty);
    final config = app.radioConfigDisplay?.split(' · ') ?? [];
    final key = app.devicePublicKey;
    final auth = app.offlineMode ? null : app.authType;
    final restriction = app.offlineMode
        ? null
        : app.mappingRestriction ??
            (app.listeningOnly
                ? 'Listening only. Mapping pings are paused.'
                : null);

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 20),
        child: Row(children: [
          CustomPaint(
              size: const Size.square(68), painter: _RadioGlyph(signal)),
          const SizedBox(width: 14),
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Text('Connected via $transport',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: signal)),
                const SizedBox(height: 2),
                Text(name,
                    style: const TextStyle(
                        fontSize: 21,
                        height: 1.25,
                        letterSpacing: -0.35,
                        fontWeight: FontWeight.w600)),
                const SizedBox(height: 3),
                Text(specs.join('  ·  '),
                    style: TextStyle(
                        fontSize: 13, color: colors.onSurfaceVariant)),
              ])),
        ]),
      ),
      if (restriction != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: Text(restriction, style: TextStyle(color: colors.error)),
        ),
      Material(
        color: colors.surface,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: Column(children: [
          _RadioRow(
              icon: Icons.settings_input_antenna,
              title: 'Antenna position',
              value: antenna,
              onTap: () => showAntennaPositionPicker(context, app)),
          Divider(height: 1, indent: 48, color: colors.outline),
          _RadioRow(
              icon: Icons.bolt_outlined,
              title: 'Reported power',
              value: powerMode == null ? power : '$power · $powerMode',
              onTap: editPower),
          if (config.isNotEmpty || key != null || auth != null) ...[
            Divider(height: 1, indent: 48, color: colors.outline),
            ExpansionTile(
              shape: const Border(),
              collapsedShape: const Border(),
              tilePadding: const EdgeInsets.symmetric(horizontal: 14),
              minTileHeight: 54,
              iconColor: colors.onSurfaceVariant,
              collapsedIconColor: colors.onSurfaceVariant,
              textColor: colors.onSurface,
              title: _RadioLabel(Icons.tune, 'Radio details',
                  config.isEmpty ? '' : config.first),
              children: [
                if (config.length > 1)
                  _RadioRow(
                      title: 'Modulation', value: config.skip(1).join(' · ')),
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
        ]),
      ),
    ]);
  }
}

class _RadioRow extends StatelessWidget {
  const _RadioRow(
      {this.icon,
      required this.title,
      required this.value,
      this.action = Icons.chevron_right,
      this.onTap});
  final String title, value;
  final IconData? icon;
  final IconData action;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        constraints: BoxConstraints(minHeight: icon == null ? 48 : 54),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(children: [
          Expanded(child: _RadioLabel(icon, title, value)),
          if (onTap != null) ...[
            SizedBox(width: icon == null ? 6 : 16),
            Icon(action,
                size: icon == null ? 20 : 24,
                color: Theme.of(context).colorScheme.onSurfaceVariant),
          ],
        ]),
      ),
    );
  }
}

class _RadioLabel extends StatelessWidget {
  const _RadioLabel(this.icon, this.title, this.value);
  final String title, value;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final label = Text(title,
        style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w500,
            color: colors.onSurface));
    final detail = Text(value,
        style: TextStyle(fontSize: 14, color: colors.onSurfaceVariant));
    return Row(children: [
      if (icon != null) ...[
        Icon(icon, size: 21, color: colors.onSurfaceVariant),
        const SizedBox(width: 12),
      ],
      Expanded(child: LayoutBuilder(builder: (context, constraints) {
        if (constraints.maxWidth <
            MediaQuery.textScalerOf(context).scale(255)) {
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

/// The companion's antenna and screen sit inside two radiating rings.
class _RadioGlyph extends CustomPainter {
  const _RadioGlyph(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const center = Offset(34, 34);
    final paint = Paint()..color = color.withValues(alpha: .08);
    canvas.drawCircle(center, 33, paint);
    paint
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1
      ..color = color.withValues(alpha: .24);
    canvas.drawCircle(center, 33, paint);
    canvas.drawCircle(center, 26, paint);
    paint
      ..strokeWidth = 2.2
      ..color = color;
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(23, 23, 22, 29), const Radius.circular(4)),
        paint);
    canvas.drawLine(const Offset(28, 14), const Offset(28, 23), paint);
    canvas.drawLine(const Offset(39, 20), const Offset(39, 23), paint);
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(28, 29, 12, 7), const Radius.circular(1)),
        paint);
    for (double x = 30; x <= 38; x += 4) {
      canvas.drawLine(Offset(x, 42), Offset(x, 46), paint);
    }
  }

  @override
  bool shouldRepaint(_RadioGlyph oldDelegate) => color != oldDelegate.color;
}
