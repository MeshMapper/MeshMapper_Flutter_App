import 'package:geolocator/geolocator.dart';

import '../models/user_preferences.dart';
import 'api_service.dart';
import 'server_config.dart';

/// Effective drive settings. Keep saved preferences intact across builds.
/// Scope checks still require a live offer and a supported companion.
class DriveAutomation {
  const DriveAutomation(this._prefs, this._api);

  final UserPreferences _prefs;
  final ApiService _api;

  bool get autoSkip =>
      ServerConfig.isAlpha || _api.enforceSmartPing || _prefs.smartPingEnabled;
  int get skipDays {
    if (ServerConfig.isAlpha) return 7;
    return _api.enforceSmartPing ? _api.apiSmartPingDays : _prefs.smartPingDays;
  }

  bool get floodOnly {
    if (ServerConfig.isAlpha) return false;
    return _api.enforceSmartPing
        ? _api.apiSmartPingFloodOnly
        : _prefs.smartPingFloodOnly;
  }

  bool get scopeDiscovery =>
      ServerConfig.isAlpha ||
      _api.enforceScopeDiscovery ||
      _prefs.scopeDiscoveryEnabled;
  int get scopeDays {
    if (ServerConfig.isAlpha) return 14;
    return _api.enforceScopeDiscovery
        ? _api.apiScopeRefreshDays
        : _prefs.scopeDiscoveryDays;
  }

  bool get reportNoReply =>
      ServerConfig.isAlpha || _prefs.discDropEnabled || _api.enforceDiscDrop;
  bool get stopAfterIdle => ServerConfig.isAlpha || _prefs.autoStopAfterIdle;
}

/// Mirrors the stationary guard. Three consecutive fixes outside the 150 m
/// anchor move the clock, so isolated GPS spikes cannot keep a drive alive.
class DriveIdleClock {
  static const timeout = Duration(minutes: 30);
  Position? _anchor;
  DateTime? _lastFix;
  int _outside = 0;
  DateTime? since;

  void reset() {
    since = null;
    _anchor = null;
    _lastFix = null;
    _outside = 0;
  }

  bool expired(Position fix, DateTime now) {
    final anchor = _anchor;
    // A single Alpha opportunity can announce the next deadline both before
    // and after validation. Count each GPS sample only once.
    final last = _lastFix;
    if (!ServerConfig.isAlpha || last == null || fix.timestamp.isAfter(last)) {
      _lastFix = fix.timestamp;
      if (anchor != null &&
          Geolocator.distanceBetween(anchor.latitude, anchor.longitude,
                  fix.latitude, fix.longitude) >
              150) {
        _outside++;
      } else {
        _outside = 0;
      }
      if (anchor == null || _outside >= 3) {
        _anchor = fix;
        _outside = 0;
        // A slow first fix does not constitute movement.
        if (anchor != null || !ServerConfig.isAlpha || since == null) {
          since = now;
        }
      }
    }
    return since != null && now.difference(since!) >= timeout;
  }
}
