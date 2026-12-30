import 'package:flutter/foundation.dart'
    show kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';

import '../../providers/app_state_provider.dart';
import '../../services/server_config.dart';
import '../../widgets/background_location_setup.dart';
import 'map_settings_page.dart' show ColorVisionPage;
import 'settings_section_card.dart';

/// Settings folder: General.
class GeneralSettingsPage extends StatelessWidget {
  const GeneralSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    final prefs = appState.preferences;

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        title: const Text('General', style: TextStyle(fontSize: 18)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
        children: [
          if (ServerConfig.isAlpha)
            SettingsSectionCard(title: 'Appearance', children: [
              _ChoiceRow(
                title: 'Theme',
                selected: prefs.themeMode,
                options: const [
                  (
                    'system',
                    'System',
                    Icons.brightness_auto,
                    'Follow your device appearance'
                  ),
                  ('light', 'Light', Icons.light_mode, null),
                  ('dark', 'Dark', Icons.dark_mode, null),
                ],
                onChanged: appState.setThemeMode,
              ),
              ListTile(
                leading: const Icon(Icons.visibility),
                title: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  children: [
                    const Text('Color Accessibility'),
                    Text(ColorVisionPage.labelFor(prefs.colorVisionType),
                        style: Theme.of(context).textTheme.labelLarge?.copyWith(
                              color: Theme.of(context).colorScheme.onSurfaceVariant,
                              fontWeight: FontWeight.bold,
                            )),
                  ],
                ),
                subtitle: const Text('Adjust colors for color blindness.'),
                trailing: const Icon(Icons.chevron_right, size: 20),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(builder: (_) => ColorVisionPage(prefs)),
                ),
              ),
              _ChoiceRow(
                title: 'Units',
                selected: prefs.unitSystem,
                options: const [
                  (
                    'metric',
                    'Metric',
                    Icons.straighten,
                    'Kilometres and metres'
                  ),
                  ('imperial', 'Imperial', Icons.square_foot, 'Miles and feet'),
                ],
                onChanged: appState.setUnitSystem,
              ),
            ])
          else
            SettingsSectionCard(title: 'Appearance', children: [
              SwitchListTile(
                secondary: Icon(
                  prefs.themeMode == 'dark'
                      ? Icons.dark_mode
                      : Icons.light_mode,
                ),
                title: const Text('Theme'),
                subtitle: Text(
                    prefs.themeMode == 'dark' ? 'Dark mode' : 'Light mode'),
                value: prefs.themeMode == 'dark',
                onChanged: (isDark) {
                  appState.setThemeMode(isDark ? 'dark' : 'light');
                },
              ),
              SwitchListTile(
                secondary: Icon(
                  prefs.isImperial ? Icons.square_foot : Icons.straighten,
                ),
                title: const Text('Units'),
                subtitle: Text(
                    prefs.isImperial ? 'Imperial (mi, ft)' : 'Metric (km, m)'),
                value: prefs.isImperial,
                onChanged: (isImperial) {
                  appState.setUnitSystem(isImperial ? 'imperial' : 'metric');
                },
              ),
            ]),

          if (ServerConfig.isAlpha)
            const _IndependentSounds()
          else
            SettingsSectionCard(title: 'Sounds', children: [
              SwitchListTile(
                secondary: Icon(appState.isSoundEnabled
                    ? Icons.volume_up
                    : Icons.volume_off),
                title: const Text('Sound Notifications'),
                subtitle: Text(appState.isSoundEnabled
                    ? 'Plays on ping events'
                    : 'Silent'),
                value: appState.isSoundEnabled,
                onChanged: (_) => appState.toggleSoundEnabled(),
              ),
              if (appState.isSoundEnabled) ...[
                SwitchListTile(
                  secondary: const SizedBox(width: 24),
                  title: const Text('Ping Sent'),
                  subtitle:
                      const Text('Sound when TX ping or discovery is sent'),
                  value: appState.isTxSoundEnabled,
                  onChanged: (value) => appState.setTxSoundEnabled(value),
                ),
                SwitchListTile(
                  secondary: const SizedBox(width: 24),
                  title: const Text('Response Received'),
                  subtitle:
                      const Text('Sound when repeater echo or RX is received'),
                  value: appState.isRxSoundEnabled,
                  onChanged: (value) => appState.setRxSoundEnabled(value),
                ),
                SwitchListTile(
                  secondary: const SizedBox(width: 24),
                  title: const Text('Disconnect Alert'),
                  subtitle: const Text(
                    'Triple beep when an automatic mode stops unexpectedly, '
                    'such as when your radio disconnects',
                  ),
                  value: appState.isDisconnectAlertEnabled,
                  onChanged: (value) =>
                      appState.setDisconnectAlertEnabled(value),
                ),
              ],
            ]),

          // Only iOS has a background location permission to manage. Android
          // keeps GPS running through the session service, which needs none,
          // and the web build cannot hold the permission.
          if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS)
            SettingsSectionCard(title: 'Location', children: [
              _BackgroundModeToggle(appState: appState),
            ]),

          // Live Activities are iOS-only, so the switch would be inert
          // anywhere else.
          if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS)
            SettingsSectionCard(title: 'Live Activity', children: [
              SwitchListTile(
                secondary: const Icon(Icons.badge),
                title: const Text(ServerConfig.isAlpha
                    ? 'Show Repeater Names'
                    : 'Repeater Names on Live Activity'),
                subtitle: Text(prefs.liveActivityShowNames
                    ? 'Named rows on CarPlay and watch'
                    : 'Compact grid fits more repeaters'),
                value: prefs.liveActivityShowNames,
                onChanged: (value) {
                  appState.updatePreferences(
                      prefs.copyWith(liveActivityShowNames: value));
                },
              ),
            ]),

          // Exit Options (Android only). The Close App button itself sits on
          // the Settings tab.
          if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)
            SettingsSectionCard(title: 'Exit', children: [
              SwitchListTile(
                secondary: const Icon(Icons.exit_to_app),
                title: const Text('Close App After Disconnect'),
                subtitle:
                    const Text('Automatically exit the app when disconnecting'),
                value: prefs.closeAppAfterDisconnect,
                onChanged: (value) =>
                    appState.setCloseAppAfterDisconnect(value),
              ),
            ]),
        ],
      ),
    );
  }
}

class _ChoiceRow extends StatelessWidget {
  final String title;
  final String selected;
  final List<(String, String, IconData, String?)> options;
  final ValueChanged<String> onChanged;

  const _ChoiceRow({
    required this.title,
    required this.selected,
    required this.options,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final current = options.firstWhere((option) => option.$1 == selected,
        orElse: () => options.first);
    return ListTile(
      leading: Icon(current.$3),
      title: Text(title),
      trailing: _SelectionLabel(current.$2),
      onTap: () => showModalBottomSheet<void>(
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
                  title: Text(title,
                      style: Theme.of(context).textTheme.titleLarge),
                  trailing: const CloseButton(),
                ),
                RadioGroup<String>(
                  groupValue: current.$1,
                  onChanged: (value) {
                    if (value != null && value != selected) onChanged(value);
                    Navigator.pop(context);
                  },
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final (value, label, icon, detail) in options)
                        RadioListTile<String>(
                          controlAffinity: ListTileControlAffinity.trailing,
                          secondary: Icon(icon),
                          title: Text(label),
                          subtitle: detail == null ? null : Text(detail),
                          value: value,
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SelectionLabel extends StatelessWidget {
  final String label;
  final bool status;
  final bool action;

  const _SelectionLabel(this.label, {this.status = false, this.action = false});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label,
            style: (status
                    ? theme.textTheme.labelSmall
                    : theme.textTheme.labelLarge)
                ?.copyWith(
              color: action
                  ? theme.colorScheme.primary
                  : theme.colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.bold,
            )),
        const SizedBox(width: 4),
        Icon(status ? Icons.chevron_right : Icons.arrow_drop_down, size: 20),
      ],
    );
  }
}

enum _Sound { ping, response, disconnect }

class _IndependentSounds extends StatefulWidget {
  const _IndependentSounds();

  @override
  State<_IndependentSounds> createState() => _IndependentSoundsState();
}

class _IndependentSoundsState extends State<_IndependentSounds> {
  bool _saving = false;

  Future<void> _change(AppStateProvider app, _Sound sound, bool enabled) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      if (!app.isSoundEnabled) {
        // The old master may hide enabled sounds. Only the sound selected
        // by the user should start playing when leaving a muted state.
        await app.setTxSoundEnabled(sound == _Sound.ping);
        await app.setRxSoundEnabled(sound == _Sound.response);
        await app.setDisconnectAlertEnabled(sound == _Sound.disconnect);
        await app.setSoundEnabled(true);
      } else {
        switch (sound) {
          case _Sound.ping:
            await app.setTxSoundEnabled(enabled);
          case _Sound.response:
            await app.setRxSoundEnabled(enabled);
          case _Sound.disconnect:
            await app.setDisconnectAlertEnabled(enabled);
        }
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppStateProvider>();
    return SettingsSectionCard(title: 'Sounds', children: [
      SwitchListTile(
        secondary: const Icon(Icons.cell_tower),
        title: const Text('Ping Sent'),
        subtitle: const Text('When you send a ping or Discovery request'),
        value: app.isSoundEnabled && app.isTxSoundEnabled,
        onChanged: _saving ? null : (value) => _change(app, _Sound.ping, value),
      ),
      SwitchListTile(
        secondary: const Icon(Icons.hearing),
        title: const Text('Response Received'),
        subtitle: const Text('When you hear a reply or other mesh traffic'),
        value: app.isSoundEnabled && app.isRxSoundEnabled,
        onChanged:
            _saving ? null : (value) => _change(app, _Sound.response, value),
      ),
      SwitchListTile(
        secondary: const Icon(Icons.bluetooth_disabled),
        title: const Text('Disconnect Alert'),
        subtitle: const Text('Three beeps if mapping stops unexpectedly'),
        value: app.isSoundEnabled && app.isDisconnectAlertEnabled,
        onChanged:
            _saving ? null : (value) => _change(app, _Sound.disconnect, value),
      ),
    ]);
  }
}

/// Widget for Background Mode toggle (iOS "Always" location permission)
class _BackgroundModeToggle extends StatefulWidget {
  final AppStateProvider appState;

  const _BackgroundModeToggle({required this.appState});

  @override
  State<_BackgroundModeToggle> createState() => _BackgroundModeToggleState();
}

class _BackgroundModeToggleState extends State<_BackgroundModeToggle>
    with WidgetsBindingObserver {
  bool _hasAlwaysPermission = false;
  bool _isLoading = true;
  int _permissionCheck = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _checkPermission();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Re-check permission when app comes back to foreground
    // (user may have changed it in Settings)
    if (state == AppLifecycleState.resumed) {
      _checkPermission();
    }
  }

  Future<void> _checkPermission() async {
    final check = ++_permissionCheck;
    if (ServerConfig.isAlpha && !_isLoading) {
      setState(() => _isLoading = true);
    }
    final hasPermission = await widget.appState.hasAlwaysLocationPermission();
    if (mounted && (!ServerConfig.isAlpha || check == _permissionCheck)) {
      setState(() {
        _hasAlwaysPermission = hasPermission;
        _isLoading = false;
      });
    }
  }

  Future<void> _requestPermission() async {
    setState(() => _isLoading = true);
    await setUpBackgroundLocation(context, widget.appState);
    if (mounted) await _checkPermission();
  }

  void _showDisableDialog() {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Disable Background Location'),
        content: const Text(
          'Background location can only be disabled through your device\'s Settings app.\n\n'
          'Go to Settings > Location and change permission to "While Using" or "Never".',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              Geolocator.openAppSettings();
            },
            child: const Text('Open Settings'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (ServerConfig.isAlpha) {
      return ListTile(
        leading: Icon(Icons.location_on,
            color: _hasAlwaysPermission
                ? Theme.of(context).colorScheme.primary
                : null),
        title: const Text('Background Location'),
        subtitle: _hasAlwaysPermission || _isLoading
            ? null
            : const Text('Required for background mapping'),
        trailing: _isLoading
            ? const Text('Checking…')
            : _SelectionLabel(_hasAlwaysPermission ? 'Allowed' : 'Set Up',
                status: true, action: !_hasAlwaysPermission),
        onTap: _isLoading
            ? null
            : _hasAlwaysPermission
                ? Geolocator.openAppSettings
                : _requestPermission,
      );
    }
    return SwitchListTile(
      secondary: Icon(
        Icons.location_on,
        color: _hasAlwaysPermission ? Colors.green : null,
      ),
      title: const Text('Background Location'),
      subtitle: Text(
        _hasAlwaysPermission
            ? 'Location tracking works in background'
            : 'Enable for background wardriving',
      ),
      value: _hasAlwaysPermission,
      onChanged: _isLoading
          ? null
          : (value) {
              if (value) {
                _requestPermission();
              } else {
                // Can't revoke - direct to settings
                _showDisableDialog();
              }
            },
    );
  }
}
