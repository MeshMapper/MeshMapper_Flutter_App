import 'package:flutter/foundation.dart'
    show kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/app_state_provider.dart';
import '../services/server_config.dart';
import '../utils/constants.dart';
import 'settings/about_settings_page.dart';
import 'settings/account_settings_page.dart';
import 'settings/api_endpoints_settings_page.dart';
import 'settings/close_app_tile.dart';
import 'settings/data_settings_page.dart';
import 'settings/developer_settings_page.dart';
import 'settings/general_settings_page.dart';
import 'settings/installation_status_page.dart';
import 'settings/map_settings_page.dart';
import 'settings/settings_section_card.dart';
import 'settings/support_kofi_tile.dart';
import 'settings/wardriving_settings_page.dart';
import 'watch_diagnostics_screen.dart';

/// Settings tab: one row per settings folder, each opening its own page,
/// the Ko-fi link above About & Support (not iOS), and Close App at the
/// bottom on Android.
///
/// The folder pages live in `settings/`. This screen only decides which rows
/// to show; every tile, dialog and platform gate lives on the page it belongs
/// to.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    final isAutoMode = appState.autoPingEnabled;

    final accountSubtitle = appState.isPortalLoggedIn
        ? (appState.portalAccount?.displayName ?? 'Check sign-in status')
        : 'Sign in to link your radios';
    final aboutSubtitle = ServerConfig.isAlpha
        ? (kIsWeb
            ? 'Alpha version and help'
            : 'Alpha version, help, debug logs')
        : kIsWeb
            ? 'Version ${AppConstants.appVersion}, feedback'
            : 'Version ${AppConstants.appVersion}, feedback, debug logs';
    // The background location setting is iOS-only and the exit options are
    // Android-only, so the web build has neither.
    const appearance =
        ServerConfig.isAlpha ? 'Theme, color accessibility' : 'Appearance';
    final generalSubtitle = kIsWeb
        ? '$appearance, sounds'
        : defaultTargetPlatform == TargetPlatform.iOS
            ? '$appearance, sounds, background location'
            : '$appearance, sounds, exit options';

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        title: const Text('Settings', style: TextStyle(fontSize: 18)),
        automaticallyImplyLeading: false,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
        children: [
          if (isAutoMode) const AutoPingLockBanner(),
          SettingsSectionCard(children: [
            _FolderTile(
              icon: Icons.tune,
              title: 'General',
              subtitle: generalSubtitle,
              builder: (_) => const GeneralSettingsPage(),
            ),
            _FolderTile(
              icon: Icons.map_outlined,
              title: 'Map',
              subtitle: 'Map tiles, coverage overlay, markers',
              builder: (_) => const MapSettingsPage(),
            ),
            _FolderTile(
              icon: Icons.cell_tower,
              title: 'Wardriving',
              subtitle: ServerConfig.isAlpha
                  ? 'Trace Mode, CARpeaters and radio settings'
                  : 'Auto-ping, privacy, CARpeater filter, modes, radio',
              builder: (_) => const WardrivingSettingsPage(),
            ),
            _FolderTile(
              icon: Icons.storage,
              title: 'Data',
              subtitle: ServerConfig.isAlpha
                  ? 'Uploads, offline sessions, API endpoints'
                  : 'Queued pings, map markers, offline sessions',
              builder: (_) => const DataSettingsPage(),
            ),
            if (!ServerConfig.isAlpha)
              _FolderTile(
                icon: Icons.cloud_outlined,
                title: 'API Endpoints',
                subtitle: 'MeshMapper and custom endpoints',
                builder: (_) => const ApiEndpointsSettingsPage(),
              ),
            // Visibility is one-way on purpose: after an unpair the row
            // stays reachable, because that failure is when it is most useful.
            if (appState.shouldShowWatchDiagnostics)
              _FolderTile(
                icon: Icons.watch_outlined,
                title: 'Apple Watch',
                subtitle: ServerConfig.isAlpha
                    ? 'Pairing and sync status'
                    : 'Inspect pairing and delivery state',
                builder: (_) =>
                    WatchDiagnosticsScreen(bridge: appState.watchBridge),
              ),
          ]),
          // These mobile pages open independently, even when signed out.
          if (!kIsWeb || ServerConfig.isAlpha)
            SettingsSectionCard(title: 'Account & Access', children: [
              if (!kIsWeb)
                _FolderTile(
                  icon: Icons.account_circle_outlined,
                  title: 'MeshMapper Account',
                  subtitle: ServerConfig.isDev
                      ? 'Development · $accountSubtitle'
                      : accountSubtitle,
                  builder: (_) => const AccountSettingsPage(),
                ),
              if (ServerConfig.isAlpha)
                ExpansionTile(
                  leading: const Icon(Icons.visibility_outlined),
                  title: const Text('Profile Visibility'),
                  subtitle: Text(appState.preferences.anonymousMode
                      ? 'Unavailable in Alpha · Radio alias enabled'
                      : 'Unavailable in this Alpha'),
                  children: const [
                    Padding(
                      padding: EdgeInsets.fromLTRB(16, 4, 16, 8),
                      child: Text('This build cannot check or change who sees '
                          'your profile and rankings. The radio setting below '
                          'does not make your profile private.'),
                    ),
                    RadioNameSwitch(),
                  ],
                ),
              if (!kIsWeb)
                _FolderTile(
                  icon: Icons.verified_outlined,
                  title: InstallationStatusPage.title,
                  subtitle: installationStatus(appState.grants),
                  builder: (_) => const InstallationStatusPage(),
                ),
            ]),
          // Ko-fi link above About & Support. Hidden on iOS: external
          // donation links break Apple guideline 3.1.1.
          if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS)
            const SettingsSectionCard(children: [SupportKofiTile()]),
          SettingsSectionCard(children: [
            _FolderTile(
              icon: Icons.info_outline,
              title: 'About & Support',
              subtitle: aboutSubtitle,
              builder: (_) => const AboutSettingsPage(),
            ),
            // Unlocked by tapping the version seven times on About & Support.
            if (appState.developerModeEnabled)
              _FolderTile(
                icon: Icons.developer_mode,
                title: 'Developer Tools',
                subtitle: 'GPS simulator',
                builder: (_) => const DeveloperSettingsPage(),
              ),
          ]),
          // iOS does not let an app exit itself, and the web build cannot.
          if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)
            const SettingsSectionCard(children: [CloseAppTile()]),
        ],
      ),
    );
  }
}

/// One row on the Settings tab that opens a folder page.
class _FolderTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final WidgetBuilder builder;

  const _FolderTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.builder,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute(builder: builder),
      ),
    );
  }
}
