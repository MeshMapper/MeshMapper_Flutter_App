import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/connection_state.dart';
import '../models/remembered_device.dart';
import '../models/user_preferences.dart';
import '../providers/app_state_provider.dart';
import '../services/precise_location_gate.dart';
import '../services/server_config.dart';
import '../utils/alpha_actions.dart';
import '../utils/debug_logger_io.dart';
import '../utils/distance_formatter.dart';
import '../utils/slots_chip.dart';
import '../utils/connection_messages.dart';
import '../utils/store_links.dart';
import '../services/bluetooth/bluetooth_service.dart';
import '../services/location_consent.dart';
import '../services/permission_disclosure_service.dart';
import '../services/transport/android_serial_service.dart';
import '../services/transport/tcp_service.dart';
import '../services/transport/web_serial_factory.dart';
import '../widgets/alpha_info.dart';
import '../widgets/offline_mode_toggle.dart';
import '../widgets/regional_config_card.dart';
import '../widgets/update_required_panel.dart';
import 'connected_radio.dart';
import 'settings/connection_antenna.dart';
import 'onboarding/onboarding_prompt_gate.dart';

/// BLE device selection and connection screen
class ConnectionScreen extends StatefulWidget {
  const ConnectionScreen({super.key, this.allowAntennaPrompt = true});

  final bool allowAntennaPrompt;

  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends State<ConnectionScreen>
    with WidgetsBindingObserver {
  final _tcpHostController = TextEditingController();
  final _tcpPortController = TextEditingController(text: '5000');
  bool _tcpConnecting = false;
  bool _retryingGps = false;
  Future<List<Map<String, dynamic>>>? _usbDevicesFuture;
  Future<List<SavedTcpConnection>>? _savedTcpFuture;
  final _onboardingCoordinator = OnboardingGuideCoordinator.shared;
  bool _pathHashWarningScheduled = false;
  bool _antennaPromptScheduled = false;
  int? _promptedConnection;

  // The tab stays mounted behind the map. Defer to startup, registration
  // and radio warnings, then ask once per connection, even after dismissal.
  void _offerAntennaSetup(AppStateProvider app) {
    if (!ServerConfig.isAlpha) return;
    final connection = app.antennaSetupConnection;
    if (connection == null ||
        connection == _promptedConnection ||
        _antennaPromptScheduled) {
      return;
    }

    bool ready() =>
        widget.allowAntennaPrompt &&
        app.antennaSetupConnection == connection &&
        !app.preferences.externalAntennaSet &&
        !_onboardingCoordinator.isReserved &&
        app.pendingPathHashWarning == null &&
        !app.isZoneTransferInProgress &&
        !app.isInZoneGracePeriod &&
        !app.autoPingEnabled &&
        ModalRoute.isCurrentOf(context) == true;
    if (!ready()) return;

    _antennaPromptScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _antennaPromptScheduled = false;
      if (!mounted || !ready()) return;
      _promptedConnection = connection;
      showAntennaPositionPicker(context, app);
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _onboardingCoordinator.addListener(_onOnboardingChanged);
    _savedTcpFuture = TcpService.getSavedConnections();
  }

  @override
  void dispose() {
    _tcpHostController.dispose();
    _tcpPortController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _onboardingCoordinator.removeListener(_onOnboardingChanged);
    super.dispose();
  }

  void _onOnboardingChanged() {
    if (mounted && !_onboardingCoordinator.isReserved) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Re-check GPS when app returns from settings (permission denied or location disabled)
      final appState = context.read<AppStateProvider>();
      if (appState.gpsStatus == GpsStatus.permissionDenied ||
          appState.gpsStatus == GpsStatus.disabled) {
        appState.restartGpsAfterPermission();
      }
    }
  }

  /// Request location permission. Tries the system prompt first and opens the
  /// app settings when it is permanently denied, or when the request came back
  /// denied without a dialog ever being shown (Android stops prompting after
  /// two refusals but can still report plain `denied`).
  Future<void> _requestLocationPermission(AppStateProvider appState) async {
    // Check current permission status
    LocationPermission permission = await Geolocator.checkPermission();

    // The disclosure comes before every system prompt and until it is agreed
    // to, even with location granted (Google Play), except on web.
    if (!kIsWeb &&
        LocationConsent.needsDisclosure(
          agreed: await LocationConsent.hasAgreed(),
          aboutToRequest: permission == LocationPermission.denied,
        )) {
      if (!mounted) return;
      final agreed =
          await PermissionDisclosureService.showLocationDisclosure(context);
      if (!agreed) return;
    }

    // If denied (not permanently), try requesting again
    if (permission == LocationPermission.denied) {
      final stopwatch = Stopwatch()..start();
      permission = await Geolocator.requestPermission();
      stopwatch.stop();
      debugLog('[GPS] Location permission request returned $permission '
          'after ${stopwatch.elapsedMilliseconds}ms');
      if (permission == LocationPermission.denied &&
          PermissionDisclosureService.deniedWithoutDialog(stopwatch.elapsed)) {
        // No dialog was shown, so a person cannot have just refused. Without
        // this the button silently did nothing on every tap.
        debugLog('[GPS] Location denied without a system dialog, '
            'opening app settings');
        await Geolocator.openAppSettings();
        return;
      }
    }

    // If permanently denied, open app settings
    if (permission == LocationPermission.deniedForever) {
      debugLog('[GPS] Location permanently denied, opening app settings');
      await Geolocator.openAppSettings();
      return;
    }

    // If granted, restart GPS service
    if (permission == LocationPermission.always ||
        permission == LocationPermission.whileInUse) {
      await appState.restartGpsAfterPermission();
    }
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();

    _offerAntennaSetup(appState);
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: () => FocusScope.of(context).unfocus(),
      child: Scaffold(
        appBar: AppBar(
          toolbarHeight: 40,
          title: const Text('Connection', style: TextStyle(fontSize: 18)),
          automaticallyImplyLeading: false,
        ),
        body: _buildBody(context, appState),
      ),
    );
  }

  Widget _buildBody(BuildContext context, AppStateProvider appState) {
    if (!kIsWeb &&
        !appState.isConnected &&
        appState.connectionError == null &&
        appState.grants != null &&
        appState.verifying) {
      return Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
        const CircularProgressIndicator(),
        const SizedBox(height: 12),
        const Text('Verifying upload access'),
        TextButton(
            onPressed: appState.cancelVerification,
            child: const Text('Cancel')),
      ]));
    }
    // Reconnecting and connection progress don't show the zone bar or bottom bar
    if (appState.connectionStep == ConnectionStep.reconnecting) {
      return _buildReconnectingView(context, appState);
    }
    if (appState.connectionStep != ConnectionStep.disconnected &&
        appState.connectionStep != ConnectionStep.connected &&
        appState.connectionStep != ConnectionStep.disconnecting &&
        appState.connectionStep != ConnectionStep.error) {
      return _buildConnectionProgress(context, appState);
    }

    // All other states: zone bar top, content middle, action bar bottom
    return Column(
      children: [
        _buildZoneStatusBar(context, appState),
        Expanded(child: _buildStateContent(context, appState)),
        _buildBottomBar(context, appState),
      ],
    );
  }

  /// Routes to the correct sub-view (zone bar is already rendered above)
  Widget _buildStateContent(BuildContext context, AppStateProvider appState) {
    // Show zone transfer in progress
    if (appState.isZoneTransferInProgress) {
      return _buildZoneTransferView(context, appState);
    }

    // Show zone grace period state
    if (appState.isInZoneGracePeriod) {
      return _buildZoneGraceView(context, appState);
    }

    // Show disconnecting state
    if (appState.connectionStep == ConnectionStep.disconnecting) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text('Disconnecting...'),
          ],
        ),
      );
    }

    // Show connected state
    if (appState.isConnected) {
      final pathWarning = appState.pendingPathHashWarning;
      if (pathWarning != null &&
          !_onboardingCoordinator.isReserved &&
          !_pathHashWarningScheduled) {
        _pathHashWarningScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _pathHashWarningScheduled = false;
          if (!mounted) return;
          // A guide may have reserved the lane since this frame was built.
          if (_onboardingCoordinator.isReserved || !appState.isConnected) {
            return;
          }
          final pendingWarning = appState.pendingPathHashWarning;
          if (pendingWarning == null) return;
          _showPathHashWarning(
              context, pendingWarning.hopBytes, pendingWarning.reason);
          appState.clearPathHashWarning();
        });
      }
      return _buildConnectedInfo(context, appState);
    }

    // Airborne block outranks a connect error: the device list's Airborne
    // panel says why Connect is off and when it comes back, where the error
    // card would title it "Connection Failed".
    if (appState.isAirborne) {
      return _buildDeviceList(context, appState);
    }

    // The server refused this build: an update panel, not an error card
    final updateRequirement = appState.appUpdateRequirement;
    if (updateRequirement != null) {
      return UpdateRequiredPanel(
        requirement: updateRequirement,
        onUpdate: _openStoreLink,
        onBack: () => appState.startScan(),
      );
    }

    // Show error
    if (appState.connectionError != null) {
      return _buildError(context, appState);
    }

    // Show device list
    return _buildDeviceList(context, appState);
  }

  /// Persistent bottom action bar: transport picker + offline toggle + action button
  Widget _buildBottomBar(BuildContext context, AppStateProvider appState) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    // Landscape has little vertical room: stacking the transport picker under
    // the action row pushed the Scan/Connect button off-screen, making it
    // impossible to reconnect after a drop (#356). In landscape, keep the
    // picker, offline toggle, and action button on a single row so the action
    // button is always reachable.
    if (isLandscape) {
      final showPicker =
          !appState.isConnected && _availableTransports().length > 1;
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
        child: Row(
          children: [
            if (showPicker) ...[
              Expanded(child: _buildTransportPicker(context, appState)),
              const SizedBox(width: 8),
            ],
            const Expanded(child: OfflineModeToggle()),
            const SizedBox(width: 8),
            Expanded(child: _buildActionButton(context, appState)),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Expanded(child: OfflineModeToggle()),
              const SizedBox(width: 12),
              Expanded(child: _buildActionButton(context, appState)),
            ],
          ),
          if (!appState.isConnected) ...[
            const SizedBox(height: 8),
            _buildTransportPicker(context, appState),
          ],
        ],
      ),
    );
  }

  /// The right-side action button: Scan/Connect, Cancel, or Disconnect
  Widget _buildActionButton(BuildContext context, AppStateProvider appState) {
    if (appState.connectionStep == ConnectionStep.disconnecting) {
      return _buildBottomButton(
        icon: Icons.hourglass_top,
        label: 'Disconnecting',
        color: Colors.grey,
        onPressed: null,
      );
    }

    if (appState.isConnected) {
      return _buildBottomButton(
        icon: Icons.link_off,
        label: 'Disconnect',
        color: Colors.red,
        onPressed: () async => await appState.disconnect(flushQueue: true),
      );
    }

    if (appState.isScanning) {
      return _buildBottomButton(
        icon: Icons.close,
        label: 'Cancel',
        color: ServerConfig.isAlpha ? Theme.of(context).colorScheme.onSurfaceVariant : Colors.red,
        onPressed: () => appState.stopScan(),
      );
    }

    final canConnect = appState.connectionStep == ConnectionStep.disconnected &&
        !appState.isAutoReconnecting &&
        !appState.isAirborne &&
        (!appState.maintenanceMode || appState.offlineMode) &&
        (appState.offlineMode || appState.inZone == true);

    switch (appState.selectedTransport) {
      case TransportType.ble:
        return _buildBottomButton(
          icon: Icons.bluetooth_searching,
          label: 'Scan',
          color: Theme.of(context).colorScheme.primary,
          onPressed: canConnect && !appState.isBluetoothOff
              ? () => appState.startScan()
              : null,
        );
      case TransportType.tcp:
        final hostFilled = _tcpHostController.text.trim().isNotEmpty;
        return _buildBottomButton(
          icon: Icons.lan,
          label: _tcpConnecting ? 'Connecting' : 'Connect',
          color: Theme.of(context).colorScheme.primary,
          onPressed: canConnect && hostFilled && !_tcpConnecting
              ? () => _connectTcp(appState)
              : null,
        );
      case TransportType.usbSerial:
        if (kIsWeb) {
          return _buildBottomButton(
            icon: Icons.usb,
            label: 'Connect',
            color: Theme.of(context).colorScheme.primary,
            onPressed: canConnect ? () => _connectWebSerial(appState) : null,
          );
        }
        return _buildBottomButton(
          icon: Icons.refresh,
          label: 'Refresh',
          color: Theme.of(context).colorScheme.primary,
          onPressed: canConnect
              ? () => setState(() {
                    _usbDevicesFuture =
                        AndroidSerialService.getAvailablePorts();
                  })
              : null,
        );
    }
  }

  /// Styled button matching OfflineModeToggle shape
  Widget _buildBottomButton({
    required IconData icon,
    required String label,
    required Color color,
    VoidCallback? onPressed,
  }) {
    final enabled = onPressed != null;
    final effectiveColor = enabled ? color : Colors.grey;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: effectiveColor.withValues(alpha: 0.15),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: effectiveColor.withValues(alpha: 0.4)),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: effectiveColor),
              const SizedBox(width: 8),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: effectiveColor,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildConnectionProgress(
      BuildContext context, AppStateProvider appState) {
    final step = appState.connectionStep;
    final totalSteps = ConnectionStepExtension.totalSteps;
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    return SafeArea(
      child: Center(
        child: Padding(
          padding: EdgeInsets.all(isLandscape ? 16 : 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              SizedBox(height: isLandscape ? 12 : 24),
              Text(
                step.description,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              SizedBox(height: isLandscape ? 8 : 16),
              SizedBox(
                width: isLandscape ? 300 : double.infinity,
                child: LinearProgressIndicator(
                  value: step.stepNumber / totalSteps,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'Step ${step.stepNumber} of $totalSteps',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              // Only the wait for the radio can be cancelled. Past it the
              // handshake has its own cleanup and finishes on its own.
              if (appState.canCancelConnect ||
                  appState.isCancellingConnect) ...[
                SizedBox(height: isLandscape ? 16 : 24),
                OutlinedButton(
                  onPressed: appState.isCancellingConnect
                      ? null
                      : () => appState.cancelConnect(),
                  child: Text(
                      appState.isCancellingConnect ? 'Cancelling' : 'Cancel'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildZoneGraceView(BuildContext context, AppStateProvider appState) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    final nearestName = appState.nearestZoneName;
    final nearestDistance = appState.nearestZoneDistanceKm;
    final hasNearestInfo = nearestName != null && nearestDistance != null;

    return SafeArea(
      child: Center(
        child: Padding(
          padding: EdgeInsets.all(isLandscape ? 16 : 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.location_off,
                color: Colors.orange.shade400,
                size: isLandscape ? 28 : 36,
              ),
              SizedBox(height: isLandscape ? 12 : 20),
              Text(
                'Out of Zone',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              if (hasNearestInfo) ...[
                const SizedBox(height: 8),
                Text(
                  'Nearest: $nearestName (${nearestDistance.toStringAsFixed(1)} km)',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context)
                            .colorScheme
                            .onSurface
                            .withValues(alpha: 0.7),
                      ),
                  textAlign: TextAlign.center,
                ),
              ],
              SizedBox(height: isLandscape ? 12 : 16),
              Text(
                appState.zoneGraceCountdownFormatted,
                style: TextStyle(
                  color: Colors.orange.shade400,
                  fontSize: isLandscape ? 22 : 28,
                  fontWeight: FontWeight.bold,
                ),
              ),
              SizedBox(height: isLandscape ? 8 : 12),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.5),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'Searching for zone...',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: 0.5),
                        ),
                  ),
                ],
              ),
              SizedBox(height: isLandscape ? 16 : 24),
              OutlinedButton(
                onPressed: () => appState.cancelZoneGracePeriod(),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildZoneTransferView(
      BuildContext context, AppStateProvider appState) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    final from = appState.zoneTransferFrom ?? '?';
    final to = appState.zoneTransferTo ?? '?';

    return SafeArea(
      child: Center(
        child: Padding(
          padding: EdgeInsets.all(isLandscape ? 16 : 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              SizedBox(height: isLandscape ? 12 : 24),
              Text(
                'Changing Zone...',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(
                '$from → $to',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.7),
                    ),
              ),
              SizedBox(height: isLandscape ? 8 : 12),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.5),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'Re-authenticating...',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: 0.5),
                        ),
                  ),
                ],
              ),
              SizedBox(height: isLandscape ? 16 : 24),
              OutlinedButton(
                onPressed: () => appState.cancelZoneTransfer(),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildReconnectingView(
      BuildContext context, AppStateProvider appState) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    final deviceName = appState.rememberedDevice?.displayName ?? 'device';

    return SafeArea(
      child: Center(
        child: Padding(
          padding: EdgeInsets.all(isLandscape ? 16 : 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              SizedBox(height: isLandscape ? 12 : 24),
              Text(
                'Reconnecting...',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(
                'Attempt ${appState.reconnectAttempt} of 3',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.7),
                    ),
              ),
              const SizedBox(height: 4),
              Text(
                deviceName,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.5),
                    ),
              ),
              SizedBox(height: isLandscape ? 16 : 24),
              OutlinedButton(
                onPressed: () => appState.cancelAutoReconnect(),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildConnectedInfo(BuildContext context, AppStateProvider appState) {
    // Get device name - uses displayDeviceName which prefers SelfInfo name over BLE advertisement name
    final deviceName = appState.displayDeviceName ?? 'Unknown';

    // Extract version from firmware version string (v7+), fall back to manufacturer string
    String? version;
    final fwString = appState.firmwareVersionString;
    if (fwString != null && fwString.isNotEmpty) {
      final semverMatch = RegExp(r'(\d+\.\d+\.\d+)').firstMatch(fwString);
      if (semverMatch != null) {
        version = semverMatch.group(1);
      } else {
        final nightlyMatch =
            RegExp(r'(nightly-[a-f0-9]+)').firstMatch(fwString);
        if (nightlyMatch != null) {
          version = nightlyMatch.group(1);
        }
      }
    }
    if (version == null) {
      final manufacturerString = appState.manufacturerString;
      if (manufacturerString != null) {
        final versionRegex =
            RegExp(r'(v[\d.]+|nightly-[a-f0-9]+|\d+\.\d+\.\d+)');
        final match = versionRegex.firstMatch(manufacturerString);
        if (match != null) {
          version = match.group(1);
        }
      }
    }

    final hardware = appState.deviceModel?.shortName ??
        appState.manufacturerString ??
        'Unknown';
    final platform = appState.deviceModel?.platform;
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    final prefs = appState.preferences;
    final isAutoMode = appState.autoPingEnabled;
    final isPowerSet = prefs.autoPowerSet ||
        prefs.powerLevelSet ||
        appState.deviceModel != null;

    final deviceSummaryCard = ServerConfig.isAlpha
        ? ConnectedRadio(
            app: appState,
            name: deviceName,
            hardware: _buildDetailChip(context, Icons.memory, hardware),
            version: version == null ? null : _buildDetailChip(context, Icons.code, version),
            platform: platform == null ? null : _buildDetailChip(context, Icons.developer_board, platform),
            power: isPowerSet ? prefs.powerLevelDisplay : 'Set power',
            editPower: isAutoMode
                ? null
                : () => _showPowerLevelSelector(context, appState),
            explainAuth: (type) => _showAuthMethodInfo(context, type),
          )
        : _buildLegacyRadio(context, appState, deviceName, hardware, version,
            platform, isPowerSet, isAutoMode, prefs);

    // Use the same scoped-flood policy as Advanced. The companion's default
    // scope is unrelated to the names permitted for wardriving.
    final member = ServerConfig.isAlpha ? appState.floodMember : null;
    final canChoose = member != null && appState.canChooseFloodScope;
    final channelsCard = RegionalConfigCard(
      zoneName: appState.offlineMode ? null : appState.zoneName,
      zoneCode: appState.offlineMode ? null : appState.zoneCode,
      groupCode: appState.offlineMode ? null : appState.zoneGroupCode,
      // Switching offline keeps the current RX validator until disconnect.
      channels: !ServerConfig.isAlpha && appState.offlineMode
          ? [] : appState.regionalChannels,
      scope: appState.offlineMode
          ? null
          : ServerConfig.isAlpha
              ? appState.regionalFloodScope
              : appState.scope,
      canChooseScope: canChoose,
      personalScope: canChoose ? prefs.personalFloodScopes[member] : null,
      isOfflineMode: appState.offlineMode,
      compact: true,
    );

    if (isLandscape) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: SingleChildScrollView(child: deviceSummaryCard),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: SingleChildScrollView(child: channelsCard),
              ),
            ],
          ),
        ),
      );
    }

    // Portrait: compact vertical layout (bottom bar provided by _buildBody)
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, ServerConfig.isAlpha ? 10 : 16, 16, ServerConfig.isAlpha ? 8 : 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          deviceSummaryCard,
          const SizedBox(height: ServerConfig.isAlpha ? 10 : 12),
          channelsCard,
        ],
      ),
    );
  }

  Widget _buildLegacyRadio(
    BuildContext context,
    AppStateProvider appState,
    String deviceName,
    String hardware,
    String? version,
    String? platform,
    bool isPowerSet,
    bool isAutoMode,
    UserPreferences prefs,
  ) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            // Header: BT icon + name/status
            Row(
              children: [
                const Icon(Icons.bluetooth_connected,
                    color: Colors.green, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        deviceName,
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        'Connected',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: Colors.green,
                            ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),

            // Detail chips: hardware, version, platform
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                _buildDetailChip(context, Icons.memory, hardware),
                if (version != null)
                  _buildDetailChip(context, Icons.code, version),
                if (platform != null)
                  _buildDetailChip(context, Icons.developer_board, platform),
              ],
            ),

            const SizedBox(height: 4),
            _buildPowerRow(context, appState, isPowerSet, isAutoMode, prefs),

            // Radio config row (freq/bandwidth/SF/CR), under Power Level
            if (appState.radioConfigDisplay != null) ...[
              const SizedBox(height: 4),
              _buildRadioRow(context, appState.radioConfigDisplay!),
            ],

            // Public key row
            if (appState.devicePublicKey != null) ...[
              const SizedBox(height: 8),
              _buildPublicKeyRow(context, appState.devicePublicKey!),
            ],

            // Registered via row
            if (!appState.offlineMode && !appState.txAllowed) ...[
              const SizedBox(height: 8),
              Text(appState.mappingHoldMessage,
                  style: Theme.of(context).textTheme.bodySmall),
            ],
            if (appState.authType != null && !appState.offlineMode) ...[
              const SizedBox(height: 4),
              _buildAuthTypeRow(context, appState.authType!),
            ],
          ],
        ),
      ),
    );
  }

  /// Power level row matching Registered via / Public Key format
  Widget _buildPowerRow(
    BuildContext context,
    AppStateProvider appState,
    bool isPowerSet,
    bool isAutoMode,
    UserPreferences prefs,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        onTap: isAutoMode
            ? null
            : () => _showPowerLevelSelector(context, appState),
        borderRadius: BorderRadius.circular(4),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const SizedBox(
                width: 120,
                child: Text(
                  'Power Level',
                  style: TextStyle(fontWeight: FontWeight.w500),
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.bolt,
                      size: 16,
                      color:
                          isPowerSet ? Colors.amber.shade700 : Colors.orange),
                  const SizedBox(width: 4),
                  Text(
                    isPowerSet
                        ? prefs.powerLevelDisplay
                        : 'Unknown - tap to set',
                    style: TextStyle(
                      fontWeight: FontWeight.w500,
                      color: isPowerSet ? null : Colors.orange,
                    ),
                  ),
                  if (prefs.autoPowerSet) ...[
                    const SizedBox(width: 4),
                    const Icon(Icons.auto_awesome,
                        size: 14, color: Colors.green),
                    const SizedBox(width: 2),
                    const Text(
                      'Auto',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.green,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ] else if (prefs.powerLevelSet &&
                      !prefs.autoPowerSet &&
                      appState.deviceModel != null) ...[
                    const SizedBox(width: 4),
                    const Icon(Icons.edit, size: 14, color: Colors.orange),
                    const SizedBox(width: 2),
                    const Text(
                      'Override',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.orange,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                  if (!isAutoMode) ...[
                    const SizedBox(width: 4),
                    const Icon(Icons.chevron_right,
                        size: 16, color: Colors.grey),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Radio configuration row (frequency/bandwidth/SF/CR), shown under Power Level.
  /// Read-only — the app only reports the device's radio settings, never changes them.
  /// The value ("910.525 MHz · 62.5 kHz · SF7 · CR5") is split onto two tidy lines —
  /// freq + bandwidth, then SF + CR — so it never wraps mid-value in the narrow card.
  Widget _buildRadioRow(BuildContext context, String value) {
    final parts = value.split(' · ');
    final line1 = parts.length >= 2 ? parts.take(2).join(' · ') : value;
    final line2 = parts.length > 2 ? parts.skip(2).join(' · ') : '';
    const valueStyle = TextStyle(fontWeight: FontWeight.w500);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(
              width: 120,
              child: Text(
                'Radio',
                style: TextStyle(fontWeight: FontWeight.w500),
              ),
            ),
            Icon(Icons.radio, size: 16, color: Colors.blue.shade400),
            const SizedBox(width: 4),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(line1, style: valueStyle),
                  if (line2.isNotEmpty) Text(line2, style: valueStyle),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Small detail chip with icon + text
  Widget _buildDetailChip(BuildContext context, IconData icon, String text) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 11,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPublicKeyRow(BuildContext context, String publicKey) {
    // Show truncated key for display (first 8 + ... + last 8)
    final displayKey = publicKey.length > 16
        ? '${publicKey.substring(0, 8)}...${publicKey.substring(publicKey.length - 8)}'
        : publicKey;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          const SizedBox(
            width: 120,
            child: Text(
              'Public Key',
              style: TextStyle(fontWeight: FontWeight.w500),
            ),
          ),
          Expanded(
            child: InkWell(
              onTap: () async {
                await Clipboard.setData(ClipboardData(text: publicKey));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Public key copied to clipboard'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                }
              },
              borderRadius: BorderRadius.circular(4),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      displayKey,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Icons.copy,
                      size: 14,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAuthTypeRow(BuildContext context, String authType) {
    // Icon and color based on auth type
    IconData icon;
    Color color;
    String displayText;

    switch (authType) {
      case 'API':
        icon = Icons.cloud_done;
        color = Colors.blue;
        displayText = 'API';
      case 'Mesh':
        icon = Icons.cell_tower;
        color = Colors.green;
        displayText = 'Mesh';
      case 'Manual':
        icon = Icons.person;
        color = Colors.orange;
        displayText = 'Manual';
      default:
        icon = Icons.verified_user;
        color = Colors.grey;
        displayText = authType;
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        onTap: () => _showAuthMethodInfo(context, authType),
        borderRadius: BorderRadius.circular(4),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(
            children: [
              const SizedBox(
                width: 120,
                child: Text(
                  'Registered via',
                  style: TextStyle(fontWeight: FontWeight.w500),
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 16, color: color),
                  const SizedBox(width: 4),
                  Text(
                    displayText,
                    style: TextStyle(
                      color: color,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(width: 4),
                  const Icon(Icons.info_outline, size: 14, color: Colors.grey),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showAuthMethodInfo(BuildContext context, String currentType) {
    if (ServerConfig.isAlpha) {
      showAlphaInfo(context, title: 'Registration Methods',
          message: 'Registered via $currentType.\n\n'
              'Mesh means an observer heard your radio’s signed advert over the mesh.\n\n'
              'API means MeshMapper verified a signed advert sent through the app.\n\n'
              'Manual means an administrator added your radio.');
      return;
    }

    showModalBottomSheet(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Header with close button
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 8, 12),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.blue.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(10),
                      border:
                          Border.all(color: Colors.blue.withValues(alpha: 0.4)),
                    ),
                    child: const Icon(Icons.verified_user,
                        color: Colors.blue, size: 20),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Registration Methods',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            // Content
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildAuthMethodItem(
                      context: context,
                      icon: Icons.cell_tower,
                      color: Colors.green,
                      title: 'Mesh',
                      trustLevel: 'Most trusted',
                      description:
                          'Your companion\'s signed advert was heard over the mesh by a LetsMesh Observer and collected via MQTT. This confirms your radio is actively participating in the network.',
                      isCurrentType: currentType == 'Mesh',
                    ),
                    const SizedBox(height: 12),
                    _buildAuthMethodItem(
                      context: context,
                      icon: Icons.cloud_done,
                      color: Colors.blue,
                      title: 'API',
                      trustLevel: 'Trusted',
                      description:
                          'We registered your companion using a signed advert via the MeshMapper API. We haven\'t heard you over the mesh yet, but your device identity is verified.',
                      isCurrentType: currentType == 'API',
                    ),
                    const SizedBox(height: 12),
                    _buildAuthMethodItem(
                      context: context,
                      icon: Icons.person,
                      color: Colors.orange,
                      title: 'Manual',
                      trustLevel: 'Basic',
                      description:
                          'An administrator manually added your device. Go wardriving to upgrade to Mesh verification!',
                      isCurrentType: currentType == 'Manual',
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAuthMethodItem({
    required BuildContext context,
    required IconData icon,
    required Color color,
    required String title,
    required String trustLevel,
    required String description,
    required bool isCurrentType,
  }) {
    final theme = Theme.of(context);

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: isCurrentType ? color.withValues(alpha: 0.1) : null,
        borderRadius: BorderRadius.circular(8),
        border: isCurrentType
            ? Border.all(color: color.withValues(alpha: 0.4))
            : null,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: color),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: color,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      trustLevel,
                      style: TextStyle(
                        fontSize: 11,
                        color:
                            theme.colorScheme.onSurface.withValues(alpha: 0.6),
                      ),
                    ),
                    if (isCurrentType) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: color,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          'Current',
                          style: TextStyle(
                            fontSize: 10,
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  description,
                  style: TextStyle(
                    fontSize: 13,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _showPowerLevelSelector(
      BuildContext context, AppStateProvider appState) {
    final prefs = appState.preferences;
    final deviceModel = appState.deviceModel;
    // Only show selection if power has been set (auto or manual)
    final isPowerSet =
        prefs.autoPowerSet || prefs.powerLevelSet || deviceModel != null;
    final currentPower = isPowerSet ? prefs.powerDbm : null;
    final recommended = deviceModel?.powerDbm;
    final choices = {
      ...PowerLevel.dbmOptions,
      if (recommended != null) recommended,
      if (currentPower != null) currentPower
    }.toList()
      ..sort();

    // Helper to handle power selection with confirmation for overrides
    void selectPower(int dbm) {
      final value = dbm == recommended && deviceModel != null
          ? deviceModel.power
          : PowerLevel.watts(dbm);
      final isOverride = prefs.autoPowerSet && deviceModel != null;

      // Show override confirmation if changing auto-detected power
      if (isOverride && dbm != recommended) {
        showDialog(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Override Auto-Detected Power?'),
            content: Text(
              'This device was auto-detected as "${deviceModel.shortName}" '
              'which reports ${PowerLevel.display(deviceModel.power)}.\n\n'
              'Are you sure you want to report ${PowerLevel.display(value)} instead?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () {
                  appState.updatePreferences(
                    prefs.copyWith(
                      powerLevel: value,
                      txPower: deviceModel.txPower,
                      autoPowerSet: false, // Clear auto flag on override
                      powerLevelSet: true, // Mark as manually overridden
                    ),
                  );
                  Navigator.pop(context); // Close confirmation
                  Navigator.pop(context); // Close power selector
                },
                child: const Text('Override'),
              ),
            ],
          ),
        );
      } else {
        // Direct selection (no auto-power or same value)
        appState.updatePreferences(
          prefs.copyWith(
            powerLevel: value,
            txPower: deviceModel?.txPower ?? prefs.txPower,
            autoPowerSet: false,
            powerLevelSet: true, // Mark as manually set
          ),
        );
        Navigator.pop(context);
      }
    }

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text(
            ServerConfig.isAlpha ? 'Reported power' : 'Select Power Level'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (ServerConfig.isAlpha)
              const Padding(
                padding: EdgeInsets.only(bottom: 12),
                child: Text(
                    'This value goes into your mapping data. Your radio’s output stays the same.'),
              ),
            // Auto-detection / override info banner
            if (deviceModel != null)
              Container(
                padding: const EdgeInsets.all(12),
                margin: const EdgeInsets.only(bottom: 16),
                decoration: BoxDecoration(
                  color: (prefs.autoPowerSet ? Colors.green : Colors.orange)
                      .withValues(alpha: 0.1),
                  border: Border.all(
                      color: prefs.autoPowerSet ? Colors.green : Colors.orange),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    Icon(
                      prefs.autoPowerSet ? Icons.auto_awesome : Icons.edit,
                      size: 20,
                      color: prefs.autoPowerSet ? Colors.green : Colors.orange,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        prefs.autoPowerSet
                            ? 'Auto-detected: ${deviceModel.shortName} ${PowerLevel.display(deviceModel.power)}'
                            : 'Override active \u2014 ${deviceModel.shortName} auto-detects as ${PowerLevel.display(deviceModel.power)}',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ),

            // Power level options
            RadioGroup<int>(
              groupValue: currentPower,
              onChanged: (value) {
                if (value != null) {
                  selectPower(value);
                }
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: choices.map((power) {
                  final isSelected = power == currentPower;
                  final isRecommended = power == recommended;

                  return RadioListTile<int>(
                    title: Row(
                      children: [
                        Flexible(
                            child: Text(PowerLevel.selectorLabel(
                                PowerLevel.watts(power)))),
                        if (isRecommended) ...[
                          const SizedBox(width: 8),
                          const Icon(Icons.check_circle,
                              size: 16, color: Colors.green),
                        ],
                      ],
                    ),
                    value: power,
                    selected: isSelected,
                  );
                }).toList(),
              ),
            ),

            // Info note
            if (!ServerConfig.isAlpha) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.blue.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.info_outline,
                        size: 16, color: Colors.blue),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'This setting is used for reporting your radio\'s power level in wardriving data. It does not change your radio\'s actual output.',
                        style: TextStyle(fontSize: 11, color: Colors.blue[800]),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
        actions: [
          if (!prefs.autoPowerSet && deviceModel != null)
            TextButton(
              onPressed: () {
                appState.updatePreferences(
                  prefs.copyWith(
                    powerLevel: deviceModel.power,
                    txPower: deviceModel.txPower,
                    autoPowerSet: true,
                    powerLevelSet: false,
                  ),
                );
                Navigator.pop(context);
              },
              child: const Text('Reset to Auto',
                  style: TextStyle(color: Colors.green)),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  /// Opens the store (or release page) the update panel picked.
  Future<void> _openStoreLink(StoreLink link) async {
    debugLog('[UI] Opening update link ${link.uri}');
    try {
      final opened =
          await launchUrl(link.uri, mode: LaunchMode.externalApplication);
      if (!opened) debugWarn('[UI] Could not open update link ${link.uri}');
    } catch (e) {
      debugWarn('[UI] Opening update link failed: $e');
    }
  }

  Widget _buildError(BuildContext context, AppStateProvider appState) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    return SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(isLandscape ? 16 : 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                appState.isNetworkError ? Icons.cloud_off : Icons.error_outline,
                size: isLandscape ? 48 : 64,
                color: appState.isNetworkError ? Colors.orange : Colors.red,
              ),
              SizedBox(height: isLandscape ? 8 : 16),
              Text(
                appState.isNetworkError
                    ? connectionInterrupted
                    : !appState.isAuthError
                        ? 'Connection Failed'
                        : appState.isRadioRegistrationError
                            ? 'Couldn’t register radio'
                            : 'Couldn’t verify access',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(
                appState.isNetworkError
                    ? serverUnreachable
                    : appState.connectionError ?? 'Unknown error',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              SizedBox(height: isLandscape ? 12 : 24),
              ElevatedButton.icon(
                onPressed: () => appState.startScan(),
                icon: const Icon(Icons.refresh),
                label: const Text('Try Again'),
                style: ServerConfig.isAlpha
                    ? ElevatedButton.styleFrom(foregroundColor: AlphaActions.action(context))
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Builds a compact zone status bar matching StatusBar design
  Widget _buildZoneStatusBar(BuildContext context, AppStateProvider appState) {
    final theme = Theme.of(context);

    // Determine zone status
    IconData locationIcon;
    String locationText;
    String? iataCode;
    Color locationColor;
    VoidCallback? locationTap;

    // Airborne block applies in every mode, so it comes first
    if (appState.isAirborne) {
      locationIcon = Icons.airplanemode_active;
      locationText = 'Airborne';
      locationColor = Colors.red;
      // Location off (Not Now on the disclosure, or not granted). This bar is
      // on every tab, so tapping it is the way back to the disclosure and the
      // system prompt; Offline Mode needs location too.
    } else if (appState.gpsStatus == GpsStatus.permissionDenied) {
      locationIcon = Icons.location_disabled;
      locationText = 'Location Off';
      locationColor = Colors.orange;
      locationTap = () => _requestLocationPermission(appState);
      // Offline drives still use GPS.
    } else if (appState.offlineMode) {
      locationIcon = ServerConfig.isAlpha ? Icons.cloud_off : Icons.gps_off;
      locationText = ServerConfig.isAlpha ? 'Offline' : '-';
      locationColor = ServerConfig.isAlpha ? AlphaActions.attention(context) : Colors.grey;
      // Check maintenance mode
    } else if (appState.maintenanceMode) {
      locationIcon = Icons.engineering;
      locationText = 'Maintenance';
      locationColor = Colors.orange;
      // Network error: show wifi off indicator
    } else if (appState.zoneCheckErrorReason == 'network') {
      locationIcon = Icons.wifi_off;
      locationText = 'Can’t reach server';
      locationColor = Colors.red;
      // Clock error: a stale position is a wrong phone clock, not bad GPS
    } else if (appState.zoneCheckErrorReason == 'gps_stale') {
      locationIcon = Icons.schedule;
      locationText = 'Clock Out of Sync';
      locationColor = Colors.orange;
      // GPS error: show GPS issue indicator
    } else if (appState.zoneCheckErrorReason == 'gps_inaccurate') {
      locationIcon = Icons.gps_off;
      locationText = 'GPS Unavailable';
      locationColor = Colors.orange;
      // Show "Checking Zone..." whenever a zone check is in progress
      // This provides consistent UI feedback during both initial and re-checks
    } else if (appState.isCheckingZone) {
      locationIcon = Icons.location_searching;
      locationText = 'Checking Zone...';
      locationColor = Colors.blue;
    } else if (appState.inZone == true) {
      locationIcon = Icons.location_on;
      locationText = appState.displayZoneName ?? 'Unknown';
      iataCode = appState.shortZoneCode;
      locationColor = Colors.green;
    } else if (appState.inZone == false) {
      locationIcon = Icons.location_off;
      locationText = 'Outside Zone';
      locationColor = Colors.orange;
    } else {
      locationIcon = Icons.gps_not_fixed;
      locationText = '...';
      locationColor = Colors.grey;
    }

    // Slots info. Flood is per radio preset and independent of the slot
    // count, so a 0-slot preset with flood on reads "0 Slots", not "Flood Off".
    final slotsChip = slotsChipState(
      authFloodDisabled: appState.floodDisabled,
      zoneFloodDisabled: appState.zoneFloodDisabled,
      slotsAvailable: appState.zoneSlotsAvailable,
      slotsMax: appState.zoneSlotsMax,
    );

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.15),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          children: [
            Expanded(child: LayoutBuilder(builder: (context, constraints) {
              final location = _buildChip(
                icon: locationIcon,
                text: locationText,
                color: locationColor,
                onTap: locationTap,
              );
              final code = iataCode;
              final region = code == null ? null : _buildChip(
                icon: Icons.flight,
                text: code,
                color: Colors.blue,
              );
              // Keep the group code readable beside the pinned capacity chip.
              if (ServerConfig.isAlpha && region != null &&
                  constraints.maxWidth < MediaQuery.textScalerOf(context).scale(130)) {
                return Wrap(spacing: 8, runSpacing: 4, children: [location, region]);
              }
              return Row(children: [
                Flexible(child: location),
                if (region != null) ...[const SizedBox(width: 8), region],
              ]);
            })),

            if (!ServerConfig.isAlpha || !appState.offlineMode) ...[
              const SizedBox(width: 8),
              _buildChip(
                icon: slotsChip.icon,
                text: slotsChip.label,
                color: slotsChip.color,
                onTap: slotsChip.tappable
                    ? () => _showFloodDisabledInfo(context)
                    : null,
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// Builds a chip matching StatusBar design
  Widget _buildChip({
    required IconData icon,
    required String text,
    required Color color,
    VoidCallback? onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: ServerConfig.isAlpha ? 6 : 8, vertical: 4),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withValues(alpha: 0.4)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                text,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: ServerConfig.isAlpha ? 11.5 : 12,
                  letterSpacing: ServerConfig.isAlpha ? 0 : null,
                  fontWeight: FontWeight.w600,
                  color: color,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Explains a flood veto for the radio's current preset.
  ///
  /// The chip has room for eight characters, which cannot say that Trace Mode
  /// still works, so the detail lives here. Layout mirrors
  /// [_showAuthMethodInfo].
  void _showFloodDisabledInfo(BuildContext context) {
    if (ServerConfig.isAlpha) {
      showAlphaInfo(context, title: 'Flood Traffic Disabled',
          message: 'Your region has disabled floods for this radio preset. '
              'Discovery and Trace are still available.\n\n'
              'Start Wardriving to check nearby repeaters without sending floods.');
      return;
    }

    final bodyStyle = TextStyle(
      fontSize: 14,
      height: 1.4,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );

    showModalBottomSheet(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Header with close button
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 8, 12),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.blue.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(10),
                      border:
                          Border.all(color: Colors.blue.withValues(alpha: 0.4)),
                    ),
                    child:
                        const Icon(Icons.waves, color: Colors.blue, size: 20),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Flood Traffic Disabled',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            // Content
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'This region has grown large enough that flood traffic '
                      'started hurting the mesh, so the regional mesh chose '
                      'to turn it off for your radio\'s settings (frequency, '
                      'bandwidth and spreading factor). Manual pings, '
                      'Active and Hybrid are unavailable on these settings.',
                      style: bodyStyle,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Discovery Mode (discovery requests and RX listening) and '
                      'Trace Mode still work, and they map a mesh this size '
                      'well. The app keeps logging everything your radio '
                      'hears.',
                      style: bodyStyle,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'For more information, talk to your regional admin.',
                      style: bodyStyle,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Helper to build scrollable centered message content (handles landscape overflow)
  Widget _buildMessageContent({
    required BuildContext context,
    required IconData icon,
    required Color iconColor,
    required String title,
    required String message,
    Widget? action,
  }) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    // Use Center with CustomScrollView for both vertical centering and scroll capability
    return Center(
      child: SingleChildScrollView(
        child: Padding(
          padding: EdgeInsets.all(isLandscape ? 16 : 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: isLandscape ? 40 : 64,
                color: iconColor,
              ),
              SizedBox(height: isLandscape ? 8 : 16),
              Text(
                title,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              SizedBox(height: isLandscape ? 6 : 12),
              Text(
                message,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.7),
                    ),
              ),
              if (action != null) ...[
                SizedBox(height: isLandscape ? 12 : 24),
                action,
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDeviceList(BuildContext context, AppStateProvider appState) {
    // Offline mode bypasses both zone and maintenance checks, never the
    // airborne block
    final canConnect = !appState.isAirborne &&
        (appState.offlineMode ||
            (appState.inZone == true && !appState.maintenanceMode));

    // Airborne block applies in every mode, so it comes before maintenance
    if (appState.isAirborne) {
      return _buildMessageContent(
        context: context,
        icon: Icons.airplanemode_active,
        iconColor: Colors.red.withValues(alpha: 0.7),
        title: 'Airborne',
        message: '${appState.airborneCause ?? ''}\n\n'
                'Wardriving from an aircraft is not allowed.\n\n'
                'MeshMapper will let you connect again once you are back on the ground.'
            .trimLeft(),
      );
    }

    // The persistent bottom bar owns the offline toggle and its confirmation.
    const offlineHint = 'Record offline now and upload when you reconnect.';
    if (appState.maintenanceMode && !appState.offlineMode) {
      final message =
          appState.maintenanceMessage ?? 'Service is temporarily unavailable.';
      final url = appState.maintenanceUrl;
      return _buildMessageContent(
        context: context,
        icon: Icons.engineering,
        iconColor: Colors.orange,
        title: 'Maintenance Mode',
        message: '$message\n\n$offlineHint',
        action: url == null
            ? null
            : OutlinedButton.icon(
                onPressed: () => _launchMaintenanceUrl(url),
                icon: const Icon(Icons.open_in_new, size: 18),
                label: const Text('More Info'),
              ),
      );
    }

    // Show Bluetooth off message (BLE transport only)
    if (appState.selectedTransport == TransportType.ble &&
        appState.isBluetoothOff) {
      return _buildMessageContent(
        context: context,
        icon: Icons.bluetooth_disabled,
        iconColor: Colors.red.withValues(alpha: 0.7),
        title: 'Bluetooth is Off',
        message: 'Please enable Bluetooth to scan for MeshCore devices.',
      );
    }

    // Location not granted: no zone check can run, and Offline Mode needs
    // location too.
    if (appState.gpsStatus == GpsStatus.permissionDenied) {
      return _buildMessageContent(
        context: context,
        icon: Icons.location_off,
        iconColor: Colors.orange.withValues(alpha: 0.7),
        title: 'Location Permission Required',
        message: 'MeshMapper needs your location to check your zone and map '
            'coverage.',
        action: FilledButton.icon(
          onPressed: () => _requestLocationPermission(appState),
          icon: const Icon(Icons.location_on),
          label: const Text('Enable Location'),
        ),
      );
    }

    // Show onboarding message when outside zone (but NOT when offline mode is enabled)
    if (appState.inZone == false && !appState.offlineMode) {
      // Build message with nearest zone info if available
      final nearestName = appState.nearestZoneName;
      final nearestCode = appState.nearestZoneCode;
      final distKmValue = appState.nearestZoneDistanceKm;

      String message = 'Your geo zone is not on-boarded into MeshMapper.';
      if (nearestName != null && distKmValue != null) {
        final zoneDisplay =
            nearestCode != null ? '$nearestName ($nearestCode)' : nearestName;
        final dist = formatKilometers(distKmValue,
            isImperial: appState.preferences.isImperial);
        message += '\n\nNearest zone is $zoneDisplay, $dist away.';
      }

      return _buildMessageContent(
        context: context,
        icon: Icons.public_off,
        iconColor: Colors.orange.withValues(alpha: 0.7),
        title: 'Region Not Available',
        message: message,
        action: OutlinedButton.icon(
          onPressed: () => _launchOnboardingUrl(),
          icon: const Icon(Icons.open_in_new, size: 18),
          label: const Text('Request Region Onboarding'),
        ),
      );
    }

    // Show zone checking status on initial startup (before zone is known)
    if (appState.inZone == null && !appState.offlineMode) {
      if (appState.zoneCheckError != null) {
        final countdown = appState.zoneCheckRetryCountdown;

        if (appState.zoneCheckErrorReason == 'network') {
          return _buildMessageContent(
            context: context,
            icon: Icons.wifi_off,
            iconColor: Theme.of(context).colorScheme.onSurfaceVariant,
            title: connectionInterrupted,
            message: '$serverUnreachable\n\n$offlineHint',
            action: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(
                countdown > 0 && !appState.isCheckingZone
                    ? 'Retrying in ${countdown}s...'
                    : 'Retrying...',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              TextButton.icon(
                onPressed: appState.isCheckingZone
                    ? null
                    : () => appState.checkZoneStatus(),
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('Retry Now'),
                style: ServerConfig.isAlpha
                    ? TextButton.styleFrom(foregroundColor: AlphaActions.action(context))
                    : null,
              ),
            ]),
          );
        }

        // GPS errors — no auto-retry, show manual retry button.
        // 'gps_stale' means the position timestamp doesn't line up with server
        // time, which is almost always a wrong phone clock rather than a weak
        // fix. Say so plainly, or people chase a GPS problem that isn't there.
        if (appState.zoneCheckErrorReason == 'gps_inaccurate' ||
            appState.zoneCheckErrorReason == 'gps_stale') {
          final isStale = appState.zoneCheckErrorReason == 'gps_stale';
          // Approximate-only location never gets under the accuracy limit,
          // so moving somewhere else would not help: point at the setting.
          if (!isStale && appState.locationAccuracyReduced) {
            return _buildMessageContent(
              context: context,
              icon: Icons.location_disabled,
              iconColor: Colors.orange.withValues(alpha: 0.7),
              title: preciseLocationOffTitle,
              message: preciseLocationOffBody,
              action: FilledButton.icon(
                onPressed: Geolocator.openAppSettings,
                icon: const Icon(Icons.settings),
                label: const Text('Open Settings'),
                style: FilledButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                ),
              ),
            );
          }
          return _buildMessageContent(
            context: context,
            icon: isStale ? Icons.schedule : Icons.gps_off,
            iconColor: Colors.orange.withValues(alpha: 0.7),
            title: isStale ? 'Phone Clock Out of Sync' : 'Weak GPS Signal',
            message: isStale
                ? "Your phone's clock is off, so your location looks out of date. "
                    'This is a time problem, not a GPS problem.\n\n'
                    "Open your phone's Date & Time settings, turn on automatic "
                    'date and time (and automatic time zone), then tap retry.'
                : '${appState.zoneCheckError}\n\nTry moving to an area with better GPS signal, then tap retry.',
            action: FilledButton.icon(
              onPressed: () => appState.checkZoneStatus(),
              icon: const Icon(Icons.refresh),
              label: const Text('Retry Zone Check'),
              style: FilledButton.styleFrom(
                backgroundColor: ServerConfig.isAlpha ? Theme.of(context).colorScheme.secondary : null,
                foregroundColor: ServerConfig.isAlpha ? Theme.of(context).colorScheme.onSecondary : null,
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
              ),
            ),
          );
        }

        // Other non-network errors — show simple error with countdown
        return _buildMessageContent(
          context: context,
          icon: Icons.cloud_off,
          iconColor: Colors.orange.withValues(alpha: 0.7),
          title: 'Zone Check Failed',
          message: countdown > 0
              ? '${appState.zoneCheckError}\n\nChecking again in ${countdown}s...'
              : '${appState.zoneCheckError}\n\nRetrying...',
        );
      }

      if (appState.gpsStatus == GpsStatus.searching &&
          appState.currentPosition == null &&
          !appState.isCheckingZone) {
        return _buildMessageContent(
          context: context,
          icon: Icons.location_searching,
          iconColor: Colors.blue,
          title: 'Waiting for GPS',
          message: 'MeshMapper needs your location to find your zone. '
              'Try moving closer to a window or outside.',
          action: OutlinedButton.icon(
            onPressed: _retryingGps
                ? null
                : () async {
                    setState(() => _retryingGps = true);
                    try {
                      await appState.restartGpsAfterPermission();
                    } finally {
                      if (mounted) setState(() => _retryingGps = false);
                    }
                  },
            icon: const Icon(Icons.refresh, size: 18),
            label: Text(_retryingGps ? 'Retrying…' : 'Retry GPS'),
            style: ServerConfig.isAlpha
                ? OutlinedButton.styleFrom(foregroundColor: AlphaActions.action(context))
                : null,
          ),
        );
      }

      // A fix is available and the server is checking the zone.
      return _buildMessageContent(
        context: context,
        icon: Icons.location_searching,
        iconColor: Colors.blue.withValues(alpha: 0.7),
        title: 'Checking MeshMapper Zone...',
        message: 'Verifying your location with MeshMapper',
      );
    }

    return _buildTransportContent(context, appState, canConnect);
  }

  /// Transport selector buttons styled like the bottom bar.
  Widget _buildTransportPicker(
      BuildContext context, AppStateProvider appState) {
    final available = _availableTransports();
    if (available.length <= 1) return const SizedBox.shrink();

    final primary = Theme.of(context).colorScheme.primary;

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: primary.withValues(alpha: 0.3)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Row(
        children: [
          for (final transport in available)
            Expanded(
              child: _buildTransportSegment(
                context,
                appState,
                transport,
                isSelected: appState.selectedTransport == transport,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildTransportSegment(
      BuildContext context, AppStateProvider appState, TransportType type,
      {required bool isSelected}) {
    const meta = {
      TransportType.ble: (Icons.bluetooth, 'BLE'),
      TransportType.tcp: (Icons.lan, 'TCP'),
      TransportType.usbSerial: (Icons.usb, 'USB'),
    };
    final (icon, label) = meta[type]!;
    final primary = Theme.of(context).colorScheme.primary;
    final color = isSelected ? primary : Colors.grey;

    return Material(
      color: isSelected ? primary.withValues(alpha: 0.2) : Colors.transparent,
      child: InkWell(
        onTap: () => appState.setSelectedTransport(type),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: color,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Available transports based on platform.
  /// BLE: all platforms. TCP: mobile only. USB: Android and Web.
  List<TransportType> _availableTransports() {
    final transports = [TransportType.ble];
    if (!kIsWeb) {
      transports.add(TransportType.tcp);
      if (Platform.isAndroid) {
        transports.add(TransportType.usbSerial);
      }
    } else {
      transports.add(TransportType.usbSerial);
    }
    return transports;
  }

  /// Routes to the correct transport-specific content.
  Widget _buildTransportContent(
      BuildContext context, AppStateProvider appState, bool canConnect) {
    switch (appState.selectedTransport) {
      case TransportType.ble:
        return _buildBleContent(context, appState, canConnect);
      case TransportType.tcp:
        return _buildTcpContent(context, appState, canConnect);
      case TransportType.usbSerial:
        return _buildUsbContent(context, appState, canConnect);
    }
  }

  /// BLE transport content — scanning, device list, remembered device.
  Widget _buildBleContent(
      BuildContext context, AppStateProvider appState, bool canConnect) {
    if (appState.isScanning) {
      return Column(
        children: [
          const LinearProgressIndicator(),
          Expanded(
              child: _buildDeviceListView(context, appState,
                  canConnect: canConnect)),
        ],
      );
    }

    if (appState.discoveredDevices.isEmpty) {
      final remembered = appState.rememberedDevice;
      if (!kIsWeb &&
          remembered != null &&
          remembered.transportType == TransportType.ble) {
        return _buildRememberedDeviceView(context, appState, remembered,
            canConnect: canConnect);
      }

      if (appState.gpsStatus == GpsStatus.disabled) {
        final isIOS = !kIsWeb && Platform.isIOS;
        return _buildMessageContent(
          context: context,
          icon: Icons.gps_off,
          iconColor: Colors.red.withValues(alpha: 0.7),
          title: 'Location Services Disabled',
          message:
              'Please enable Location Services to verify you\'re in an allowed zone.',
          action: isIOS
              ? null
              : ElevatedButton.icon(
                  onPressed: () => Geolocator.openLocationSettings(),
                  icon: const Icon(Icons.settings),
                  label: const Text('Open Location Settings'),
                ),
        );
      }

      return _buildMessageContent(
        context: context,
        icon: Icons.bluetooth_searching,
        iconColor: Theme.of(context).colorScheme.primary.withValues(alpha: 0.5),
        title: 'No devices found',
        message: 'Tap Scan to search for MeshCore devices',
      );
    }

    return _buildDeviceListView(context, appState, canConnect: canConnect);
  }

  /// TCP transport content — host/port entry + saved connections.
  Widget _buildTcpContent(
      BuildContext context, AppStateProvider appState, bool canConnect) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Host/port input
          TextField(
            controller: _tcpHostController,
            decoration: const InputDecoration(
              labelText: 'Host',
              hintText: 'IP address or hostname',
              prefixIcon: Icon(Icons.dns_outlined),
              border: OutlineInputBorder(),
            ),
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.next,
            enabled: !_tcpConnecting,
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _tcpPortController,
            decoration: const InputDecoration(
              labelText: 'Port',
              hintText: '5000',
              prefixIcon: Icon(Icons.numbers),
              border: OutlineInputBorder(),
            ),
            keyboardType: TextInputType.number,
            textInputAction: TextInputAction.done,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            enabled: !_tcpConnecting,
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 16),
          // Saved connections
          FutureBuilder<List<SavedTcpConnection>>(
            future: _savedTcpFuture ??= TcpService.getSavedConnections(),
            builder: (context, snapshot) {
              final saved = snapshot.data;
              if (saved == null || saved.isEmpty) {
                return const SizedBox.shrink();
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Saved Connections',
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: Colors.grey.shade600,
                        ),
                  ),
                  const SizedBox(height: 8),
                  ...saved.map((conn) =>
                      _buildSavedTcpTile(context, appState, conn, canConnect)),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  void _connectTcp(AppStateProvider appState) async {
    final host = _tcpHostController.text.trim();
    final portStr = _tcpPortController.text.trim();
    if (host.isEmpty) return;
    final port = int.tryParse(portStr) ?? 5000;

    setState(() => _tcpConnecting = true);
    try {
      await appState.connectViaTcp(host, port);
    } finally {
      if (mounted) {
        setState(() {
          _tcpConnecting = false;
          _savedTcpFuture = TcpService.getSavedConnections();
        });
      }
    }
  }

  Widget _buildSavedTcpTile(BuildContext context, AppStateProvider appState,
      SavedTcpConnection conn, bool canConnect) {
    final showName = !conn.name.startsWith('TCP ');
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    showName ? conn.name : conn.host,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${conn.host}:${conn.port}',
                    style: TextStyle(fontSize: 13, color: Colors.grey.shade600),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            IconButton(
              icon: const Icon(Icons.delete_outline, size: 20),
              constraints: const BoxConstraints(),
              padding: const EdgeInsets.all(8),
              onPressed: () async {
                await TcpService.deleteConnection(conn.id);
                if (mounted) {
                  final future = TcpService.getSavedConnections();
                  setState(() {
                    _savedTcpFuture = future;
                  });
                }
              },
            ),
            const SizedBox(width: 4),
            FilledButton(
              onPressed: canConnect && !_tcpConnecting
                  ? () {
                      _tcpHostController.text = conn.host;
                      _tcpPortController.text = conn.port.toString();
                      _connectTcp(appState);
                    }
                  : null,
              child: const Text('Reconnect'),
            ),
          ],
        ),
      ),
    );
  }

  /// USB Serial transport content.
  Widget _buildUsbContent(
      BuildContext context, AppStateProvider appState, bool canConnect) {
    if (kIsWeb) {
      return _buildWebSerialContent(context, appState, canConnect);
    }
    return _buildAndroidSerialContent(context, appState, canConnect);
  }

  Widget _buildAndroidSerialContent(
      BuildContext context, AppStateProvider appState, bool canConnect) {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: _usbDevicesFuture ??= AndroidSerialService.getAvailablePorts(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }

        final devices = snapshot.data ?? [];
        if (devices.isEmpty) {
          return _buildMessageContent(
            context: context,
            icon: Icons.usb_off,
            iconColor: Colors.grey.withValues(alpha: 0.5),
            title: 'No USB Devices',
            message: 'Connect a MeshCore device via USB OTG and tap Refresh.',
            action: FilledButton.icon(
              onPressed: () => setState(() {
                _usbDevicesFuture = AndroidSerialService.getAvailablePorts();
              }),
              icon: const Icon(Icons.refresh),
              label: const Text('Refresh'),
            ),
          );
        }

        return ListView.builder(
          itemCount: devices.length,
          itemBuilder: (context, index) {
            final device = devices[index];
            final vid = device['vid'] as int? ?? 0;
            final pid = device['pid'] as int? ?? 0;
            return ListTile(
              leading: const Icon(Icons.usb),
              title: Text(device['productName'] as String? ?? 'USB Device'),
              subtitle: Text(
                  'VID: ${vid.toRadixString(16)} PID: ${pid.toRadixString(16)}'),
              enabled: canConnect,
              onTap: canConnect ? () => appState.connectViaUsb(device) : null,
            );
          },
        );
      },
    );
  }

  Widget _buildWebSerialContent(
      BuildContext context, AppStateProvider appState, bool canConnect) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.usb,
              size: 64,
              color:
                  Theme.of(context).colorScheme.primary.withValues(alpha: 0.5),
            ),
            const SizedBox(height: 16),
            Text(
              'USB Serial',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              'Connect a MeshCore device via USB and tap Connect below. '
              'Your browser will show a port picker.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey.shade600),
            ),
          ],
        ),
      ),
    );
  }

  void _connectWebSerial(AppStateProvider appState) async {
    try {
      final transport = await openWebSerialTransport();
      await appState.connectWithTransport(
        transport,
        deviceId: 'webserial',
        deviceName: 'USB Serial (Web)',
        serialPortPath: 'webserial',
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('USB Serial error: $e')),
        );
      }
    }
  }

  void _launchOnboardingUrl() async {
    final uri = Uri.parse(ServerConfig.onboardingUrl);
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('[URL] Failed to launch onboarding URL: $e');
    }
  }

  void _launchMaintenanceUrl(String url) async {
    final uri = Uri.parse(url);
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('[URL] Failed to launch maintenance URL: $e');
    }
  }

  Widget _buildRememberedDeviceView(
    BuildContext context,
    AppStateProvider appState,
    RememberedDevice remembered, {
    bool canConnect = true,
  }) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    return SingleChildScrollView(
      child: Center(
        child: Padding(
          padding: EdgeInsets.all(isLandscape ? 16 : 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.bluetooth,
                size: isLandscape ? 40 : 64,
                color: canConnect
                    ? Theme.of(context).colorScheme.primary
                    : Colors.grey,
              ),
              SizedBox(height: isLandscape ? 8 : 16),
              Text(
                'Last Connected Device',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(
                remembered.displayName,
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
              ),
              SizedBox(height: isLandscape ? 12 : 24),
              ElevatedButton.icon(
                onPressed: canConnect
                    ? () => appState.reconnectToRememberedDevice()
                    : null,
                icon: const Icon(Icons.bluetooth_connected),
                label: Text(canConnect
                    ? 'Reconnect'
                    : appState.maintenanceMode
                        ? 'Maintenance'
                        : appState.isCheckingZone
                            ? 'Checking Zone...'
                            : 'Outside Zone'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: canConnect
                      ? Theme.of(context).colorScheme.primary
                      : Colors.grey,
                  foregroundColor: Colors.white,
                  padding: EdgeInsets.symmetric(
                    horizontal: isLandscape ? 24 : 32,
                    vertical: isLandscape ? 12 : 16,
                  ),
                ),
              ),
              SizedBox(height: isLandscape ? 8 : 16),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton.icon(
                    onPressed: () => appState.startScan(),
                    icon: const Icon(Icons.bluetooth_searching, size: 18),
                    label: const Text('Scan'),
                  ),
                  const SizedBox(width: 8),
                  TextButton.icon(
                    onPressed: () => appState.clearRememberedDevice(),
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: const Text('Forget'),
                    style: TextButton.styleFrom(
                      foregroundColor: ServerConfig.isAlpha
                          ? Theme.of(context).colorScheme.error : Colors.grey,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDeviceListView(BuildContext context, AppStateProvider appState,
      {bool canConnect = true}) {
    return ListView.builder(
      itemCount: appState.discoveredDevices.length,
      itemBuilder: (context, index) {
        final device = appState.discoveredDevices[index];
        return _DeviceListTile(
          device: device,
          enabled: canConnect,
          onTap: canConnect
              ? () async {
                  await appState.stopScan();
                  await appState.connectToDevice(device);
                }
              : null,
        );
      },
    );
  }

  void _showPathHashWarning(BuildContext context, int hopBytes, String reason) {
    if (reason == 'firmware_unsupported') {
      // Firmware too old to support multi-byte paths
      showDialog(
        context: context,
        builder: (context) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.warning_amber, size: 24, color: Colors.amber),
              SizedBox(width: 8),
              Flexible(child: Text('Firmware Update Recommended')),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Your regional admin has enabled $hopBytes-byte path mode for this zone, '
                'but your companion firmware does not support it.',
                style: const TextStyle(fontSize: 14),
              ),
              const SizedBox(height: 12),
              const Text(
                'The app will operate in 1-byte mode. Consider updating your companion '
                'firmware to v1.14.0+ for more accurate repeater identification.',
                style: TextStyle(fontSize: 13),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('OK'),
            ),
          ],
        ),
      );
    } else {
      // Mode changed successfully
      showDialog(
        context: context,
        builder: (context) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.linear_scale, size: 24),
              SizedBox(width: 8),
              Flexible(child: Text('Multi-Byte Paths Enabled')),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Your radio has been updated from 1-byte to $hopBytes-byte paths for this session ($reason).',
                style: const TextStyle(fontSize: 14),
              ),
              const SizedBox(height: 12),
              const Text(
                'On a normal disconnect, the app restores your radio to its '
                'original path setting. If the connection drops unexpectedly, '
                'you may need to switch it back yourself in Settings.',
                style: TextStyle(fontSize: 13, color: Colors.amber),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('OK'),
            ),
          ],
        ),
      );
    }
  }
}

class _DeviceListTile extends StatelessWidget {
  final DiscoveredDevice device;
  final VoidCallback? onTap;
  final bool enabled;

  const _DeviceListTile({
    required this.device,
    this.onTap,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    // Strip MeshCore- prefix from device name for cleaner display
    final displayName = device.name.replaceFirst('MeshCore-', '');

    return ListTile(
      leading: CircleAvatar(
        backgroundColor: enabled ? null : Colors.grey.shade300,
        child: Icon(
          Icons.bluetooth,
          color: enabled ? null : Colors.grey,
        ),
      ),
      title: Text(
        displayName,
        style: TextStyle(color: enabled ? null : Colors.grey),
      ),
      subtitle: Text(
        device.id,
        style: TextStyle(color: enabled ? null : Colors.grey),
      ),
      trailing:
          device.rssi != null ? _buildRssiChip(device.rssi!, enabled) : null,
      enabled: enabled,
      onTap: onTap,
    );
  }

  Widget _buildRssiChip(int rssi, bool enabled) {
    Color color;
    if (!enabled) {
      color = Colors.grey;
    } else if (rssi >= -50) {
      color = Colors.green;
    } else if (rssi >= -70) {
      color = Colors.orange;
    } else {
      color = Colors.red;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.signal_cellular_alt, size: 14, color: color),
          const SizedBox(width: 4),
          Text(
            '$rssi dBm',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}
