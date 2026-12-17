import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:hive_flutter/hive_flutter.dart';

import 'portal_token_store.dart';
import 'server_config.dart';

class ServerSettings {
  const ServerSettings({this.dev = false});

  final bool dev;

  static const ServerSettings live = ServerSettings();

  ServerEnvironment get environment =>
      dev ? ServerEnvironment.dev : ServerEnvironment.live;
}

/// Access to the retired Dev app key for migration. Portal and forwarding
/// credentials are independent.
abstract class ServerKeyStore {
  Future<String?> readServerKey();
  Future<void> deleteServerKey();
}

class ServerSettingsStore {
  static const String preferencesBoxName = 'user_preferences';
  static const String settingsKey = 'developer_server';
  static const int _version = 1;
  static const Duration _timeout = Duration(seconds: 5);

  final ServerKeyStore _keys;
  static Future<ServerSettings>? _startup;

  ServerSettingsStore({ServerKeyStore? keys}) : _keys = keys ?? _defaultKeys();

  static ServerKeyStore _defaultKeys() {
    if (kIsWeb) return InMemoryTokenStore();
    return SecureTokenStore();
  }

  static Map<String, Object> _record(ServerSettings settings,
      {required bool cleaned}) => {
        'version': _version,
        'environment': settings.environment.name,
        'legacy_key_removed': cleaned,
      };

  static bool _developerMode(Object? raw) {
    if (raw == null) return false;
    if (raw is! Map ||
        (raw.containsKey('developerModeEnabled') &&
            raw['developerModeEnabled'] is! bool)) {
      throw const FormatException('Invalid developer preference');
    }
    return raw['developerModeEnabled'] == true;
  }

  static ServerSettings _readVersioned(Object? raw) {
    if (raw is! Map || raw['version'] != _version ||
        raw['legacy_key_removed'] is! bool) {
      throw const FormatException('Invalid server preference');
    }
    return switch (raw['environment']) {
      'live' => ServerSettings.live,
      'dev' => const ServerSettings(dev: true),
      _ => throw const FormatException('Unknown server preference'),
    };
  }

  /// The old effective selection used all three signals. Persist that decision
  /// before touching the old key, so a retry after deletion cannot infer Live.
  Future<ServerSettings> _migrate(Box<dynamic> box) async {
    final raw = box.get(settingsKey);
    final preferences = box.get('preferences');
    final developerMode = _developerMode(preferences);
    final ServerSettings selected;
    if (raw is Map && raw.containsKey('version')) {
      selected = _readVersioned(raw);
      if (selected.dev && !developerMode) {
        throw const FormatException('Inconsistent developer preference');
      }
      // A previous flush may have failed after Hive changed its in-memory map.
      await box.flush();
      if (raw['legacy_key_removed'] == true) return selected;
    } else {
      if (raw != null && (raw is! Map || raw['dev'] is! bool)) {
        throw const FormatException('Unknown legacy server preference');
      }
      final wasDev = developerMode && raw is Map && raw['dev'] == true;
      final key = wasDev ? await _keys.readServerKey().timeout(_timeout) : null;
      selected = ServerSettings(dev: key != null && key.trim().isNotEmpty);
      await box.put(settingsKey, _record(selected, cleaned: false));
      await box.flush();
    }

    // A successful read after deletion distinguishes absence from a locked
    // keystore or a delete that silently failed.
    // Retrying a timed-out delete only touches the same retired key.
    await _keys.deleteServerKey().timeout(_timeout);
    if (await _keys.readServerKey().timeout(_timeout) != null) {
      throw StateError('Could not retire the old server key');
    }
    await box.put(settingsKey, _record(selected, cleaned: true));
    await box.flush();
    return selected;
  }

  Future<void> save(Box<dynamic> box, ServerSettings settings,
      {bool Function()? canCommit}) async {
    final current = box.get(settingsKey);
    _readVersioned(current);
    if ((current as Map)['legacy_key_removed'] != true ||
        (settings.dev && !_developerMode(box.get('preferences')))) {
      throw StateError('The server setting is unavailable');
    }
    if (canCommit != null && !canCommit()) {
      throw StateError('The server is now in use');
    }
    await box.put(settingsKey, _record(settings, cleaned: true));
  }

  /// Commit the two settings as one Hive write.
  Future<void> disableDeveloperMode(
      Box<dynamic> box, Map<String, dynamic> preferences) async {
    final current = box.get(settingsKey);
    _readVersioned(current);
    if ((current as Map)['legacy_key_removed'] != true) {
      throw StateError('The server setting is unavailable');
    }
    await box.putAll({
      'preferences': {...preferences, 'developerModeEnabled': false},
      settingsKey: _record(ServerSettings.live, cleaned: true),
    });
  }

  /// Resolve the server before creating any service that can make a request.
  /// All callers share an in-flight startup attempt, and a failure can retry.
  Future<ServerSettings> applyAtStartup() =>
      _startup ??= _applyAtStartup().whenComplete(() => _startup = null);

  Future<ServerSettings> _applyAtStartup() async {
    final box = await Hive.openBox(preferencesBoxName, crashRecovery: false)
        .timeout(_timeout);
    final settings = await _migrate(box);
    ServerConfig.use(settings.environment);
    return settings;
  }
}
