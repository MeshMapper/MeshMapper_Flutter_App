import 'package:flutter/foundation.dart' show mapEquals;

import '../services/server_config.dart';
import '../utils/reporting_watts.dart';
import '../utils/gps_marker_colors.dart';
import '../utils/public_key.dart';
import 'flood_scope.dart';

/// User preferences for wardriving configuration
/// Reference: Settings in wardrive.js
class UserPreferences {
  /// Reporting category shared with the catalog and API (see PowerLevel).
  final double powerLevel;

  /// Legacy firmware metadata. Use powerDbm for reported output.
  final int txPower;

  /// External antenna enabled
  final bool externalAntenna;

  /// External antenna has been explicitly set by user (required before pinging)
  final bool externalAntennaSet;

  /// Auto-ping interval in seconds (15, 30, 60)
  final int autoPingInterval;

  /// Ignore carpeater signals (RSSI ≥ -30 dBm)
  final bool ignoreCarpeater;

  /// Full public key (upper-case 64 hex) of the user's own CARpeater, or
  /// null. Shared with the server on auth while [ignoreCarpeater] is on.
  final String? carpeaterPublicKey;

  /// Personal CARpeaters keyed by full public key. Names never leave the phone.
  final Map<String, String> savedCarpeaters;
  static const maxSavedCarpeaters = 16;

  /// An old disabled key is available for explicit restoration only.
  String? get dormantCarpeater => !ignoreCarpeater &&
          !savedCarpeaters.containsKey(carpeaterPublicKey)
      ? carpeaterPublicKey
      : null;

  UserPreferences? withCarpeater(String raw, String name) {
    final key = normalizePublicKey(raw);
    if (key == null || savedCarpeaters.containsKey(key) ||
        savedCarpeaters.length >= maxSavedCarpeaters) {
      return null;
    }
    return copyWith(
      savedCarpeaters: {...savedCarpeaters, key: name.trim()},
      clearCarpeaterPublicKey: key == carpeaterPublicKey,
    );
  }

  final int pathBytes;
  final int traceBytes;

  static Map<String, String> _readCars(Map<String, dynamic> json) {
    final cars = <String, String>{};
    final raw = json['savedCarpeaters'];
    if (raw is Map) {
      for (final entry in raw.entries) {
        if (entry.key is! String || entry.value is! String) continue;
        final key = normalizePublicKey(entry.key as String);
        if (key != null) cars[key] = (entry.value as String).trim();
        if (cars.length == maxSavedCarpeaters) break;
      }
    } else if (!json.containsKey('savedCarpeaters') &&
        json['ignoreCarpeater'] == true && json['carpeaterPublicKey'] is String) {
      final key = normalizePublicKey(json['carpeaterPublicKey'] as String);
      if (key != null) cars[key] = '';
    }
    return Map.unmodifiable(cars);
  }

  /// Power was auto-set based on device model (not manually selected)
  final bool autoPowerSet;

  /// Power level was manually selected by user
  final bool powerLevelSet;

  /// Offline mode enabled (no API uploads, accumulates to session files)
  final bool offlineMode;

  /// IATA zone code for geo-auth (determined from zone status response)
  final String? iataCode;

  /// Background mode enabled (requests "Always" location permission on iOS)
  final bool backgroundModeEnabled;

  /// Developer mode enabled (unlocked by tapping version 7 times)
  final bool developerModeEnabled;

  /// Map tile style (dark, light, satellite)
  final String mapStyle;

  /// Close app after disconnect (Android only)
  final bool closeAppAfterDisconnect;

  /// App theme mode (dark, light)
  final String themeMode;

  /// Unit system for distances (metric, imperial)
  final String unitSystem;

  /// Hybrid mode enabled (alternates Active + Discovery pings)
  final bool hybridModeEnabled;

  /// Smart Pinging: auto mode skips squares that already have a recent
  /// bidir or disc result. See DEVELOPMENT.md "Smart Pinging".
  final bool smartPingEnabled;

  /// Smart Pinging window in days ([SmartPingDays.min] to [SmartPingDays.max]).
  final int smartPingDays;

  /// Smart Pinging holds a flood (TX) ping back only for a green square (a
  /// heard echo), and never holds a discovery request. Off, a green or cyan
  /// square holds both. The region's value wins while it enforces Smart
  /// Pinging.
  final bool smartPingFloodOnly;

  /// Saved display filter. Keep the original key for existing installations.
  final bool smartPingRecentCoverageOnly;

  /// Scope discovery: after each discovery sweep, ask the repeaters found for
  /// the scopes they carry. See DEVELOPMENT.md "Scope Discovery".
  final bool scopeDiscoveryEnabled;

  /// Scope discovery refresh window in days ([ScopeDiscoveryDays.min] to
  /// [ScopeDiscoveryDays.max]).
  final int scopeDiscoveryDays;

  /// Show hollow circle markers on the map where pings were deferred by
  /// Smart Pinging.
  final bool showDeferredMarkers;
  final bool showScopeDiscoveryMarkers;

  /// Map auto-follow GPS position
  final bool mapAutoFollow;

  /// Map always north up (false = rotate with heading)
  final bool mapAlwaysNorth;

  /// Map rotation lock (disable rotation gestures)
  final bool mapRotationLocked;

  /// Disable RSSI carpeater filter (allow all signal strengths)
  final bool disableRssiFilter;

  /// Anonymous mode: rename companion to "Anonymous" during wardriving
  final bool anonymousMode;

  /// Explicit opt-in to append a publicly readable location to a tagged
  /// radio ping. The authenticated coverage upload always carries GPS.
  final bool broadcastCoords;

  /// Discovery drop: count failed discoveries as failed pings and report to API
  final bool discDropEnabled;

  /// Flood traffic enabled — gates display of Send Ping + Active + Hybrid
  /// controls. Default off; auto-flipped by the auth response's flood_disabled
  /// flag when the region allows flooding.
  final bool floodTrafficEnabled;

  /// Explicit intent only. Legacy automatic flood and Hybrid settings never
  /// opt a mapper in, and this switch alone grants no permission to send.
  final bool includeScopedFloods;

  /// Scheduled floods only. Discovery, Trace and manual sends have separate clocks.
  final int scopedFloodInterval;

  final PersonalFloodScopes personalFloodScopes;

  /// Legacy preference kept for storage compatibility. No radio slot is touched.
  final bool deleteChannelOnDisconnect;

  /// Minimum ping distance in meters (25m floor, user can increase)
  final int minPingDistanceMeters;

  /// Auto-stop auto-ping after 30 minutes of idle (no movement)
  final bool autoStopAfterIdle;

  /// Show the Top Heard repeaters overlay (best SNR first) on the map during
  /// wardriving
  final bool showTopRepeaters;

  /// Double the size of the Top Heard overlay for easier reading
  final bool largerTopRepeaters;

  /// Fewest and most rows the Top Heard overlay can show, and the default.
  static const int topHeardRowsMin = 3;
  static const int topHeardRowsMax = 8;
  static const int topHeardRowsDefault = 3;

  /// Rows the in-app Top Heard overlay shows (the RX row is extra). The Live
  /// Activity, CarPlay and watch always show 3.
  final int topHeardRows;

  /// Top Heard rows with no nickname show the repeater's server name instead
  /// of its hex ID.
  final bool topHeardShowNames;

  /// Live Activity heard rows show resolved repeater names (fewer, named
  /// rows). When false the card packs a two-column hex grid instead.
  final bool liveActivityShowNames;

  /// Coverage marker style on the map (dot, pin, diamond)
  final String markerStyle;

  /// GPS position marker style (arrow, car, bike, boat, walk)
  final String gpsMarkerStyle;

  /// GPS position marker colour, for every style ('default', 'green').
  /// See [GpsMarkerColors].
  final String gpsMarkerColor;

  /// Color vision type for accessibility (none, protanopia, deuteranopia, tritanopia, achromatopsia)
  final String colorVisionType;

  /// Download map tiles (base map + coverage overlay). When false, no tile network requests are made to save mobile data.
  final bool mapTilesEnabled;

  /// MeshMapper coverage raster overlay opacity (0.0 = fully transparent,
  /// 1.0 = fully opaque). Applied to the `meshmapper-overlay-layer` raster
  /// layer so users can see the base map underneath the coverage squares.
  final double coverageOverlayOpacity;

  /// Coverage grid preset, matching the web UI's Grid Mode: 300 = Simplified
  /// (300 m cells, the default), 100 = Detailed (100 m cells + 3×3 blob,
  /// applied server-side). Only these two values are valid.
  final int coverageGridSize;

  /// Draw a dashed line from a selected repeater to each coverage square that
  /// heard it. Off by default: near a busy repeater the lines hide the squares,
  /// which already show the coverage. The web keeps them on (`mm_std_repcov`).
  final bool showRepeaterCoverageLines;

  /// Disconnect alert: play audible alert when pinging stops unexpectedly (BLE disconnect, idle timeout, maintenance)
  final bool disconnectAlertEnabled;

  /// Custom API endpoint enabled (forwards wardrive payload to third-party URL)
  final bool customApiEnabled;

  /// Custom API endpoint URL (must be HTTPS)
  final String? customApiUrl;

  /// Custom API endpoint key (sent as X-API-Key header)
  final String? customApiKey;

  /// Whether the user has accepted the third-party data sharing disclaimer
  final bool customApiDisclaimerAccepted;

  /// Include device public key prefix in custom API payload (contact field)
  final bool customApiIncludeContact;

  const UserPreferences({
    this.powerLevel = lowReportingWatts,
    this.txPower = 22,
    this.externalAntenna = false,
    this.externalAntennaSet = false,
    this.autoPingInterval = 30,
    this.ignoreCarpeater = false,
    this.carpeaterPublicKey,
    this.savedCarpeaters = const {},
    this.pathBytes = 3,
    this.traceBytes = 4,
    this.autoPowerSet = false,
    this.powerLevelSet = false,
    this.offlineMode = false,
    this.iataCode,
    this.backgroundModeEnabled = false,
    this.developerModeEnabled = false,
    this.mapStyle = 'liberty',
    this.closeAppAfterDisconnect = false,
    this.themeMode = 'dark',
    this.unitSystem = 'metric',
    this.hybridModeEnabled = true,
    this.smartPingEnabled = true,
    this.smartPingDays = SmartPingDays.defaultDays,
    this.smartPingFloodOnly = true,
    this.smartPingRecentCoverageOnly = false,
    this.scopeDiscoveryEnabled = false,
    this.scopeDiscoveryDays = ScopeDiscoveryDays.defaultDays,
    this.showDeferredMarkers = true,
    this.showScopeDiscoveryMarkers = true,
    this.mapAutoFollow = false,
    this.mapAlwaysNorth = true,
    this.mapRotationLocked = false,
    this.disableRssiFilter = false,
    this.anonymousMode = false,
    this.broadcastCoords = false,
    this.discDropEnabled = false,
    this.floodTrafficEnabled = false,
    this.includeScopedFloods = false,
    this.scopedFloodInterval = 60,
    this.personalFloodScopes = const PersonalFloodScopes(),
    this.deleteChannelOnDisconnect = true,
    this.minPingDistanceMeters = 25,
    this.autoStopAfterIdle = true,
    this.showTopRepeaters = false,
    this.largerTopRepeaters = false,
    this.topHeardRows = topHeardRowsDefault,
    this.topHeardShowNames = false,
    this.liveActivityShowNames = true,
    this.markerStyle = 'dot',
    this.gpsMarkerStyle = 'arrow',
    this.gpsMarkerColor = GpsMarkerColors.defaultChoice,
    this.colorVisionType = 'none',
    this.mapTilesEnabled = true,
    this.coverageOverlayOpacity = 0.7,
    this.coverageGridSize = 300,
    this.showRepeaterCoverageLines = false,
    this.disconnectAlertEnabled = false,
    this.customApiEnabled = false,
    this.customApiUrl,
    this.customApiKey,
    this.customApiDisclaimerAccepted = false,
    this.customApiIncludeContact = true,
  });

  /// Restore individual preferences so invalid fields do not hide unrelated
  /// saved settings.
  factory UserPreferences.fromJson(Map<String, dynamic> json) {
    T? read<T>(String key) {
      final value = json[key];
      if (value is! T || (value is num && !value.isFinite)) return null;
      return value;
    }

    return UserPreferences(
      powerLevel: readOutput(
          json['power_dbm'], read<num>('powerLevel') ?? lowReportingWatts),
      txPower: read<int>('txPower') ?? 22,
      externalAntenna: read<bool>('externalAntenna') ?? false,
      externalAntennaSet: read<bool>('externalAntennaSet') ?? false,
      autoPingInterval: read<int>('autoPingInterval') ?? 30,
      ignoreCarpeater: read<bool>('ignoreCarpeater') ?? false,
      carpeaterPublicKey:
          normalizePublicKey(read<String>('carpeaterPublicKey')),
      savedCarpeaters: ServerConfig.isAlpha ? _readCars(json) : const {},
      pathBytes: read<int>('pathBytes') == 2 ? 2 : 3,
      traceBytes: read<int>('traceBytes') == 2 ? 2 : 4,
      autoPowerSet: read<bool>('autoPowerSet') ?? false,
      powerLevelSet: read<bool>('powerLevelSet') ?? false,
      offlineMode: false, // Never persist - always off by default
      iataCode: read<String>('iataCode'),
      backgroundModeEnabled: read<bool>('backgroundModeEnabled') ?? false,
      developerModeEnabled: read<bool>('developerModeEnabled') ?? false,
      mapStyle: read<String>('mapStyle') ?? 'liberty',
      closeAppAfterDisconnect: read<bool>('closeAppAfterDisconnect') ?? false,
      themeMode: read<String>('themeMode') ?? 'dark',
      unitSystem: read<String>('unitSystem') ?? 'metric',
      hybridModeEnabled: read<bool>('hybridModeEnabled') ?? true,
      smartPingEnabled: read<bool>('smartPingEnabled') ?? true,
      smartPingFloodOnly: read<bool>('smartPingFloodOnly') ?? true,
      smartPingRecentCoverageOnly:
          read<bool>('smartPingRecentCoverageOnly') ?? false,
      showDeferredMarkers: read<bool>('showDeferredMarkers') ?? true,
      showScopeDiscoveryMarkers: read<bool>('showScopeDiscoveryMarkers') ?? true,
      smartPingDays: switch (read<num>('smartPingDays')?.toInt()) {
        final int d when d >= SmartPingDays.min && d <= SmartPingDays.max => d,
        _ => SmartPingDays.defaultDays,
      },
      scopeDiscoveryEnabled: read<bool>('scopeDiscoveryEnabled') ?? false,
      scopeDiscoveryDays: switch (read<num>('scopeDiscoveryDays')?.toInt()) {
        null => ScopeDiscoveryDays.defaultDays,
        final int d when d < ScopeDiscoveryDays.min => ScopeDiscoveryDays.min,
        final int d when d > ScopeDiscoveryDays.max => ScopeDiscoveryDays.max,
        final int d => d,
      },
      mapAutoFollow: read<bool>('mapAutoFollow') ?? false,
      mapAlwaysNorth: read<bool>('mapAlwaysNorth') ?? true,
      mapRotationLocked: read<bool>('mapRotationLocked') ?? false,
      disableRssiFilter: read<bool>('disableRssiFilter') ?? false,
      anonymousMode: read<bool>('anonymousMode') ?? false,
      broadcastCoords: !ServerConfig.isAlpha && (read<bool>('broadcastCoords') ?? false),
      discDropEnabled: read<bool>('discDropEnabled') ?? false,
      floodTrafficEnabled: read<bool>('floodTrafficEnabled') ?? false,
      includeScopedFloods: read<bool>('includeScopedFloods') ?? false,
      scopedFloodInterval: switch (read<int>('scopedFloodInterval')) {
        30 => 30,
        120 => 120,
        _ => 60,
      },
      personalFloodScopes:
          PersonalFloodScopes.fromJson(json['personalFloodScopes']),
      deleteChannelOnDisconnect:
          read<bool>('deleteChannelOnDisconnect') ?? true,
      minPingDistanceMeters: read<int>('minPingDistanceMeters') ?? 25,
      autoStopAfterIdle: read<bool>('autoStopAfterIdle') ?? true,
      showTopRepeaters: read<bool>('showTopRepeaters') ?? false,
      largerTopRepeaters: read<bool>('largerTopRepeaters') ?? false,
      topHeardRows: _topHeardRowsFromJson(json['topHeardRows']),
      topHeardShowNames: read<bool>('topHeardShowNames') ?? false,
      liveActivityShowNames: read<bool>('liveActivityShowNames') ?? true,
      markerStyle: read<String>('markerStyle') ?? 'dot',
      gpsMarkerStyle: _migrateGpsMarkerStyle(read<String>('gpsMarkerStyle')),
      gpsMarkerColor: GpsMarkerColors.normalize(
          json['gpsMarkerColor'] is String ? json['gpsMarkerColor'] : null),
      colorVisionType: read<String>('colorVisionType') ?? 'none',
      mapTilesEnabled: read<bool>('mapTilesEnabled') ?? true,
      coverageOverlayOpacity:
          read<num>('coverageOverlayOpacity')?.toDouble() ?? 0.7,
      coverageGridSize: switch (read<num>('coverageGridSize')?.toInt()) {
        100 => 100,
        _ => 300,
      },
      showRepeaterCoverageLines:
          read<bool>('showRepeaterCoverageLines') ?? false,
      disconnectAlertEnabled: read<bool>('disconnectAlertEnabled') ?? false,
      customApiEnabled: read<bool>('customApiEnabled') ?? false,
      customApiUrl: read<String>('customApiUrl'),
      customApiKey: read<String>('customApiKey'),
      customApiDisclaimerAccepted:
          read<bool>('customApiDisclaimerAccepted') ?? false,
      // The historical sharing default applies only to a missing preference.
      customApiIncludeContact: !json.containsKey('customApiIncludeContact') ||
          read<bool>('customApiIncludeContact') == true,
    );
  }

  /// JSON key the pre-share versions wrote the 6-hex CARpeater prefix under.
  static const String legacyCarpeaterJsonKey = 'ignoreRepeaterId';

  /// Strips the old 6-hex CARpeater prefix out of a stored preferences map.
  ///
  /// Returns the cleaned map and whether a prefix was actually there. The
  /// prefix is not kept in any form: the filter needs the full public key
  /// now, and the switch is turned off with it so an unshared prefix can
  /// never be reported. A map without the legacy key is returned untouched.
  static ({Map<String, dynamic> json, bool wiped}) stripLegacyCarpeater(
      Map<String, dynamic> json) {
    if (!json.containsKey(legacyCarpeaterJsonKey)) {
      return (json: json, wiped: false);
    }
    final legacy = json[legacyCarpeaterJsonKey];
    final wiped = legacy is String && legacy.isNotEmpty;
    final cleaned = Map<String, dynamic>.from(json)
      ..remove(legacyCarpeaterJsonKey);
    if (wiped) cleaned['ignoreCarpeater'] = false;
    return (json: cleaned, wiped: wiped);
  }

  /// Migrate the legacy 'pacman' gps marker id to 'chomper' after the rename.
  static String _migrateGpsMarkerStyle(String? value) {
    if (value == null) return 'arrow';
    if (value == 'pacman') return 'chomper';
    return value;
  }

  /// A stored Top Heard row count, clamped to the supported range. A missing
  /// or non-numeric value (or NaN/infinity) gives [topHeardRowsDefault], so a
  /// bad stored value never reaches the UI.
  static int _topHeardRowsFromJson(Object? value) {
    if (value is! num || !value.isFinite) return topHeardRowsDefault;
    return value.toInt().clamp(topHeardRowsMin, topHeardRowsMax);
  }

  /// Convert to JSON (for persistence)
  Map<String, dynamic> toJson() {
    return {
      'power_dbm': powerDbm,
      'powerLevel': powerLevel,
      'txPower': txPower,
      'externalAntenna': externalAntenna,
      'externalAntennaSet': externalAntennaSet,
      'autoPingInterval': autoPingInterval,
      'ignoreCarpeater': ignoreCarpeater,
      'carpeaterPublicKey': carpeaterPublicKey,
      if (ServerConfig.isAlpha) 'savedCarpeaters': savedCarpeaters,
      'pathBytes': pathBytes,
      'traceBytes': traceBytes,
      'autoPowerSet': autoPowerSet,
      'powerLevelSet': powerLevelSet,
      // offlineMode intentionally not persisted - always off on app start
      'iataCode': iataCode,
      'backgroundModeEnabled': backgroundModeEnabled,
      'developerModeEnabled': developerModeEnabled,
      'mapStyle': mapStyle,
      'closeAppAfterDisconnect': closeAppAfterDisconnect,
      'themeMode': themeMode,
      'unitSystem': unitSystem,
      'hybridModeEnabled': hybridModeEnabled,
      'smartPingEnabled': smartPingEnabled,
      'smartPingDays': smartPingDays,
      'smartPingFloodOnly': smartPingFloodOnly,
      'smartPingRecentCoverageOnly': smartPingRecentCoverageOnly,
      'scopeDiscoveryEnabled': scopeDiscoveryEnabled,
      'scopeDiscoveryDays': scopeDiscoveryDays,
      'showDeferredMarkers': showDeferredMarkers,
      if (ServerConfig.isAlpha) 'showScopeDiscoveryMarkers': showScopeDiscoveryMarkers,
      'mapAutoFollow': mapAutoFollow,
      'mapAlwaysNorth': mapAlwaysNorth,
      'mapRotationLocked': mapRotationLocked,
      'disableRssiFilter': disableRssiFilter,
      'anonymousMode': anonymousMode,
      if (!ServerConfig.isAlpha) 'broadcastCoords': broadcastCoords,
      'discDropEnabled': discDropEnabled,
      'floodTrafficEnabled': floodTrafficEnabled,
      'includeScopedFloods': includeScopedFloods,
      'scopedFloodInterval': scopedFloodInterval,
      'personalFloodScopes': personalFloodScopes.toJson(),
      'deleteChannelOnDisconnect': deleteChannelOnDisconnect,
      'minPingDistanceMeters': minPingDistanceMeters,
      'autoStopAfterIdle': autoStopAfterIdle,
      'showTopRepeaters': showTopRepeaters,
      'largerTopRepeaters': largerTopRepeaters,
      'topHeardRows': topHeardRows,
      'topHeardShowNames': topHeardShowNames,
      'liveActivityShowNames': liveActivityShowNames,
      'markerStyle': markerStyle,
      'gpsMarkerStyle': gpsMarkerStyle,
      'gpsMarkerColor': gpsMarkerColor,
      'colorVisionType': colorVisionType,
      'mapTilesEnabled': mapTilesEnabled,
      'coverageOverlayOpacity': coverageOverlayOpacity,
      'coverageGridSize': coverageGridSize,
      'showRepeaterCoverageLines': showRepeaterCoverageLines,
      'disconnectAlertEnabled': disconnectAlertEnabled,
      'customApiEnabled': customApiEnabled,
      'customApiUrl': customApiUrl,
      'customApiKey': customApiKey,
      'customApiDisclaimerAccepted': customApiDisclaimerAccepted,
      'customApiIncludeContact': customApiIncludeContact,
    };
  }

  /// Copy with modifications
  UserPreferences copyWith({
    double? powerLevel,
    int? txPower,
    bool? externalAntenna,
    bool? externalAntennaSet,
    int? autoPingInterval,
    bool? ignoreCarpeater,
    String? carpeaterPublicKey,
    bool clearCarpeaterPublicKey = false,
    Map<String, String>? savedCarpeaters,
    int? pathBytes,
    int? traceBytes,
    bool? autoPowerSet,
    bool? powerLevelSet,
    bool? offlineMode,
    String? iataCode,
    bool? backgroundModeEnabled,
    bool? developerModeEnabled,
    String? mapStyle,
    bool? closeAppAfterDisconnect,
    String? themeMode,
    String? unitSystem,
    bool? hybridModeEnabled,
    bool? smartPingEnabled,
    int? smartPingDays,
    bool? smartPingFloodOnly,
    bool? smartPingRecentCoverageOnly,
    bool? scopeDiscoveryEnabled,
    int? scopeDiscoveryDays,
    bool? showDeferredMarkers,
    bool? showScopeDiscoveryMarkers,
    bool? mapAutoFollow,
    bool? mapAlwaysNorth,
    bool? mapRotationLocked,
    bool? disableRssiFilter,
    bool? anonymousMode,
    bool? broadcastCoords,
    bool? discDropEnabled,
    bool? floodTrafficEnabled,
    bool? includeScopedFloods,
    int? scopedFloodInterval,
    PersonalFloodScopes? personalFloodScopes,
    bool? deleteChannelOnDisconnect,
    int? minPingDistanceMeters,
    bool? autoStopAfterIdle,
    bool? showTopRepeaters,
    bool? largerTopRepeaters,
    int? topHeardRows,
    bool? topHeardShowNames,
    bool? liveActivityShowNames,
    String? markerStyle,
    String? gpsMarkerStyle,
    String? gpsMarkerColor,
    String? colorVisionType,
    bool? mapTilesEnabled,
    double? coverageOverlayOpacity,
    int? coverageGridSize,
    bool? showRepeaterCoverageLines,
    bool? disconnectAlertEnabled,
    bool? customApiEnabled,
    String? customApiUrl,
    String? customApiKey,
    bool? customApiDisclaimerAccepted,
    bool? customApiIncludeContact,
  }) {
    return UserPreferences(
      powerLevel: powerLevel ?? this.powerLevel,
      txPower: txPower ?? this.txPower,
      externalAntenna: externalAntenna ?? this.externalAntenna,
      externalAntennaSet: externalAntennaSet ?? this.externalAntennaSet,
      autoPingInterval: autoPingInterval ?? this.autoPingInterval,
      ignoreCarpeater: ignoreCarpeater ?? this.ignoreCarpeater,
      carpeaterPublicKey: clearCarpeaterPublicKey
          ? null
          : (carpeaterPublicKey ?? this.carpeaterPublicKey),
      savedCarpeaters: savedCarpeaters == null
          ? this.savedCarpeaters
          : Map.unmodifiable(savedCarpeaters),
      pathBytes: pathBytes ?? this.pathBytes,
      traceBytes: traceBytes ?? this.traceBytes,
      autoPowerSet: autoPowerSet ?? this.autoPowerSet,
      powerLevelSet: powerLevelSet ?? this.powerLevelSet,
      offlineMode: offlineMode ?? this.offlineMode,
      iataCode: iataCode ?? this.iataCode,
      backgroundModeEnabled:
          backgroundModeEnabled ?? this.backgroundModeEnabled,
      developerModeEnabled: developerModeEnabled ?? this.developerModeEnabled,
      mapStyle: mapStyle ?? this.mapStyle,
      closeAppAfterDisconnect:
          closeAppAfterDisconnect ?? this.closeAppAfterDisconnect,
      themeMode: themeMode ?? this.themeMode,
      unitSystem: unitSystem ?? this.unitSystem,
      hybridModeEnabled: hybridModeEnabled ?? this.hybridModeEnabled,
      smartPingEnabled: smartPingEnabled ?? this.smartPingEnabled,
      smartPingDays: smartPingDays ?? this.smartPingDays,
      smartPingFloodOnly: smartPingFloodOnly ?? this.smartPingFloodOnly,
      smartPingRecentCoverageOnly:
          smartPingRecentCoverageOnly ?? this.smartPingRecentCoverageOnly,
      scopeDiscoveryEnabled:
          scopeDiscoveryEnabled ?? this.scopeDiscoveryEnabled,
      scopeDiscoveryDays: scopeDiscoveryDays ?? this.scopeDiscoveryDays,
      showDeferredMarkers: showDeferredMarkers ?? this.showDeferredMarkers,
      showScopeDiscoveryMarkers: showScopeDiscoveryMarkers ?? this.showScopeDiscoveryMarkers,
      mapAutoFollow: mapAutoFollow ?? this.mapAutoFollow,
      mapAlwaysNorth: mapAlwaysNorth ?? this.mapAlwaysNorth,
      mapRotationLocked: mapRotationLocked ?? this.mapRotationLocked,
      disableRssiFilter: disableRssiFilter ?? this.disableRssiFilter,
      anonymousMode: anonymousMode ?? this.anonymousMode,
      broadcastCoords: broadcastCoords ?? this.broadcastCoords,
      discDropEnabled: discDropEnabled ?? this.discDropEnabled,
      floodTrafficEnabled: floodTrafficEnabled ?? this.floodTrafficEnabled,
      includeScopedFloods: includeScopedFloods ?? this.includeScopedFloods,
      scopedFloodInterval: scopedFloodInterval ?? this.scopedFloodInterval,
      personalFloodScopes: personalFloodScopes ?? this.personalFloodScopes,
      deleteChannelOnDisconnect:
          deleteChannelOnDisconnect ?? this.deleteChannelOnDisconnect,
      minPingDistanceMeters:
          minPingDistanceMeters ?? this.minPingDistanceMeters,
      autoStopAfterIdle: autoStopAfterIdle ?? this.autoStopAfterIdle,
      showTopRepeaters: showTopRepeaters ?? this.showTopRepeaters,
      largerTopRepeaters: largerTopRepeaters ?? this.largerTopRepeaters,
      topHeardRows: topHeardRows ?? this.topHeardRows,
      topHeardShowNames: topHeardShowNames ?? this.topHeardShowNames,
      liveActivityShowNames:
          liveActivityShowNames ?? this.liveActivityShowNames,
      markerStyle: markerStyle ?? this.markerStyle,
      gpsMarkerStyle: gpsMarkerStyle ?? this.gpsMarkerStyle,
      gpsMarkerColor: gpsMarkerColor ?? this.gpsMarkerColor,
      colorVisionType: colorVisionType ?? this.colorVisionType,
      mapTilesEnabled: mapTilesEnabled ?? this.mapTilesEnabled,
      coverageOverlayOpacity:
          coverageOverlayOpacity ?? this.coverageOverlayOpacity,
      coverageGridSize: coverageGridSize ?? this.coverageGridSize,
      showRepeaterCoverageLines:
          showRepeaterCoverageLines ?? this.showRepeaterCoverageLines,
      disconnectAlertEnabled:
          disconnectAlertEnabled ?? this.disconnectAlertEnabled,
      customApiEnabled: customApiEnabled ?? this.customApiEnabled,
      customApiUrl: customApiUrl ?? this.customApiUrl,
      customApiKey: customApiKey ?? this.customApiKey,
      customApiDisclaimerAccepted:
          customApiDisclaimerAccepted ?? this.customApiDisclaimerAccepted,
      customApiIncludeContact:
          customApiIncludeContact ?? this.customApiIncludeContact,
    );
  }

  int get powerDbm => outputDbm(powerLevel);

  String get powerLevelDisplay => PowerLevel.display(powerLevel);

  String get powerLevelDisplayWithDbm => PowerLevel.selectorLabel(powerLevel);

  /// Get auto-ping interval display string
  String get autoPingIntervalDisplay {
    if (autoPingInterval == 15) return '15 seconds';
    if (autoPingInterval == 30) return '30 seconds';
    if (autoPingInterval == 60) return '60 seconds';
    return '$autoPingInterval seconds';
  }

  /// Get min ping distance display string
  String get minPingDistanceDisplay => '${minPingDistanceMeters}m';

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is UserPreferences &&
        other.powerLevel == powerLevel &&
        other.txPower == txPower &&
        other.externalAntenna == externalAntenna &&
        other.externalAntennaSet == externalAntennaSet &&
        other.autoPingInterval == autoPingInterval &&
        other.ignoreCarpeater == ignoreCarpeater &&
        other.carpeaterPublicKey == carpeaterPublicKey &&
        mapEquals(other.savedCarpeaters, savedCarpeaters) &&
        other.pathBytes == pathBytes &&
        other.traceBytes == traceBytes &&
        other.autoPowerSet == autoPowerSet &&
        other.offlineMode == offlineMode &&
        other.iataCode == iataCode &&
        other.backgroundModeEnabled == backgroundModeEnabled &&
        other.developerModeEnabled == developerModeEnabled &&
        other.mapStyle == mapStyle &&
        other.closeAppAfterDisconnect == closeAppAfterDisconnect &&
        other.themeMode == themeMode &&
        other.unitSystem == unitSystem &&
        other.hybridModeEnabled == hybridModeEnabled &&
        other.smartPingEnabled == smartPingEnabled &&
        other.smartPingDays == smartPingDays &&
        other.smartPingFloodOnly == smartPingFloodOnly &&
        other.smartPingRecentCoverageOnly == smartPingRecentCoverageOnly &&
        other.scopeDiscoveryEnabled == scopeDiscoveryEnabled &&
        other.scopeDiscoveryDays == scopeDiscoveryDays &&
        other.mapAutoFollow == mapAutoFollow &&
        other.mapAlwaysNorth == mapAlwaysNorth &&
        other.mapRotationLocked == mapRotationLocked &&
        other.disableRssiFilter == disableRssiFilter &&
        other.anonymousMode == anonymousMode &&
        other.broadcastCoords == broadcastCoords &&
        other.discDropEnabled == discDropEnabled &&
        other.floodTrafficEnabled == floodTrafficEnabled &&
        other.includeScopedFloods == includeScopedFloods &&
        other.scopedFloodInterval == scopedFloodInterval &&
        other.personalFloodScopes == personalFloodScopes &&
        other.deleteChannelOnDisconnect == deleteChannelOnDisconnect &&
        other.minPingDistanceMeters == minPingDistanceMeters &&
        other.autoStopAfterIdle == autoStopAfterIdle &&
        other.showTopRepeaters == showTopRepeaters &&
        other.topHeardRows == topHeardRows &&
        other.topHeardShowNames == topHeardShowNames &&
        other.liveActivityShowNames == liveActivityShowNames &&
        other.markerStyle == markerStyle &&
        other.gpsMarkerStyle == gpsMarkerStyle &&
        other.gpsMarkerColor == gpsMarkerColor &&
        other.colorVisionType == colorVisionType &&
        other.mapTilesEnabled == mapTilesEnabled &&
        other.coverageOverlayOpacity == coverageOverlayOpacity &&
        other.showRepeaterCoverageLines == showRepeaterCoverageLines &&
        other.disconnectAlertEnabled == disconnectAlertEnabled &&
        other.customApiEnabled == customApiEnabled &&
        other.customApiUrl == customApiUrl &&
        other.customApiKey == customApiKey &&
        other.customApiDisclaimerAccepted == customApiDisclaimerAccepted &&
        other.customApiIncludeContact == customApiIncludeContact;
  }

  @override
  int get hashCode {
    return Object.hashAll([
      powerLevel,
      txPower,
      externalAntenna,
      externalAntennaSet,
      autoPingInterval,
      ignoreCarpeater,
      carpeaterPublicKey,
      Object.hashAllUnordered(savedCarpeaters.entries
          .map((entry) => Object.hash(entry.key, entry.value))),
      pathBytes,
      traceBytes,
      autoPowerSet,
      offlineMode,
      iataCode,
      backgroundModeEnabled,
      developerModeEnabled,
      mapStyle,
      closeAppAfterDisconnect,
      themeMode,
      unitSystem,
      hybridModeEnabled,
      smartPingEnabled,
      smartPingDays,
      smartPingFloodOnly,
      smartPingRecentCoverageOnly,
      scopeDiscoveryEnabled,
      scopeDiscoveryDays,
      mapAutoFollow,
      mapAlwaysNorth,
      mapRotationLocked,
      disableRssiFilter,
      anonymousMode,
      broadcastCoords,
      discDropEnabled,
      floodTrafficEnabled,
      includeScopedFloods,
      scopedFloodInterval,
      personalFloodScopes,
      deleteChannelOnDisconnect,
      minPingDistanceMeters,
      autoStopAfterIdle,
      showTopRepeaters,
      topHeardRows,
      topHeardShowNames,
      liveActivityShowNames,
      markerStyle,
      gpsMarkerStyle,
      gpsMarkerColor,
      colorVisionType,
      mapTilesEnabled,
      coverageOverlayOpacity,
      showRepeaterCoverageLines,
      disconnectAlertEnabled,
      customApiEnabled,
      customApiUrl,
      customApiKey,
      customApiDisclaimerAccepted,
      customApiIncludeContact,
    ]);
  }

  /// Check if using imperial units
  bool get isImperial => unitSystem == 'imperial';
}

/// Power level options
class PowerLevel {
  static const double low = lowReportingWatts; // 22 dBm
  static const double medium = 0.6; // 28 dBm (Heltec V4 boosted)
  static const double high = 1.0; // 30 dBm (1W PA modules)
  static const double veryHigh = 2.0; // 33 dBm (2W PA modules)

  static double watts(int dbm) => wattsForDbm(dbm);
  static const dbmOptions = [14, 17, 20, 22, 28, 30, 33];
  static final values = List<double>.unmodifiable(dbmOptions.map(wattsForDbm));

  static String display(double level) => '${outputDbm(level)} dBm';

  static String selectorLabel(double level) {
    final dbm = outputDbm(level);
    final equivalent = const {
      14: '25 mW',
      17: '50 mW',
      20: '100 mW',
      22: '160 mW',
      28: '630 mW',
      30: '1 W',
      33: '2 W'
    }[dbm];
    return equivalent == null ? display(level) : '$dbm dBm ($equivalent)';
  }

  static int getTxPower(double powerLevel) => outputDbm(powerLevel);
}

/// Auto-ping interval options
class AutoPingInterval {
  static const int fast = 15; // 15 seconds
  static const int normal = 30; // 30 seconds (default)
  static const int slow = 60; // 60 seconds

  static const List<int> values = [fast, normal, slow];
}

/// Minimum ping distance (meters)
class MinPingDistance {
  static const int min = 25;
}

/// Smart Pinging window bounds (days). Any whole number in the range is
/// accepted; an enforced window from the regional admin uses the same range.
class SmartPingDays {
  static const int min = 1;
  static const int max = 365;
  static const int defaultDays = 14;
}

/// Scope discovery refresh window bounds (days). Stored values are clamped
/// into range rather than falling back to the default, so an admin-set
/// window that briefly went out of bounds is never silently discarded.
class ScopeDiscoveryDays {
  static const int min = 7;
  static const int max = 365;
  static const int defaultDays = 14;
}
