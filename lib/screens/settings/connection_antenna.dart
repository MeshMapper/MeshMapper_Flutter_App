import 'package:flutter/material.dart';

import '../../providers/app_state_provider.dart';

/// Record the antenna placement for this companion without starting a drive.
Future<void> showAntennaPositionPicker(
    BuildContext context, AppStateProvider app) async {
  if (!app.isConnected) return;
  final radio = app.devicePublicKey;
  final name = app.displayDeviceName;
  final prefs = app.preferences;
  final choice = await showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (context) => SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text('Where’s the antenna?',
                  style: Theme.of(context).textTheme.titleLarge),
              trailing: const CloseButton(),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(name == null
                    ? 'Recorded with each ping.'
                    : 'Saved for $name and recorded with each ping.'),
              ),
            ),
            const SizedBox(height: 8),
            RadioGroup<bool>(
              groupValue:
                  prefs.externalAntennaSet ? prefs.externalAntenna : null,
              onChanged: (value) => Navigator.pop(context, value),
              child: const Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  RadioListTile<bool>(
                    controlAffinity: ListTileControlAffinity.trailing,
                    value: true,
                    secondary: Icon(Icons.settings_input_antenna),
                    title: Text('In the open'),
                    subtitle: Text('On the roof or carried while walking'),
                  ),
                  RadioListTile<bool>(
                    controlAffinity: ListTileControlAffinity.trailing,
                    value: false,
                    secondary: Icon(Icons.directions_car_outlined),
                    title: Text('Enclosed'),
                    subtitle: Text('Inside a car or a metal enclosure'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    ),
  );
  if (!context.mounted ||
      choice == null ||
      !app.isConnected ||
      app.devicePublicKey != radio ||
      app.displayDeviceName != name) {
    return;
  }
  app.updatePreferences(app.preferences
      .copyWith(externalAntenna: choice, externalAntennaSet: true));
}

class ConnectionAntennaRow extends StatelessWidget {
  const ConnectionAntennaRow({super.key, required this.app});

  final AppStateProvider app;

  @override
  Widget build(BuildContext context) {
    final prefs = app.preferences;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      minLeadingWidth: 24,
      leading: const Icon(Icons.settings_input_antenna),
      title: const Text('Antenna position'),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        Text(!prefs.externalAntennaSet
            ? 'Set antenna'
            : prefs.externalAntenna
                ? 'In the open'
                : 'Enclosed'),
        const Icon(Icons.chevron_right, size: 18),
      ]),
      onTap: () => showAntennaPositionPicker(context, app),
    );
  }
}
