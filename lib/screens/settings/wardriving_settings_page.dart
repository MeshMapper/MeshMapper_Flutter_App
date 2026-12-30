import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/connection_state.dart';
import '../../models/flood_scope.dart';
import '../../services/server_config.dart';
import '../../models/user_preferences.dart';
import '../../providers/app_state_provider.dart';
import '../../utils/ping_symbol.dart';
import '../../widgets/carpeater_report_tile.dart';
import '../../widgets/carpeater_setup_dialog.dart';
import '../../widgets/scope_discovery_firmware_note.dart';
import 'settings_section_card.dart';

enum _Page {
  overview('Wardriving'),
  help('How mapping works'),
  trace('Trace Mode'),
  skip('Auto Skip'),
  carpeaters('CARpeaters'),
  advanced('Advanced');

  const _Page(this.title);
  final String title;
}

/// Settings folder: Wardriving.
class WardrivingSettingsPage extends StatelessWidget {
  const WardrivingSettingsPage({super.key}) : _page = _Page.overview;
  const WardrivingSettingsPage._(this._page);

  final _Page _page;

  void _open(BuildContext context, _Page page) {
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => WardrivingSettingsPage._(page)));
  }

  Widget _overview(BuildContext context, AppStateProvider app) {
    final active = app.currentFloodScope;
    final saved = app.preferences.savedCarpeaters.length;
    return Column(children: [
      SettingsSectionCard(title: 'Mapping', children: [
        ListTile(
          leading: Icon(PingSymbol.discovery.icon,
              color: PingSymbol.discovery.accent(context)),
          title: const Text('How mapping works'),
          subtitle: const Text('Listen and check repeaters and scopes automatically.'),
          trailing: const Icon(Icons.info_outline),
          onTap: () => _open(context, _Page.help),
        ),
        ListTile(
          leading: Icon(PingSymbol.skipped.icon,
              color: PingSymbol.skipped.accent(context)),
          title: const Text('Auto Skip'),
          subtitle: const Text('Skip automatic requests in squares mapped in the last 7 days.'),
          trailing: const Icon(Icons.info_outline),
          onTap: () => _open(context, _Page.skip),
        ),
      ]),
      SettingsSectionCard(children: [
        ListTile(
          leading: Icon(PingSymbol.trace.icon,
              color: PingSymbol.trace.accent(context)),
          title: const Text('Trace Mode'),
          subtitle: Text('Every ${app.preferences.autoPingIntervalDisplay}'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _open(context, _Page.trace),
        ),
        ListTile(
          leading: const Icon(Icons.directions_car_outlined),
          title: const Text('CARpeaters'),
          subtitle: Text(saved > 0
              ? '$saved saved · Filtering'
              : 'Personal and regional filters'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _open(context, _Page.carpeaters),
        ),
        ListTile(
          leading: const Icon(Icons.tune),
          title: const Text('Advanced'),
          subtitle: Text(active != null
              ? 'Scoped floods · #$active'
              : 'Scoped floods and radio settings'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _open(context, _Page.advanced),
        ),
      ]),
    ]);
  }

  Widget _help(BuildContext context, AppStateProvider app) {
    return Column(children: [
      SettingsSectionCard(title: 'During a drive', children: [
        ListTile(
          leading: Icon(PingSymbol.received.icon,
              color: PingSymbol.received.accent(context)),
          title: const Text('Listen for traffic'),
          subtitle: const Text('Record packets your radio hears as you move.'),
        ),
        ListTile(
          leading: Icon(PingSymbol.discovery.icon,
              color: PingSymbol.discovery.accent(context)),
          title: const Text('Check nearby repeaters'),
          subtitle: const Text('Every 30 seconds, Discovery checks whether you have '
              'moved far enough to send a direct request.'),
        ),
        ListTile(
          leading: Icon(PingSymbol.flood.icon,
              color: PingSymbol.flood.accent(context)),
          title: const Text('Scoped floods'),
          subtitle: const Text('Optional floods use their own timer and need a named '
              'scope, a free slot and radio confirmation. Discovery works without them.'),
        ),
        const ListTile(
          leading: Icon(Icons.travel_explore),
          title: Text('Scope Discovery'),
          subtitle: Text('When online, check up to three nearby repeaters after '
              'Discovery if there’s time. Recheck known scopes after 14 days.'),
        ),
        ScopeDiscoveryFirmwareNote(show: app.scopeDiscoveryNeedsNewerFirmware),
        ListTile(
          leading: Icon(PingSymbol.noReply.icon,
              color: PingSymbol.noReply.accent(context)),
          title: const Text('No reply'),
          subtitle: const Text('A completed Discovery check with no eligible replies '
              'counts once. Skipped checks and unanswered scope requests don’t count.'),
        ),
        const ListTile(
          leading: Icon(Icons.timer_off_outlined),
          title: Text('Stopping automatically'),
          subtitle: Text('Mapping stops after 30 minutes without movement, even offline.'),
        ),
      ]),
      SettingsSectionCard(children: [
        ListTile(
          leading: const Icon(Icons.tune),
          title: const Text('Advanced'),
          subtitle: Text(
              'Minimum distance · ${app.preferences.minPingDistanceDisplay}'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _open(context, _Page.advanced),
        ),
      ]),
    ]);
  }

  Widget _autoSkip() {
    return const SettingsSectionCard(title: 'How Auto Skip works', children: [
      ListTile(
        leading: Icon(Icons.circle_outlined),
        title: Text('Recently mapped'),
        subtitle: Text('MeshMapper skips automatic Discovery requests and scoped floods '
            'in squares with qualifying coverage from the last 7 days. '
            'A flood echo alone doesn’t count.'),
      ),
      ListTile(
        leading: Icon(Icons.hearing),
        title: Text('Still listening'),
        subtitle: Text('Your radio keeps listening. You can still use Trace Mode '
            'and send a manual ping when allowed.'),
      ),
      ListTile(
        leading: Icon(Icons.grid_on),
        title: Text('Which square counts?'),
        subtitle: Text('Grid Mode in Map settings sets the square size. '
            'Recent Only changes what you see on the map.'),
      ),
    ]);
  }

  Widget _trace(BuildContext context, AppStateProvider app) {
    int minimum() => app.isConnected ? app.minModeInterval : AutoPingInterval.fast;
    return Column(children: [
      SettingsSectionCard(title: 'Trace settings', children: [
        _ChoiceTile(
          icon: Icons.timer_outlined,
          title: 'Trace interval',
          value: app.preferences.autoPingIntervalDisplay,
          onTap: app.autoPingEnabled || minimum() > AutoPingInterval.slow
              ? null
              : () async {
                  final floor = minimum();
                  if (floor > AutoPingInterval.slow || app.autoPingEnabled) return;
                  final interval = await _chooseNumber(context,
                      title: 'Trace interval',
                      hint: 'Time between Trace requests.',
                      selected: app.preferences.autoPingInterval,
                      values: AutoPingInterval.values.where((n) => n >= floor).toList(),
                      label: (n) => '$n seconds');
                  if (!context.mounted ||
                      interval == null ||
                      interval < minimum() ||
                      app.autoPingEnabled) {
                    return;
                  }
                  app.updatePreferences(
                      app.preferences.copyWith(autoPingInterval: interval));
                },
        ),
        _widthRow(context, app, trace: true),
        const _SettingsNote(
            'Trace checks one repeater at a time. Its timing is independent of flood settings.'),
      ]),
      const SettingsSectionCard(title: 'On the map', children: [
        ListTile(
          leading: Icon(Icons.list),
          title: Text('Tap Trace'),
          subtitle: Text('Choose a repeater or enter its ID.'),
        ),
        ListTile(
          leading: Icon(Icons.route),
          title: Text('Start Trace'),
          subtitle: Text('Tap the repeater ID to switch targets while tracing.'),
        ),
        ListTile(
          leading: Icon(Icons.stop_circle_outlined),
          title: Text('Stop Trace'),
          subtitle: Text('End the trace before starting a drive.'),
        ),
      ]),
    ]);
  }

  Widget _widthRow(BuildContext context, AppStateProvider app,
      {required bool trace}) {
    final title = trace ? 'Trace Bytes' : 'Path Bytes';
    final enforced = !trace && app.isConnected && app.enforceHopBytes;
    final supported = !app.isConnected || app.supportsMultiBytePaths;
    final value = !app.isConnected
        ? (trace ? app.preferences.traceBytes : app.preferences.pathBytes)
        : trace ? app.traceHopBytes : app.hopBytes;
    final connected = app.isConnected;
    final member = app.floodMember;
    final editable = supported && !enforced && !app.autoPingEnabled;
    return _ChoiceTile(
      icon: trace ? Icons.route_outlined : Icons.linear_scale,
      title: title,
      subtitle: !supported
          ? 'Set by radio firmware'
          : !trace && connected && app.pathApplyFailed
              ? 'Radio did not confirm. Reconnect to try again.'
              : enforced
                  ? 'Set by your region'
                  : 'Applied on connection',
      value: !trace && connected && app.pathApplyFailed ? null : _bytes(value),
      onTap: !editable
          ? null
          : () async {
              final radio = app.devicePublicKey;
              final choice = await _chooseNumber(context,
                  title: title,
                  hint: trace
                      ? 'Repeater ID size in a trace.'
                      : 'Applies when connected. The original setting is restored '
                          'when you disconnect normally.',
                  selected: value,
                  values: trace ? const [2, 4] : const [2, 3],
                  label: _bytes);
              if (!context.mounted ||
                  choice == null ||
                  app.isConnected != connected ||
                  (connected && !app.supportsMultiBytePaths) ||
                  app.autoPingEnabled ||
                  app.devicePublicKey != radio ||
                  app.floodMember != member) {
                return;
              }
              if (trace) {
                app.setTraceHopBytes(choice);
              } else if (!app.enforceHopBytes) {
                app.setHopBytes(choice);
              }
            },
    );
  }

  static String _bytes(int value) => value == 1 ? '1 byte' : '$value bytes';

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    final prefs = appState.preferences;
    final isAutoMode = appState.autoPingEnabled;
    const legacy = !ServerConfig.isAlpha;
    final advanced = _page == _Page.advanced;

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        title: Text(_page.title, style: const TextStyle(fontSize: 18)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
        children: [
          if (!legacy && _page == _Page.overview) _overview(context, appState),
          if (_page == _Page.help) _help(context, appState),
          if (_page == _Page.skip) _autoSkip(),
          if (isAutoMode && legacy) const AutoPingLockBanner(),
          if (advanced) const ScopedFloodSettings(),
          if (_page == _Page.trace) _trace(context, appState),

          // Privacy
          if (legacy)
          SettingsSectionCard(title: 'Privacy', children: [
            const RadioNameSwitch(),
            SwitchListTile(
              secondary: const Icon(Icons.my_location),
              title: const Text('Broadcast My Coordinates'),
              subtitle: Text(prefs.broadcastCoords
                  ? 'Anyone with a compatible decoder and the public group key can read your location, even in Anonymous Mode. Text chat apps won’t show it.'
                  : 'Only the coverage upload includes GPS. Turn on to share your location with anyone who has a compatible decoder and the public group key.'),
              value: prefs.broadcastCoords,
              onChanged: (value) => appState.setBroadcastCoords(value),
            ),
          ]),

          // Auto-ping timing
          if (legacy || advanced)
          SettingsSectionCard(title: legacy ? 'Auto-Ping' : null, children: [
            if (legacy) ListTile(
              leading: const Icon(Icons.timer),
              title: const Text('Auto-Ping Interval'),
              subtitle: Text(prefs.autoPingIntervalDisplay),
              trailing: const Icon(Icons.chevron_right),
              enabled: !isAutoMode,
              onTap: isAutoMode
                  ? null
                  : () => _showIntervalSelector(context, appState),
            ),
            if (legacy || advanced) ListTile(
              leading: const Icon(Icons.straighten),
              title: const Text('Min Ping Distance'),
              subtitle: Text(legacy ? prefs.minPingDistanceDisplay : '${prefs.minPingDistanceMeters} m'),
              trailing: const Icon(Icons.chevron_right),
              enabled: !isAutoMode,
              onTap: isAutoMode
                  ? null
                  : () => _showDistanceSelector(context, appState),
            ),
            if (legacy) ...[
            SwitchListTile(
              secondary: const Icon(Icons.auto_awesome),
              title: Row(
                children: [
                  const Flexible(
                      child: Text('Smart Pinging',
                          overflow: TextOverflow.ellipsis)),
                  const SizedBox(width: 4),
                  IconButton(
                    onPressed: () => _showSmartPingInfo(context),
                    icon: Icon(
                      Icons.info_outline,
                      size: 18,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
              subtitle: appState.enforceSmartPing
                  ? const Text(
                      'Set by Regional Admin. Defers pings in squares that already have recent coverage.',
                      style: TextStyle(color: Colors.amber),
                    )
                  : const Text(
                      'Defer pings in squares that already have recent coverage'),
              value: appState.smartPingEnabled,
              onChanged: (isAutoMode || appState.enforceSmartPing)
                  ? null
                  : (value) {
                      appState.updatePreferences(
                          prefs.copyWith(smartPingEnabled: value));
                    },
            ),
            if (appState.smartPingEnabled)
              ListTile(
                leading: const Icon(Icons.history),
                title: const Text('Defer pings in squares covered within'),
                subtitle: Text(appState.enforceSmartPing
                    ? '${_smartPingDaysLabel(appState.smartPingDays)} (set by Regional Admin)'
                    : _smartPingDaysLabel(prefs.smartPingDays)),
                trailing: const Icon(Icons.chevron_right),
                enabled: !isAutoMode && !appState.enforceSmartPing,
                onTap: (isAutoMode || appState.enforceSmartPing)
                    ? null
                    : () => _showSmartPingDaysSelector(context, appState),
              ),
            if (appState.smartPingEnabled)
              SwitchListTile(
                secondary: const Icon(Icons.swap_horiz),
                title: const Text('Delay only flood pings'),
                subtitle: appState.enforceSmartPing
                    ? Text(
                        'Set by Regional Admin. ${_floodOnlySubtitle(appState.smartPingFloodOnly)}',
                        style: const TextStyle(color: Colors.amber),
                      )
                    : Text(_floodOnlySubtitle(appState.smartPingFloodOnly)),
                value: appState.smartPingFloodOnly,
                onChanged: (isAutoMode || appState.enforceSmartPing)
                    ? null
                    : (value) {
                        appState.updatePreferences(
                            prefs.copyWith(smartPingFloodOnly: value));
                      },
              ),
            if (legacy && appState.smartPingEnabled)
              SwitchListTile(
                secondary: const Icon(Icons.layers_outlined),
                title: const Text('Show only recent coverage'),
                subtitle: const Text(
                    'Show all coverage colors within the Smart Ping time window'),
                value: prefs.smartPingRecentCoverageOnly,
                onChanged: (value) => appState.updatePreferences(
                    prefs.copyWith(smartPingRecentCoverageOnly: value)),
              ),
            if (legacy && appState.smartPingEnabled)
              SwitchListTile(
                secondary: const Icon(Icons.circle_outlined),
                title: const Text('Show Deferred Markers'),
                subtitle: const Text(
                    'Show hollow circles on the map where pings were deferred'),
                value: prefs.showDeferredMarkers,
                onChanged: isAutoMode
                    ? null
                    : (value) {
                        appState.updatePreferences(
                            prefs.copyWith(showDeferredMarkers: value));
                      },
              ),
            SwitchListTile(
              secondary: const Icon(Icons.travel_explore),
              title: Row(
                children: [
                  const Flexible(
                      child: Text('Scope Discovery',
                          overflow: TextOverflow.ellipsis)),
                  const SizedBox(width: 4),
                  IconButton(
                    onPressed: () => _showScopeDiscoveryInfo(context),
                    icon: Icon(
                      Icons.info_outline,
                      size: 18,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    appState.enforceScopeDiscovery
                        ? 'Set by Regional Admin. Asks nearby repeaters for their scopes. Adds a little airtime; pings are not delayed.'
                        : 'Asks nearby repeaters for their scopes. Adds a little airtime; pings are not delayed.',
                    style: appState.enforceScopeDiscovery
                        ? const TextStyle(color: Colors.amber)
                        : null,
                  ),
                  ScopeDiscoveryFirmwareNote(
                      show: appState.scopeDiscoveryNeedsNewerFirmware),
                ],
              ),
              value: appState.scopeDiscoveryEnabled,
              onChanged: (isAutoMode || appState.enforceScopeDiscovery)
                  ? null
                  : (value) {
                      appState.updatePreferences(
                          prefs.copyWith(scopeDiscoveryEnabled: value));
                    },
            ),
            if (appState.scopeDiscoveryEnabled)
              ListTile(
                leading: const Icon(Icons.history),
                title: const Text('Ask repeaters again after'),
                subtitle: Text(appState.enforceScopeDiscovery
                    ? '${_scopeDiscoveryDaysLabel(appState.scopeRefreshDays)} (set by Regional Admin)'
                    : _scopeDiscoveryDaysLabel(prefs.scopeDiscoveryDays)),
                trailing: const Icon(Icons.chevron_right),
                enabled: !isAutoMode && !appState.enforceScopeDiscovery,
                onTap: (isAutoMode || appState.enforceScopeDiscovery)
                    ? null
                    : () => _showScopeDiscoveryDaysSelector(context, appState),
              ),
            SwitchListTile(
              secondary: const Icon(Icons.timer_off),
              title: const Text('Auto-Stop After Idle'),
              subtitle:
                  const Text(ServerConfig.isAlpha
                      ? 'Stops mapping after 30 minutes without movement'
                      : 'Stops auto-ping after 30 min without movement'),
              value: prefs.autoStopAfterIdle,
              onChanged: isAutoMode
                  ? null
                  : (value) {
                      appState.updatePreferences(
                          prefs.copyWith(autoStopAfterIdle: value));
                    },
            ),
            ],
          ]),

          // CARpeater filtering
          if (_page == _Page.carpeaters) _personalCars(context, appState),
          if (legacy)
          SettingsSectionCard(title: 'CARpeater', children: [
            SwitchListTile(
              secondary: const Icon(Icons.filter_alt),
              title: const Text('CARpeater Filter'),
              subtitle: Text(prefs.ignoreCarpeater &&
                      prefs.carpeaterPublicKey != null
                  ? 'Pass-through: '
                      '${_carpeaterLabel(appState, prefs.carpeaterPublicKey!)}'
                  : 'Tap to set your CARpeater'),
              value: prefs.ignoreCarpeater,
              onChanged: isAutoMode
                  ? null
                  : (value) {
                      if (value && prefs.carpeaterPublicKey == null) {
                        showCarpeaterSetupDialog(context, appState);
                      } else {
                        appState.updatePreferences(
                            prefs.copyWith(ignoreCarpeater: value));
                      }
                    },
            ),
            if (prefs.ignoreCarpeater)
              ListTile(
                leading: const SizedBox(width: 24),
                title: const Text('My CARpeater'),
                subtitle: Text(prefs.carpeaterPublicKey != null
                    ? _carpeaterLabel(appState, prefs.carpeaterPublicKey!)
                    : 'Not set'),
                trailing: const Icon(Icons.chevron_right),
                enabled: !isAutoMode,
                onTap: isAutoMode
                    ? null
                    : () => showCarpeaterSetupDialog(context, appState),
              ),
            ListTile(
              leading: const Icon(Icons.groups_outlined),
              title: const Text('Regional CARpeaters'),
              subtitle: Text(appState.regionalCarpeaterCount == 0
                  ? 'None shared for your region yet'
                  : 'Filtering ${appState.regionalCarpeaterCount} regional '
                      'CARpeater${appState.regionalCarpeaterCount == 1 ? '' : 's'}'),
              trailing: appState.regionalCarpeaterCount == 0
                  ? null
                  : const Icon(Icons.chevron_right),
              onTap: appState.regionalCarpeaterCount == 0
                  ? null
                  : () => _showRegionalCarpeaters(context, appState),
            ),
            if (legacy) SwitchListTile(
              secondary: const Icon(Icons.shield_outlined),
              title: const Text('Disable RSSI Filter'),
              subtitle: Text(prefs.disableRssiFilter
                  ? 'Allows all signal strengths'
                  : 'Drops signals stronger than -30 dBm'),
              value: prefs.disableRssiFilter,
              onChanged: isAutoMode
                  ? null
                  : (value) {
                      if (value) {
                        _showDisableRssiFilterConfirmation(context, appState);
                      } else {
                        appState.updatePreferences(
                            prefs.copyWith(disableRssiFilter: false));
                      }
                    },
            ),
          ]),

          // Modes
          if (legacy)
          SettingsSectionCard(title: 'Modes', children: [
            if (legacy) ...[
            SwitchListTile(
              secondary: const Icon(Icons.waves),
              title: const Text('Flood Traffic'),
              subtitle: appState.floodDisabled
                  ? const Text(
                      'Set by Regional Admin. Flood traffic is turned off here, so '
                      'manual pings, Active and Hybrid are unavailable. Discovery and Trace '
                      'still work.',
                      style: TextStyle(color: Colors.blue),
                    )
                  : const Text(
                      'Show Active, Hybrid, and manual Send Ping controls'),
              value: appState.floodDisabled ? false : prefs.floodTrafficEnabled,
              onChanged: (isAutoMode || appState.floodDisabled)
                  ? null
                  : (value) {
                      appState.updatePreferences(
                          prefs.copyWith(floodTrafficEnabled: value));
                    },
            ),
            SwitchListTile(
              secondary: const Icon(Icons.compare_arrows),
              title: Row(
                children: [
                  const Flexible(
                      child:
                          Text('Hybrid Mode', overflow: TextOverflow.ellipsis)),
                  const SizedBox(width: 4),
                  IconButton(
                    onPressed: () => _showHybridModeInfo(context),
                    icon: Icon(
                      Icons.info_outline,
                      size: 18,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
              subtitle: appState.enforceHybrid
                  ? const Text(
                      'Set by Regional Admin — hybrid uses 50% fewer flood packets, improving mesh health.',
                      style: TextStyle(color: Colors.amber),
                    )
                  : const Text('Combines Active and Discovery modes'),
              value: appState.enforceHybrid ? true : prefs.hybridModeEnabled,
              onChanged: (isAutoMode || appState.enforceHybrid)
                  ? null
                  : (value) {
                      appState.updatePreferences(
                          prefs.copyWith(hybridModeEnabled: value));
                    },
            ),
            ],
            SwitchListTile(
              secondary: const Icon(Icons.signal_wifi_off),
              title: Row(
                children: [
                  const Flexible(
                      child: Text('Discovery Drop',
                          overflow: TextOverflow.ellipsis)),
                  const SizedBox(width: 4),
                  IconButton(
                    onPressed: () => _showDiscDropInfo(context),
                    icon: Icon(
                      Icons.info_outline,
                      size: 18,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
              subtitle: appState.enforceDiscDrop
                  ? const Text(
                      'Set by Regional Admin — reports dead zones for network analysis.',
                      style: TextStyle(color: Colors.amber),
                    )
                  : const Text('Count failed discoveries as failed pings'),
              value: appState.enforceDiscDrop ? true : prefs.discDropEnabled,
              onChanged: (isAutoMode || appState.enforceDiscDrop)
                  ? null
                  : (value) {
                      if (value == true) {
                        _showDiscDropEnableConfirmation(context, appState);
                      } else {
                        appState.updatePreferences(
                            prefs.copyWith(discDropEnabled: false));
                      }
                    },
            ),
          ]),

          // Radio Settings
          if (advanced)
            SettingsSectionCard(title: 'Radio', children: [
              _widthRow(context, appState, trace: false),
              SwitchListTile(
                secondary: const Icon(Icons.shield_outlined),
                title: const Text('Strong Signal Filter'),
                subtitle: const Text('Ignore signals of −30 dBm or stronger to avoid false coverage.'),
                value: !prefs.disableRssiFilter,
                onChanged: isAutoMode ? null : (on) {
                  if (!on) {
                    _showDisableRssiFilterConfirmation(context, appState);
                  } else {
                    appState.updatePreferences(prefs.copyWith(disableRssiFilter: false));
                  }
                },
              ),
            ]),
          if (legacy)
          SettingsSectionCard(title: 'Radio', children: [
            ListTile(
              leading: const Icon(Icons.linear_scale),
              title: Row(
                children: [
                  const Flexible(
                      child: Text('TX Bytes', overflow: TextOverflow.ellipsis)),
                  const SizedBox(width: 4),
                  IconButton(
                    onPressed: () => _showHopBytesInfo(context),
                    icon: Icon(
                      Icons.info_outline,
                      size: 18,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
              subtitle: appState.enforceHopBytes
                  ? const Text(
                      'Set by Regional Admin — larger IDs reduce collisions in your region.',
                      style: TextStyle(color: Colors.amber),
                    )
                  : (appState.isConnected && !appState.supportsMultiBytePaths)
                      ? const Text(
                          'Firmware 1.14+ required',
                          style: TextStyle(color: Colors.amber),
                        )
                      : !appState.isConnected
                          ? const Text(
                              'Connect to radio to configure',
                              style: TextStyle(color: Colors.amber),
                            )
                          : const Text('Repeater ID size in TX/RX path hops'),
              trailing: DropdownButton<int>(
                value: appState.enforceHopBytes
                    ? appState.effectiveHopBytes
                    : appState.hopBytes,
                underline: const SizedBox(),
                items: const [
                  DropdownMenuItem(value: 1, child: Text('1')),
                  DropdownMenuItem(value: 2, child: Text('2')),
                  DropdownMenuItem(value: 3, child: Text('3')),
                ],
                onChanged: (!appState.isConnected ||
                        isAutoMode ||
                        appState.enforceHopBytes ||
                        !appState.supportsMultiBytePaths)
                    ? null
                    : (value) {
                        if (value != null) appState.setHopBytes(value);
                      },
              ),
            ),
            ListTile(
              leading: const Icon(Icons.gps_fixed),
              title: Row(
                children: [
                  const Flexible(
                      child:
                          Text('Trace Bytes', overflow: TextOverflow.ellipsis)),
                  const SizedBox(width: 4),
                  IconButton(
                    onPressed: () => _showTraceBytesInfo(context),
                    icon: Icon(
                      Icons.info_outline,
                      size: 18,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
              subtitle: !appState.isConnected
                  ? const Text(
                      'Connect to radio to configure',
                      style: TextStyle(color: Colors.amber),
                    )
                  : (appState.isConnected && !appState.supportsMultiBytePaths)
                      ? const Text(
                          'Firmware 1.14+ required',
                          style: TextStyle(color: Colors.amber),
                        )
                      : const Text('Repeater ID size in trace path'),
              trailing: DropdownButton<int>(
                value: appState.traceHopBytes,
                underline: const SizedBox(),
                items: const [
                  DropdownMenuItem(value: 1, child: Text('1')),
                  DropdownMenuItem(value: 2, child: Text('2')),
                  DropdownMenuItem(value: 4, child: Text('4')),
                ],
                onChanged: (!appState.isConnected ||
                        isAutoMode ||
                        !appState.supportsMultiBytePaths)
                    ? null
                    : (value) {
                        if (value != null) appState.setTraceHopBytes(value);
                      },
              ),
            ),
          ]),
        ],
      ),
    );
  }

  void _showDisableRssiFilterConfirmation(
      BuildContext context, AppStateProvider appState) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text(ServerConfig.isAlpha
            ? 'Turn off Strong Signal Filter?' : 'Disable RSSI Filter?'),
        content: const Text(
          'By disabling this filter, you are confirming that you are not operating '
          'a carpeater (a repeater co-located with your device).\n\n'
          'If this filter is disabled while a carpeater is present, your device will '
          'report false coverage data to the MeshMapper community map. This degrades '
          'map accuracy for everyone.\n\n'
          'Only disable this if you are certain no co-located repeater is within range.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              appState.updatePreferences(
                appState.preferences.copyWith(disableRssiFilter: true),
              );
              Navigator.pop(context);
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Disable Filter'),
          ),
        ],
      ),
    );
  }

  void _showHybridModeInfo(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.compare_arrows, size: 24),
            SizedBox(width: 8),
            Text('Hybrid Mode'),
          ],
        ),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Replaces Active Mode. Alternates between sending mapping pings and sending zero-hop discovery pings each interval, tracking repeaters from pings, nearby repeaters, and received mesh traffic.',
              style: TextStyle(fontSize: 14),
            ),
            SizedBox(height: 12),
            Text('How it works:',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
            SizedBox(height: 4),
            Text(
              'Discovery \u2192 wait \u2192 TX Ping \u2192 wait \u2192 Discovery \u2192 ...',
              style: TextStyle(fontSize: 13, fontFamily: 'monospace'),
            ),
            SizedBox(height: 12),
            Text('Interval timing:',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
            SizedBox(height: 4),
            Text(
              'At 15s interval, each ping type fires every 30s. Discovery\'s 30s firmware rate limit is naturally respected.',
              style: TextStyle(fontSize: 13),
            ),
            SizedBox(height: 12),
            Text('When enabled:',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
            SizedBox(height: 4),
            Text(
              '\u2022 Replaces the Active button with Hybrid\n'
              '\u2022 50% less TX airtime vs Active Mode\n'
              '\u2022 Discovery finds nearby repeaters\n'
              '\u2022 TX pings test coverage through them',
              style: TextStyle(fontSize: 13),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Got it'),
          ),
        ],
      ),
    );
  }

  void _showSmartPingInfo(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.auto_awesome, size: 24),
            SizedBox(width: 8),
            Flexible(child: Text('Smart Pinging')),
          ],
        ),
        content: const SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Holds back pings in squares that already have recent coverage, so your airtime goes where it adds something new.',
                style: TextStyle(fontSize: 14),
              ),
              SizedBox(height: 12),
              Text('How it works:',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              SizedBox(height: 4),
              Text(
                'Covered square \u2192 ping deferred \u2192 fresh square \u2192 ping sent',
                style: TextStyle(fontSize: 13, fontFamily: 'monospace'),
              ),
              SizedBox(height: 12),
              Text('Deferred, not lost:',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              SizedBox(height: 4),
              Text(
                'A deferred ping is kept and sent as soon as you reach a square with no recent coverage, then the interval restarts. Only one ping is ever held, and the countdown reads "Deferred" while it waits. In Hybrid, a held GRP_TXT is never replaced by a discovery request, so it is the first ping into a clear square and can paint it green. With Delay only flood pings on, discovery keeps going out while the GRP_TXT waits.',
                style: TextStyle(fontSize: 13),
              ),
              SizedBox(height: 12),
              Text('What counts as covered:',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              SizedBox(height: 4),
              Text(
                'With Delay only flood pings on (the default), a flood ping waits only in a square with a two-way (green) result inside your window, and discovery requests always go out. With it off, both wait in a square with a green or cyan result. Squares match your Coverage Grid setting, so what is deferred is what is already painted on the map.',
                style: TextStyle(fontSize: 13),
              ),
              SizedBox(height: 12),
              Text('On the map:',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              SizedBox(height: 4),
              Text(
                'Each deferral leaves a hollow marker along your trail. Turn on "Show only recent coverage" to hide older coverage squares and make gaps easier to see.',
                style: TextStyle(fontSize: 13),
              ),
              SizedBox(height: 12),
              Text('Never deferred:',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              SizedBox(height: 4),
              Text(
                '\u2022 Manual pings\n'
                '\u2022 Trace mode\n'
                '\u2022 Listening to other mesh traffic, which is free coverage\n'
                '\u2022 Anywhere coverage data cannot be loaded',
                style: TextStyle(fontSize: 13),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Got it'),
          ),
        ],
      ),
    );
  }

  void _showScopeDiscoveryInfo(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.travel_explore, size: 24),
            SizedBox(width: 8),
            Flexible(child: Text('Scope Discovery')),
          ],
        ),
        content: const SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                ServerConfig.isAlpha
                    ? 'While wardriving, MeshMapper can ask nearby repeaters which scopes they carry. This does not enable scoped floods.'
                    : 'In Discovery and Hybrid modes, MeshMapper can ask nearby repeaters which scopes they carry and add the answers to the map.',
                style: TextStyle(fontSize: 14),
              ),
              SizedBox(height: 12),
              Text(
                'A repeater is only asked when it is due: nobody has checked it within the "Ask repeaters again after" window. Answers from other wardrivers and from the region\'s observers count too, so a repeater someone else already checked is skipped and nothing is sent to it.',
                style: TextStyle(fontSize: 14),
              ),
              SizedBox(height: 12),
              Text(
                'When repeaters are due, your radio asks up to 3 of the strongest, one at a time, and waits a few seconds for each answer. Your pings keep their normal schedule. A small "Scopes" badge shows on the ping button while it is asking, and each request appears in the log under SCP.',
                style: TextStyle(fontSize: 14),
              ),
              SizedBox(height: 12),
              Text(
                'It needs companion firmware v1.16.0 or newer.',
                style: TextStyle(fontSize: 14),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Got it'),
          ),
        ],
      ),
    );
  }

  void _showDiscDropInfo(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.signal_wifi_off, size: 24),
            SizedBox(width: 8),
            Text('Discovery Drop'),
          ],
        ),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'When enabled, failed discovery requests (no repeater responded) are reported to the API as failed pings, helping identify dead zones in the mesh network.',
              style: TextStyle(fontSize: 14),
            ),
            SizedBox(height: 12),
            Text(
              'Discovery requests require Repeater firmware 1.10+. If the majority of the mesh is not on this version, it may produce false "no coverage" areas/failed pings.',
              style: TextStyle(fontSize: 13, color: Colors.amber),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Got it'),
          ),
        ],
      ),
    );
  }

  void _showDiscDropEnableConfirmation(
      BuildContext context, AppStateProvider appState) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.signal_wifi_off, size: 24),
            SizedBox(width: 8),
            Text('Discovery Drop'),
          ],
        ),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'When enabled, failed discovery requests (no repeater responded) are reported to the API as failed pings, helping identify dead zones in the mesh network.',
              style: TextStyle(fontSize: 14),
            ),
            SizedBox(height: 12),
            Text(
              'Discovery requests require Repeater firmware 1.10+. If the majority of the mesh is not on this version, it may produce false "no coverage" areas/failed pings.',
              style: TextStyle(fontSize: 13, color: Colors.amber),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(context).pop();
              appState.updatePreferences(
                appState.preferences.copyWith(discDropEnabled: true),
              );
            },
            child: const Text('Enable'),
          ),
        ],
      ),
    );
  }

  void _showHopBytesInfo(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.linear_scale, size: 24),
            SizedBox(width: 8),
            Text('TX Bytes'),
          ],
        ),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Controls how many bytes are used to identify each repeater in TX/RX packet paths. '
              'More bytes = more unique IDs, reducing collisions in large networks.',
              style: TextStyle(fontSize: 14),
            ),
            SizedBox(height: 12),
            Text(
              '\u2022 1 byte: 256 unique IDs (default)\n'
              '\u2022 2 bytes: 65,536 unique IDs\n'
              '\u2022 3 bytes: 16 million unique IDs',
              style: TextStyle(fontSize: 13),
            ),
            SizedBox(height: 12),
            Text(
              'Requires MeshCore firmware v1.14.0+. '
              'RX always auto-detects the sender\'s byte size.',
              style: TextStyle(fontSize: 13, color: Colors.amber),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Got it'),
          ),
        ],
      ),
    );
  }

  void _showTraceBytesInfo(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.gps_fixed, size: 24),
            SizedBox(width: 8),
            Text('Trace Bytes'),
          ],
        ),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Controls how many bytes are used for the repeater ID in trace path requests. '
              'This is separate from TX Bytes because traces use a different encoding.',
              style: TextStyle(fontSize: 14),
            ),
            SizedBox(height: 12),
            Text(
              'TX/RX uses a simple counter:\n'
              '\u2022 Mode 0 \u2192 1 byte\n'
              '\u2022 Mode 1 \u2192 2 bytes\n'
              '\u2022 Mode 2 \u2192 3 bytes\n\n'
              'Trace uses bitshift encoding:\n'
              '\u2022 Mode 0 \u2192 1 byte\n'
              '\u2022 Mode 1 \u2192 2 bytes\n'
              '\u2022 Mode 2 \u2192 4 bytes',
              style: TextStyle(fontSize: 13),
            ),
            SizedBox(height: 12),
            Text(
              '3-byte traces are not supported by the MeshCore protocol. '
              'When your region uses 3-byte TX paths, set Trace Bytes to 4.',
              style: TextStyle(fontSize: 13, color: Colors.amber),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Got it'),
          ),
        ],
      ),
    );
  }

  void _showIntervalSelector(BuildContext context, AppStateProvider appState) {
    final minInterval = appState.minModeInterval;
    var currentInterval = appState.preferences.autoPingInterval;

    // Auto-bump if current interval is below the admin minimum
    if (currentInterval < minInterval) {
      currentInterval = minInterval;
      appState.updatePreferences(
        appState.preferences.copyWith(autoPingInterval: minInterval),
      );
    }

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Select Auto-Ping Interval'),
        content: RadioGroup<int>(
          groupValue: currentInterval,
          onChanged: (value) {
            if (value != null) {
              appState.updatePreferences(
                appState.preferences.copyWith(autoPingInterval: value),
              );
              Navigator.pop(context);
            }
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: AutoPingInterval.values.map((interval) {
              final isDisabled = interval < minInterval;

              String description;
              if (interval == 15) {
                description = 'Fast (More coverage, causes more mesh load)';
              } else if (interval == 30) {
                description = 'Normal (Balanced coverage and mesh load)';
              } else {
                description = 'Slow (Less coverage, little mesh load)';
              }

              final tile = RadioListTile<int>(
                title: Text(
                  '$interval seconds',
                  style: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.bold),
                ),
                subtitle: isDisabled
                    ? const Text(
                        'Set by Regional Admin — slower intervals reduce congestion in your region',
                        style: TextStyle(fontSize: 12, color: Colors.amber),
                      )
                    : Text(
                        description,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                value: interval,
              );

              if (isDisabled) {
                return IgnorePointer(
                  child: Opacity(
                    opacity: 0.5,
                    child: tile,
                  ),
                );
              }
              return tile;
            }).toList(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  void _showDistanceSelector(BuildContext context, AppStateProvider appState) {
    final currentDistance = appState.preferences.minPingDistanceMeters;
    final controller = TextEditingController(text: currentDistance.toString());

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Min Ping Distance'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: const InputDecoration(
            suffixText: 'meters',
            helperText: 'Minimum ${MinPingDistance.min}m',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final value = int.tryParse(controller.text);
              if (value != null && value >= MinPingDistance.min) {
                appState.updatePreferences(
                  appState.preferences.copyWith(minPingDistanceMeters: value),
                );
                Navigator.pop(context);
              }
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  String _floodOnlySubtitle(bool floodOnly) => floodOnly
      ? 'Discovery always goes out. Flood pings wait only in green squares.'
      : 'Flood pings and discovery wait in green or cyan squares.';

  String _smartPingDaysLabel(int days) => days == 1 ? '1 day' : '$days days';

  void _showSmartPingDaysSelector(
      BuildContext context, AppStateProvider appState) {
    final controller = TextEditingController(
        text: appState.preferences.smartPingDays.toString());

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Defer pings in squares covered within'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: const InputDecoration(
            suffixText: 'days',
            helperText: '${SmartPingDays.min} to ${SmartPingDays.max} days',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final value = int.tryParse(controller.text.trim());
              if (value != null &&
                  value >= SmartPingDays.min &&
                  value <= SmartPingDays.max) {
                appState.updatePreferences(
                  appState.preferences.copyWith(smartPingDays: value),
                );
                Navigator.pop(context);
              }
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  String _scopeDiscoveryDaysLabel(int days) =>
      days == 1 ? '1 day' : '$days days';

  void _showScopeDiscoveryDaysSelector(
      BuildContext context, AppStateProvider appState) {
    final controller = TextEditingController(
        text: appState.preferences.scopeDiscoveryDays.toString());
    String? errorText;

    showDialog(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Ask repeaters again after'),
          content: TextField(
            controller: controller,
            keyboardType: TextInputType.number,
            autofocus: true,
            decoration: InputDecoration(
              suffixText: 'days',
              helperText:
                  '${ScopeDiscoveryDays.min} to ${ScopeDiscoveryDays.max} days',
              errorText: errorText,
            ),
            onChanged: (_) {
              if (errorText != null) setState(() => errorText = null);
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                final value = int.tryParse(controller.text.trim());
                if (value == null ||
                    value < ScopeDiscoveryDays.min ||
                    value > ScopeDiscoveryDays.max) {
                  setState(() => errorText =
                      'Enter a number from ${ScopeDiscoveryDays.min} to ${ScopeDiscoveryDays.max}');
                  return;
                }
                appState.updatePreferences(
                  appState.preferences.copyWith(scopeDiscoveryDays: value),
                );
                Navigator.pop(context);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _personalCars(BuildContext context, AppStateProvider app) {
    final cars = app.preferences.savedCarpeaters;
    final locked = app.autoPingEnabled;
    final dormant = app.preferences.dormantCarpeater;

    Future<void> forget(String key) async {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Forget saved CARpeater?'),
          content: Text('Remove ${key.substring(0, 8)} from this phone? '
              'Any regional report stays in place.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context),
                child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(context, true),
                child: const Text('Forget')),
          ],
        ),
      );
      if (confirmed == true && context.mounted) app.forgetCarpeater(key);
    }

    return Column(children: [
      if (locked) const AutoPingLockBanner(),
      SettingsSectionCard(title: 'My CARpeaters', children: [
        for (final entry in cars.entries)
          ListTile(
            title: Text(entry.value.isEmpty
                ? app.repeaterNameForKey(entry.key) ?? 'CARpeater'
                : entry.value),
            subtitle: Text('${entry.key.substring(0, 8)}…${entry.key.substring(56)}'),
            trailing: IconButton(
              tooltip: 'Forget saved CARpeater',
              icon: const Icon(Icons.delete_outline),
              onPressed: locked ? null : () => forget(entry.key),
            ),
          ),
        if (dormant != null)
          ListTile(
            leading: const Icon(Icons.restore),
            title: const Text('Restore saved CARpeater'),
            subtitle: Text('${dormant.substring(0, 8)} · Off. Restore to filter and share.'),
            onTap: locked || cars.length >= UserPreferences.maxSavedCarpeaters
                ? null : () => app.saveCarpeater(dormant, ''),
            trailing: IconButton(
              tooltip: 'Forget saved CARpeater',
              icon: const Icon(Icons.delete_outline),
              onPressed: locked ? null : () => forget(dormant),
            ),
          ),
        ListTile(
          leading: const Icon(Icons.add),
          title: const Text('Add CARpeater'),
          onTap: locked || cars.length >= UserPreferences.maxSavedCarpeaters
              ? null : () => showCarpeaterSetupDialog(context, app),
        ),
        const _SettingsNote('All saved radios are filtered online and offline. '
            'We share their public keys with each region when you connect online, '
            'even if a radio is parked elsewhere. Names stay on this phone.'),
      ]),
      SettingsSectionCard(children: [
        ListTile(
          leading: const Icon(Icons.groups_outlined),
          title: const Text('Regional CARpeaters'),
          subtitle: Text(app.regionalCarpeaterCount == 0
              ? 'None shared for your region yet'
              : '${app.regionalCarpeaterCount} shared'),
          trailing: app.regionalCarpeaterCount == 0
              ? null : const Icon(Icons.chevron_right),
          onTap: app.regionalCarpeaterCount == 0
              ? null : () => _showRegionalCarpeaters(context, app),
        ),
      ]),
      if (app.hasApiSession && app.myCarpeaterReports.isNotEmpty)
        SettingsSectionCard(title: 'My regional reports', children: [
          for (final report in app.myCarpeaterReports)
            CarpeaterReportTile(
              key: ValueKey((report.region, report.key)),
              report: report,
              onChange: app.canChangeCarpeaterReports
                  ? app.changeCarpeaterReport : null,
            ),
        ]),
    ]);
  }

  /// The region's shared CARpeater list, read-only. The regional admin owns it.
  void _showRegionalCarpeaters(
      BuildContext context, AppStateProvider appState) {
    final own = appState.preferences.carpeaterPublicKey;
    final keys = appState.regionalCarpeaters;
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Regional CARpeaters'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                ServerConfig.isAlpha
                    ? 'Shared by wardrivers in your region. Packets through '
                        'your own cars can still credit the repeater behind them.'
                    : 'Shared by wardrivers in your region and always filtered, '
                'even with your own CARpeater filter off. Your regional '
                'admin manages the list.',
                style: TextStyle(fontSize: 12, color: Colors.grey[600]),
              ),
              const SizedBox(height: 8),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: keys.length,
                  itemBuilder: (context, i) {
                    final key = keys[i];
                    final name = appState.repeaterNameForKey(key);
                    return ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(name ?? 'Unknown repeater'),
                      subtitle: Text(key.substring(0, 16),
                          style: const TextStyle(fontFamily: 'monospace')),
                      trailing: (ServerConfig.isAlpha
                              ? appState.preferences.savedCarpeaters.containsKey(key)
                              : key == own)
                          ? const Text('Mine') : null,
                    );
                  },
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}

/// "Name (ABCD1234)" when the zone list knows the key, else the 8-hex prefix.
String _carpeaterLabel(AppStateProvider appState, String key) {
  final name = appState.repeaterNameForKey(key);
  final short = key.substring(0, 8);
  return name != null ? '$name ($short)' : short;
}

/// A personal choice is bound to the member that opened this dialog.
Future<String?> _chooseScope(BuildContext context, String member,
    String? initial, bool enable) {
  var value = initial;
  return showDialog<String>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, refresh) => AlertDialog(
        scrollable: true,
        title: Text('Choose a scope for $member'),
        content: TextFormField(
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          initialValue: initial,
          decoration: const InputDecoration(
            labelText: 'Scope name',
            prefixText: '#',
            helperText: 'Use one name. No spaces or wildcards.',
            helperMaxLines: 2,
          ),
          onChanged: (raw) => refresh(() => value = normalizeFloodScope(raw)),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel')),
          FilledButton(
            onPressed: value == null ? null : () => Navigator.pop(context, value),
            child: Text(enable ? 'Save and enable' : 'Save'),
          ),
        ],
      ),
    ),
  );
}

class _SettingsNote extends StatelessWidget {
  const _SettingsNote(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => ListTile(
        leading: const Icon(Icons.info_outline, size: 21),
        title: Text(text, style: ListTileTheme.of(context).subtitleTextStyle),
      );
}

class _ChoiceTile extends StatelessWidget {
  const _ChoiceTile(
      {required this.icon,
      required this.title,
      this.subtitle,
      required this.value,
      required this.onTap});

  final IconData icon;
  final String title;
  final String? subtitle;
  final String? value;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: subtitle == null ? null : Text(subtitle!),
      trailing: value == null
          ? null
          : Row(mainAxisSize: MainAxisSize.min, children: [
              Text(value!,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant)),
              if (onTap != null) const Icon(Icons.chevron_right),
            ]),
      onTap: onTap,
    );
  }
}

Future<int?> _chooseNumber(
  BuildContext context, {
  required String title,
  required String hint,
  required int selected,
  required List<int> values,
  required String Function(int) label,
  String Function(int)? detail,
}) {
  return showModalBottomSheet<int>(
    context: context,
    showDragHandle: true,
    useSafeArea: true,
    isScrollControlled: true,
    builder: (context) => SafeArea(
      child: ListView(shrinkWrap: true, children: [
        ListTile(
          title: Text(title, style: Theme.of(context).textTheme.titleLarge),
          subtitle: Text(hint),
          trailing: const CloseButton(),
        ),
        for (final n in values)
          ListTile(
            selected: n == selected,
            title: Text(label(n)),
            subtitle: detail == null ? null : Text(detail(n)),
            trailing: Icon(n == selected
                ? Icons.radio_button_checked
                : Icons.radio_button_unchecked),
            onTap: () => Navigator.pop(context, n),
          ),
      ]),
    ),
  );
}

class ScopedFloodSettings extends StatefulWidget {
  const ScopedFloodSettings({super.key});

  @override
  State<ScopedFloodSettings> createState() => _ScopedFloodSettingsState();
}

class _ScopedFloodSettingsState extends State<ScopedFloodSettings> {
  bool _busy = false;

  Future<void> _change(AppStateProvider app, bool enable,
      {bool edit = false}) async {
    if (_busy || app.isTargetedModeRunning) return;
    final member = app.floodMember;
    final personal = app.isConnected &&
        app.regionalFloodScope == null &&
        app.canChooseFloodScope &&
        member != null;
    var name = personal ? app.preferences.personalFloodScopes[member] : null;
    setState(() => _busy = true);
    try {
      if (personal && (edit || (enable && name == null))) {
        name = await _chooseScope(context, member, name, enable);
        if (!mounted || name == null) return;
        if (app.floodMember != member ||
            app.regionalFloodScope != null ||
            !app.canChooseFloodScope ||
            app.isTargetedModeRunning) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('Region changed. Check the current scope.')));
          return;
        }
      }
      final saved = edit && !enable
          ? await app.savePersonalFloodScope(name!)
          : await app.setScopedFloods(enable, scope: enable ? name : null);
      // A paused request already shows the reason beside its retry action.
      final shownInline = app.preferences.includeScopedFloods &&
          !app.scopedFloodsActive &&
          app.floodUnavailableReason != null;
      if (!saved && mounted && !shownInline) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(app.floodUnavailableReason ??
                'Could not update scoped floods.')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppStateProvider>();
    final prefs = app.preferences;
    final member = app.floodMember;
    final active = app.scopedFloodsActive;
    final requested = prefs.includeScopedFloods;
    final paused = app.isConnected && requested && !active;
    final fixed = app.isConnected ? app.regionalFloodScope : null;
    final personal = app.isConnected &&
        app.regionalFloodScope == null &&
        app.canChooseFloodScope &&
        member != null;
    final saved = personal ? prefs.personalFloodScopes[member] : null;
    final locked = _busy || app.isTargetedModeRunning;
    final reason = app.floodUnavailableReason;
    final enable = app.isConnected &&
        !app.floodDisabled &&
        !app.offlineMode &&
        (fixed != null || personal) &&
        (reason == null || app.floodRetryAvailable);
    final minimum = app.minimumFloodInterval;
    final seconds = prefs.scopedFloodInterval.clamp(minimum, 120);

    return SettingsSectionCard(title: 'Scoped Floods', children: [
      SwitchListTile(
        secondary: Icon(PingSymbol.flood.icon,
              color: PingSymbol.flood.accent(context)),
        title: const Text('Include Scoped Floods'),
        subtitle: Text(requested
            ? 'Send floods between direct checks.'
            : 'Test the wider mesh with occasional flood pings.'),
        value: requested,
        onChanged:
            !locked && (requested || enable) ? (on) => _change(app, on) : null,
      ),
      if (paused && enable && !locked)
        ListTile(
          leading: const Icon(Icons.play_circle_outline),
          title: Text(personal && saved == null
              ? 'Set scope and resume'
              : 'Resume floods'),
          onTap: () => _change(app, true),
        ),
      ListTile(
        leading: const Icon(Icons.tag),
        title: const Text('Wardriving scope'),
        subtitle: Text(fixed != null
            ? '#$fixed · Set by $member'
            : personal
                ? (saved == null
                    ? 'Set Scope'
                    : '#$saved · Your scope for $member')
                : (app.isConnected
                    ? 'Unavailable in this region'
                    : 'Checked on connection')),
        trailing: fixed != null
            ? const Icon(Icons.lock_outline)
            : personal
                ? const Icon(Icons.edit_outlined)
                : null,
        onTap:
            personal && !locked ? () => _change(app, active, edit: true) : null,
      ),
      if (active)
        _ChoiceTile(
          icon: Icons.timer_outlined,
          title: 'Flood interval',
          value: '$seconds seconds',
          onTap: locked || app.autoPingEnabled
              ? null
              : () async {
                  final value = await _chooseNumber(
                    context,
                    title: 'Flood interval',
                    hint: 'Discovery stays at 30 seconds.',
                    selected: seconds,
                    values: [
                      for (final n in const [30, 60, 120])
                        if (n >= minimum) n
                    ],
                    label: (n) => '$n seconds',
                    detail: (n) => switch (n) {
                      30 => 'Up to two floods per minute',
                      60 => 'Default · One flood per minute',
                      _ => 'One flood every two minutes',
                    },
                  );
                  if (!mounted ||
                      value == null ||
                      app.autoPingEnabled ||
                      app.isTargetedModeRunning ||
                      !app.scopedFloodsActive ||
                      app.floodMember != member ||
                      value < app.minimumFloodInterval) {
                    return;
                  }
                  app.updatePreferences(
                      app.preferences.copyWith(scopedFloodInterval: value));
                },
        ),
      _SettingsNote(!app.isConnected
          ? 'Connect to a radio to check flood availability.'
          : app.isTargetedModeRunning
              ? 'Stop Trace to change this setting.'
              : paused
                  ? 'Floods paused. ${reason ?? "Discovery continues during a drive."}'
                  : reason ??
                      (active
                          ? 'Discovery runs every 30 seconds, even when floods pause.'
                          : 'Floods need an available slot. Direct checks work without one.')),
    ]);
  }
}

void openWardrivingSettings(BuildContext context, {bool advanced = false}) {
  Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => ServerConfig.isAlpha && advanced
          ? const WardrivingSettingsPage._(_Page.advanced)
          : const WardrivingSettingsPage()));
}


/// The legacy companion setting cannot determine profile visibility.
class RadioNameSwitch extends StatelessWidget {
  const RadioNameSwitch({super.key});

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    final prefs = appState.preferences;
    final isAutoMode = appState.autoPingEnabled;
    return SwitchListTile(
      secondary: const Icon(Icons.visibility_off),
      title: const Text(ServerConfig.isAlpha
          ? 'Use “Anonymous” on the radio'
          : 'Anonymous Mode'),
      subtitle: ServerConfig.isAlpha
          ? const Text(
              'Asks the radio to change its advertised name. Check your radio to confirm.')
          : Text(prefs.anonymousMode
              ? 'Device broadcasts as "Anonymous"'
              : 'Device uses its real name'),
      value: prefs.anonymousMode,
      onChanged: isAutoMode
          ? null
          : (value) {
              if (value) {
                _showEnableAnonymousConfirmation(context, appState);
              } else {
                if (appState.connectionStatus == ConnectionStatus.connected) {
                  _showDisableAnonymousConfirmation(context, appState);
                } else {
                  appState.setAnonymousMode(false);
                }
              }
            },
    );
  }

  void _showEnableAnonymousConfirmation(
      BuildContext context, AppStateProvider appState) {
    final isConnected = appState.connectionStatus == ConnectionStatus.connected;
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text(ServerConfig.isAlpha
            ? 'Use “Anonymous” on the radio?'
            : 'Enable Anonymous Mode?'),
        content: Text(
          ServerConfig.isAlpha
              ? 'This changes your session name and radio advertisements to “Anonymous”. It does not make your profile private. MeshMapper still receives the radio key and location. '
                  '${isConnected ? 'Your radio will disconnect and reconnect. ' : ''}'
                  'Use Disconnect to restore its name. An unexpected disconnect can leave the radio named “Anonymous”.'
              : 'Your session and radio advertisements will use "Anonymous". '
                  'Other mesh users will not see your companion name, and you will '
                  'not appear on the public leaderboard.\n\n'
                  'Your public key is still sent to authenticate your session, and '
                  'your sessions and pings are still recorded against it. Anonymous '
                  'Mode does not hide radio paths or a location you choose to broadcast. Mapping pings never include a name.\n\n'
                  '${isConnected ? 'Your device will disconnect and reconnect automatically.\n\n' : ''}'
                  'If the app crashes or BLE disconnects unexpectedly, your device '
                  'may remain named "Anonymous" until you reconnect and properly disconnect. '
                  'Always use the Disconnect button to restore your device name.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              appState.setAnonymousMode(true);
            },
            style: TextButton.styleFrom(foregroundColor: Colors.orange),
            child: const Text('Enable'),
          ),
        ],
      ),
    );
  }

  void _showDisableAnonymousConfirmation(
      BuildContext context, AppStateProvider appState) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text(ServerConfig.isAlpha
            ? 'Restore the radio name?'
            : 'Disable Anonymous Mode?'),
        content: const Text(
          'This will disconnect and reconnect your device to restore your companion name. Continue?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              appState.setAnonymousMode(false);
            },
            child: const Text('Continue'),
          ),
        ],
      ),
    );
  }
}
