import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart' as fbp;
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import 'debug/store_capture.dart';
import 'models/noise_floor_session.dart';
import 'providers/app_state_provider.dart';
import 'screens/main_scaffold.dart';
import 'screens/settings/profile_visibility_page.dart';
import 'screens/settings/installation_status_page.dart';
import 'services/bluetooth/bluetooth_service.dart';
import 'services/bluetooth/mobile_bluetooth.dart';
import 'services/bluetooth/web_bluetooth.dart';
import 'services/background_service.dart';
import 'services/app_intents/app_intent_bridge_service.dart';
import 'services/debug_file_logger.dart';
import 'services/offline_map_service.dart';
import 'services/server_config.dart';
import 'services/server_settings_store.dart';
import 'services/watch/watch_bridge_service.dart';
import 'utils/build_flavor.dart';
import 'utils/debug_logger_io.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Debug builds only: a store_capture.json in the documents directory turns
  // on the sample-drive mode used for store screenshots.
  if (kDebugMode && !kIsWeb) {
    try {
      StoreCaptureConfig.active = await StoreCaptureConfig.load(
          await getApplicationDocumentsDirectory());
    } catch (e) {
      // No documents directory: capture mode is simply off.
      debugPrint('[CAPTURE] Could not look for $storeCaptureFileName: $e');
    }
  }

  // Hold every startup line in memory until the stored preference says
  // whether a log file should exist at all. Opening one here and closing it
  // when the preference read off left a stub file on every launch.
  if (!kIsWeb) {
    DebugFileLogger.beginCapture();
  }

  // Before anything slow. A watch command can launch this process, and the
  // native relay fires as soon as WatchConnectivity delivers — long before the
  // provider finishes initializing and starts listening.
  WatchBridgeService.reserveCommandQueue();
  AppIntentBridgeService.reserveCommandQueue();

  // Initialize debug logger (checks for ?debug=1 URL param on web)
  DebugLogger.initialize();
  debugLog('[APP] MeshMapper starting ($buildFlavorMarker)...');
  debugLog('[APP] ${ServerConfig.buildTargetMarker}');

  // Initialize Hive for local storage
  await Hive.initFlutter();
  debugLog('[APP] Hive initialized');

  final serverSettings = await _resolveStartupServer();

  // Load the theme preference BEFORE runApp to avoid a flash of the wrong
  // theme, and the debug log preference so the first file is only created
  // when the user wants one.
  final startupPrefs = await _loadStartupPreferences();
  final initialThemeMode = startupPrefs.themeMode;
  debugLog('[APP] Initial theme mode: $initialThemeMode');
  if (!kIsWeb) {
    if (startupPrefs.debugLogsEnabled) {
      try {
        await DebugFileLogger.enable();
      } catch (e) {
        // The provider reconciles later; startup must not die on a log file.
        DebugFileLogger.discardCapture();
        debugPrint('[DEBUG] Could not open the debug log file: $e');
      }
    } else {
      DebugFileLogger.discardCapture();
    }
  }

  // Register noise floor session adapters before opening any boxes
  // Note: MarkerRepeaterInfo (14) must be registered before PingEventMarker (12)
  // since PingEventMarker contains a list of MarkerRepeaterInfo
  if (!Hive.isAdapterRegistered(10)) {
    Hive.registerAdapter(NoiseFloorSampleAdapter());
  }
  if (!Hive.isAdapterRegistered(11)) {
    Hive.registerAdapter(PingEventTypeAdapter());
  }
  if (!Hive.isAdapterRegistered(14)) {
    Hive.registerAdapter(MarkerRepeaterInfoAdapter());
  }
  if (!Hive.isAdapterRegistered(12)) {
    Hive.registerAdapter(PingEventMarkerAdapter());
  }
  if (!Hive.isAdapterRegistered(13)) {
    Hive.registerAdapter(NoiseFloorSessionAdapter());
  }
  debugLog('[APP] Noise floor session adapters registered');

  // Request permissions on startup for mobile platforms
  if (!kIsWeb) {
    await _requestPermissions();
  }

  // Clean up any orphaned background service from a previous session
  // (Android foreground service can survive app process death)
  if (!kIsWeb) {
    await BackgroundServiceManager.cleanupOrphanedService();
  }

  // Clean up any stale offline map download notification
  if (!kIsWeb) {
    await OfflineMapService().cleanupOrphanedNotification();
  }

  runApp(MeshMapperApp(
      initialThemeMode: initialThemeMode,
      initialServerSettings: serverSettings));
}

/// Keep the normal app, including its map and account services, inactive while
/// the saved destination cannot be resolved. Retry with the same store.
Future<ServerSettings> _resolveStartupServer() async {
  final store = ServerSettingsStore();
  while (true) {
    try {
      return await store.applyAtStartup();
    } catch (e) {
      debugWarn('[SERVER] Startup selection unavailable (${e.runtimeType})');
      final retry = Completer<void>();
      runApp(MaterialApp(
        home: Scaffold(
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'The saved server is unavailable. Unlock your device '
                    'and try again.',
                    textAlign: TextAlign.center,
                  ),
                  TextButton(
                    onPressed: () {
                      if (!retry.isCompleted) retry.complete();
                    },
                    child: const Text('Retry'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ));
      await retry.future;
    }
  }
}

/// The two preferences main needs before runApp, read from one box open:
/// the theme (to avoid a flash) and whether to write a debug log file at all.
/// Defaults are dark and on; a Hive failure keeps them.
Future<({String themeMode, bool debugLogsEnabled})>
    _loadStartupPreferences() async {
  var themeMode = 'dark';
  var debugLogsEnabled = true;
  try {
    final box = await Hive.openBox('user_preferences')
        .timeout(const Duration(seconds: 5));
    final json = box.get('preferences');
    if (json != null && json is Map) {
      final stored = json['themeMode'] as String?;
      if (stored != null) {
        themeMode = stored;
      }
    }
    debugLogsEnabled =
        DebugFileLogger.wantsFileLogging(box.get('debug_logs_enabled'));
  } catch (e) {
    debugLog('[HIVE] Startup preference load failed (non-fatal): $e');
    // Do NOT delete the box here. A transient open timeout would wipe every
    // saved setting. AppStateProvider's _attemptHiveRecovery handles real
    // corruption later with a user-visible logError() notification.
  }
  return (themeMode: themeMode, debugLogsEnabled: debugLogsEnabled);
}

/// Request all required permissions on app startup
Future<void> _requestPermissions() async {
  debugLog('[APP] Requesting permissions...');

  if (Platform.isIOS) {
    // iOS: Use Geolocator for location (permission_handler is unreliable on iOS)
    // and trigger Core Bluetooth to prompt for Bluetooth permission
    await _requestiOSPermissions();
  } else {
    // Android: Use permission_handler
    await _requestAndroidPermissions();
  }
}

/// Request permissions on iOS
Future<void> _requestiOSPermissions() async {
  // Note: Location permission is now requested AFTER showing the prominent disclosure
  // dialog in MainScaffold (required for Google Play compliance)
  debugLog(
      '[APP] iOS: Skipping location permission (handled after disclosure)');

  // Trigger Core Bluetooth authorization by checking adapter state
  // This will cause iOS to show the Bluetooth permission prompt if not already granted
  debugLog('[APP] iOS: Triggering Core Bluetooth authorization...');
  try {
    // Just checking the adapter state triggers the iOS Bluetooth permission prompt
    final adapterState = await fbp.FlutterBluePlus.adapterState.first;
    debugLog('[APP] iOS Bluetooth adapter state: $adapterState');

    // If Bluetooth is off or unauthorized, wait a moment for user to respond to prompt
    if (adapterState != fbp.BluetoothAdapterState.on) {
      debugLog('[APP] iOS: Waiting for Bluetooth authorization...');
      // Wait up to 3 seconds for the adapter state to become 'on'
      await fbp.FlutterBluePlus.adapterState
          .where((state) => state == fbp.BluetoothAdapterState.on)
          .first
          .timeout(const Duration(seconds: 3), onTimeout: () {
        debugLog(
            '[APP] iOS: Bluetooth authorization timeout (user may have denied or BT is off)');
        return fbp.BluetoothAdapterState.off;
      });
    }
  } catch (e) {
    debugLog('[APP] iOS: Error checking Bluetooth: $e');
  }

  // Note: iOS doesn't need notification permission for background operation.
  // iOS uses background modes (bluetooth-central, location) instead of
  // a foreground service notification like Android.
}

/// Request permissions on Android
Future<void> _requestAndroidPermissions() async {
  // Note: Location permission is now requested AFTER showing the prominent disclosure
  // dialog in MainScaffold (required for Google Play compliance)
  final permissions = [
    Permission.bluetoothScan,
    Permission.bluetoothConnect,
    Permission.notification,
    // locationWhenInUse is requested after disclosure dialog
  ];

  final statuses = await permissions.request();

  for (final entry in statuses.entries) {
    debugLog('[APP] ${entry.key}: ${entry.value}');
  }
}

// Dark theme - Tailwind Slate palette
const darkColorScheme = ColorScheme.dark(
  primary: Color(0xFF059669), // emerald-600 (main actions)
  onPrimary: Colors.white,
  secondary: Color(0xFF0284C7), // sky-600 (TX ping)
  onSecondary: Colors.white,
  tertiary: Color(0xFF4F46E5), // indigo-600 (auto modes)
  onTertiary: Colors.white,
  surface: Color(0xFF1E293B), // slate-800 (cards/panels)
  onSurface: Color(0xFFF1F5F9), // slate-100 (primary text)
  onSurfaceVariant:
      Color(0xFFCBD5E1), // slate-300 (muted text, brighter for contrast)
  surfaceContainerHighest: Color(0xFF0F172A), // slate-900 (main bg)
  outline: Color(0xFF334155), // slate-700 (borders)
  error: Color(0xFFF87171), // red-400
  onError: Colors.white,
);

// Light theme - Tailwind Slate palette (inverted)
// Note: Using darker grays for better text contrast
const lightColorScheme = ColorScheme.light(
  primary: Color(0xFF059669), // emerald-600
  onPrimary: Colors.white,
  secondary: Color(0xFF0284C7), // sky-600
  onSecondary: Colors.white,
  tertiary: Color(0xFF4F46E5), // indigo-600
  onTertiary: Colors.white,
  surface: Color(0xFFF8FAFC), // slate-50 (cards/panels)
  onSurface:
      Color(0xFF0F172A), // slate-900 (primary text - darker for contrast)
  onSurfaceVariant:
      Color(0xFF475569), // slate-600 (muted text - darker for readability)
  surfaceContainerHighest: Color(0xFFFFFFFF), // white (main bg)
  outline: Color(0xFFCBD5E1), // slate-300 (borders)
  error: Color(0xFFDC2626), // red-600
  onError: Colors.white,
);

class MeshMapperApp extends StatelessWidget {
  final String initialThemeMode;

  final ServerSettings initialServerSettings;

  const MeshMapperApp({
    super.key,
    required this.initialThemeMode,
    this.initialServerSettings = ServerSettings.live,
  });

  @override
  Widget build(BuildContext context) {
    // Create platform-appropriate Bluetooth service
    final BluetoothService bluetoothService =
        kIsWeb ? WebBluetoothService() : MobileBluetoothService();

    return MultiProvider(
      providers: [
        ChangeNotifierProvider(
          create: (_) => AppStateProvider(
            bluetoothService: bluetoothService,
            initialServerSettings: initialServerSettings,
          ),
        ),
        ChangeNotifierProvider(
          create: (_) => OfflineMapService()..initialize(),
        ),
      ],
      child: _ThemedApp(initialThemeMode: initialThemeMode),
    );
  }
}

/// Separate widget to handle theme switching with Consumer
/// Uses initialThemeMode on first build to avoid flash of wrong theme
class _ThemedApp extends StatefulWidget {
  final String initialThemeMode;

  const _ThemedApp({required this.initialThemeMode});

  @override
  State<_ThemedApp> createState() => _ThemedAppState();
}

class _ThemedAppState extends State<_ThemedApp> {
  final _navigator = GlobalKey<NavigatorState>();

  @override
  Widget build(BuildContext context) {
    return Consumer<AppStateProvider>(
      builder: (context, appState, child) {
        // Use initial theme mode until provider has loaded preferences from storage
        // This prevents flash from default theme to user's actual preference
        final effectiveThemeMode = appState.preferencesLoaded
            ? appState.preferences.themeMode
            : widget.initialThemeMode;

        final themeMode = switch (effectiveThemeMode) {
          'system' when ServerConfig.isAlpha => ThemeMode.system,
          'dark' => ThemeMode.dark,
          _ => ThemeMode.light,
        };

        appState.explainProfileMigration = () async {
          final overlay = _navigator.currentState?.overlay;
          if (overlay == null || !mounted) return false;
          return explainProfileMigration(overlay.context);
        };

        appState.verificationPrompt = (failure, action, update) async {
          final navigator = _navigator.currentState;
          final overlay = navigator?.overlay;
          if (navigator == null || overlay == null || !mounted) return null;
          return showInstallationVerification(overlay.context, failure,
              action: action, update: update);
        };

        return MaterialApp(
          navigatorKey: _navigator,
          title: 'MeshMapper',
          builder: (context, child) {
            return MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.noScaling,
              ),
              child: child!,
            );
          },
          theme: ThemeData(
            colorScheme: lightColorScheme,
            scaffoldBackgroundColor: const Color(0xFFF1F5F9), // slate-100
            appBarTheme: const AppBarTheme(
              backgroundColor: Color(0xFFF8FAFC), // slate-50
              foregroundColor:
                  Color(0xFF0F172A), // slate-900 (darker for contrast)
            ),
            cardTheme: CardThemeData(
              color: const Color(0xFFF8FAFC), // slate-50
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: const BorderSide(color: Color(0xFFCBD5E1)), // slate-300
              ),
            ),
            dividerColor: const Color(0xFFCBD5E1), // slate-300
            snackBarTheme: SnackBarThemeData(
              backgroundColor: const Color(0xFF334155), // slate-700
              contentTextStyle: const TextStyle(
                color: Color(0xFFF1F5F9), // slate-100
                fontSize: 14,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
              behavior: SnackBarBehavior.floating,
            ),
            useMaterial3: true,
          ),
          darkTheme: ThemeData(
            colorScheme: darkColorScheme,
            scaffoldBackgroundColor: const Color(0xFF0F172A), // slate-900
            appBarTheme: const AppBarTheme(
              backgroundColor: Color(0xFF1E293B), // slate-800
              foregroundColor: Color(0xFFF1F5F9), // slate-100
            ),
            cardTheme: CardThemeData(
              color: const Color(0xFF1E293B), // slate-800
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: const BorderSide(color: Color(0xFF334155)), // slate-700
              ),
            ),
            dividerColor: const Color(0xFF334155), // slate-700
            snackBarTheme: SnackBarThemeData(
              backgroundColor: const Color(0xFF334155), // slate-700
              contentTextStyle: const TextStyle(
                color: Color(0xFFF1F5F9), // slate-100
                fontSize: 14,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
              behavior: SnackBarBehavior.floating,
            ),
            useMaterial3: true,
          ),
          themeMode: themeMode,
          home: const MainScaffold(),
          debugShowCheckedModeBanner: false,
        );
      },
    );
  }
}
