import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../utils/debug_logger_io.dart';
import '../utils/reporting_watts.dart';
import 'server_config.dart';

/// Represents an offline wardriving session stored locally
class OfflineSession {
  final String filename;
  final DateTime createdAt;
  final int pingCount;
  final Map<String, dynamic> data;
  final String? devicePublicKey; // Device public key for auth during upload
  final String? deviceName; // Device name for display
  final String? contactUri; // Signed contact URI for registration during upload
  final String?
      radioConfig; // Radio config captured at record time ("910.525,62.5,7,5")
  final String?
      deviceModel; // Device model/manufacturer captured at record time
  final double? powerLevel; // TX power level (watts) captured at record time
  final String? appVersion; // App version captured at record time
  final bool uploaded; // Track upload status
  final Map<String, int>?
      placementCounts; // Per-IATA counts the server routed this upload into
  final int? tooFarRegion; // Pings dropped for being >50km outside every region

  /// Base domain of the dev server when this drive was recorded on it, or null
  /// for the live server (every session saved before the tag existed is a
  /// live one). A session only ever uploads to the server it names.
  final String? server;

  OfflineSession({
    required this.filename,
    required this.createdAt,
    required this.pingCount,
    required this.data,
    this.devicePublicKey,
    this.deviceName,
    this.contactUri,
    this.radioConfig,
    this.deviceModel,
    this.powerLevel,
    this.appVersion,
    this.uploaded = false,
    this.placementCounts,
    this.tooFarRegion,
    this.server,
  });

  /// Create from stored JSON
  factory OfflineSession.fromJson(Map<String, dynamic> json) {
    return OfflineSession(
      filename: json['filename'] as String,
      createdAt: DateTime.parse(json['createdAt'] as String),
      pingCount: json['pingCount'] as int,
      data: json['data'] as Map<String, dynamic>,
      devicePublicKey: json['devicePublicKey'] as String?,
      deviceName: json['deviceName'] as String?,
      contactUri: json['contactUri'] as String?,
      radioConfig: json['radioConfig'] as String?,
      deviceModel: json['deviceModel'] as String?,
      powerLevel: json['powerLevel'] == null
          ? null
          : readOutput(json['power_dbm'], json['powerLevel'] as num),
      appVersion: json['appVersion'] as String?,
      uploaded: json['uploaded'] as bool? ?? false,
      placementCounts: (json['placementCounts'] as Map?)
          ?.map((k, v) => MapEntry(k.toString(), (v as num).toInt())),
      tooFarRegion: json['tooFarRegion'] as int?,
      server: _serverTag(json['server']),
    );
  }

  static String? _serverTag(Object? raw) =>
      raw is String && raw.trim().isNotEmpty ? raw.trim().toLowerCase() : null;

  /// Convert to JSON for storage
  Map<String, dynamic> toJson() {
    return {
      'filename': filename,
      'createdAt': createdAt.toIso8601String(),
      'pingCount': pingCount,
      'data': data,
      'devicePublicKey': devicePublicKey,
      'deviceName': deviceName,
      'contactUri': contactUri,
      'radioConfig': radioConfig,
      'deviceModel': deviceModel,
      'powerLevel': powerLevel,
      if (powerLevel != null) 'power_dbm': outputDbm(powerLevel!),
      'appVersion': appVersion,
      'uploaded': uploaded,
      'placementCounts': placementCounts,
      'tooFarRegion': tooFarRegion,
      if (server != null) 'server': server,
    };
  }

  /// Create a copy with updated fields
  OfflineSession copyWith({
    bool? uploaded,
    Map<String, dynamic>? data,
    int? pingCount,
    Map<String, int>? placementCounts,
    int? tooFarRegion,
  }) {
    return OfflineSession(
      filename: filename,
      createdAt: createdAt,
      pingCount: pingCount ?? this.pingCount,
      data: data ?? this.data,
      devicePublicKey: devicePublicKey,
      deviceName: deviceName,
      contactUri: contactUri,
      radioConfig: radioConfig,
      deviceModel: deviceModel,
      powerLevel: powerLevel,
      appVersion: appVersion,
      uploaded: uploaded ?? this.uploaded,
      placementCounts: placementCounts ?? this.placementCounts,
      tooFarRegion: tooFarRegion ?? this.tooFarRegion,
      server: server,
    );
  }

  /// Display-friendly date
  String get displayDate {
    return '${createdAt.year}-${createdAt.month.toString().padLeft(2, '0')}-${createdAt.day.toString().padLeft(2, '0')} '
        '${createdAt.hour.toString().padLeft(2, '0')}:${createdAt.minute.toString().padLeft(2, '0')}';
  }
}

/// Service for managing offline wardriving sessions
/// Stores sessions locally using SharedPreferences
class OfflineSessionService {
  static const String _sessionsKey = 'offline_sessions';

  SharedPreferences? _prefs;
  List<OfflineSession> _sessions = [];

  /// Tracks the filename of the session currently being accumulated via periodic auto-save.
  /// When set, `updateCurrentSession()` updates this session in-place instead of creating a new one.
  String? _currentSessionFilename;

  /// Callback when sessions list changes
  void Function(List<OfflineSession> sessions)? onSessionsUpdated;

  /// Whether [session] was recorded on the server that is active now.
  static bool belongsToActiveServer(OfflineSession session) =>
      ServerConfig.ownsRecord(session.server);

  /// The stored sessions of the ACTIVE server. Sessions recorded on another
  /// server stay on disk untouched and are not listed, uploaded, deleted or
  /// cleared until that server is active again.
  List<OfflineSession> get sessions =>
      List.unmodifiable(_sessions.where(belongsToActiveServer));

  /// Get count of stored sessions (active server only)
  int get sessionCount => _sessions.where(belongsToActiveServer).length;

  /// The active server changed: drop the in-progress tracker (it names a
  /// session of the old server) and hand listeners the new server's list.
  void onServerChanged() {
    _currentSessionFilename = null;
    onSessionsUpdated?.call(sessions);
  }

  /// Initialize the service
  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    await _loadSessions();
    debugLog('[OFFLINE] Initialized with ${_sessions.length} stored sessions');
  }

  /// Load sessions from storage
  Future<void> _loadSessions() async {
    final sessionsJson = _prefs?.getStringList(_sessionsKey) ?? [];
    _sessions = sessionsJson
        .map((json) {
          try {
            return OfflineSession.fromJson(
                jsonDecode(json) as Map<String, dynamic>);
          } catch (e) {
            debugError('[OFFLINE] Failed to parse session: $e');
            return null;
          }
        })
        .whereType<OfflineSession>()
        .toList();

    // Sort by date, newest first
    _sessions.sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  /// Save sessions to storage
  Future<void> _saveSessions() async {
    final sessionsJson = _sessions.map((s) => jsonEncode(s.toJson())).toList();
    if (await _prefs?.setStringList(_sessionsKey, sessionsJson) == false) {
      throw StateError('Failed to store offline sessions');
    }
    onSessionsUpdated?.call(sessions);
  }

  /// Generate filename for new session
  String _generateFilename() {
    final now = DateTime.now();
    final dateStr =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';

    // Check if we already have sessions for today
    final names = _sessions.map((session) => session.filename).toSet();
    var candidate = '$dateStr.json';
    for (var suffix = 2; names.contains(candidate); suffix++) {
      candidate = '$dateStr-$suffix.json';
    }
    return candidate;
  }

  /// Save a new offline session
  ///
  /// @param pings List of ping data to save
  /// @param devicePublicKey Optional device public key for auth during upload
  /// @param deviceName Optional device name for display
  Future<void> saveSession(
    List<Map<String, dynamic>> pings, {
    String? devicePublicKey,
    String? deviceName,
    String? contactUri,
    String? radioConfig,
    String? deviceModel,
    double? powerLevel,
    String? appVersion,
  }) async {
    if (pings.isEmpty) {
      debugLog('[OFFLINE] No pings to save, skipping session creation');
      return;
    }

    final filename = _generateFilename();
    final now = DateTime.now();

    // Create session data with offline flag at root
    final sessionData = <String, dynamic>{
      'offline': true,
      'created_at': now.toIso8601String(),
      'ping_count': pings.length,
      'pings': pings,
      if (devicePublicKey != null) 'device_public_key': devicePublicKey,
      if (deviceName != null) 'device_name': deviceName,
      if (radioConfig != null) 'radio_config': radioConfig,
      if (deviceModel != null) 'device_model': deviceModel,
      if (powerLevel != null) 'power_level': powerLevel,
      if (powerLevel != null) 'power_dbm': outputDbm(powerLevel),
      if (appVersion != null) 'app_version': appVersion,
    };

    final session = OfflineSession(
      filename: filename,
      createdAt: now,
      pingCount: pings.length,
      data: sessionData,
      devicePublicKey: devicePublicKey,
      deviceName: deviceName,
      contactUri: contactUri,
      radioConfig: radioConfig,
      deviceModel: deviceModel,
      powerLevel: powerLevel,
      appVersion: appVersion,
      server: ServerConfig.recordTag,
    );

    _sessions.insert(0, session); // Add at beginning (newest first)
    await _saveSessions();

    debugLog(
        '[OFFLINE] Saved session: $filename with ${pings.length} pings (device: ${deviceName ?? "unknown"})');
  }

  /// Update the current in-progress session with the latest pings snapshot.
  /// If no current session exists, creates a new one and tracks it.
  /// This allows periodic saves to update the same file instead of creating duplicates.
  Future<void> updateCurrentSession(
    List<Map<String, dynamic>> pings, {
    String? devicePublicKey,
    String? deviceName,
    String? contactUri,
    String? radioConfig,
    String? deviceModel,
    double? powerLevel,
    String? appVersion,
  }) async {
    if (pings.isEmpty) {
      debugLog('[OFFLINE] No pings to auto-save, skipping');
      return;
    }

    // If we have a tracked session, update it in-place
    if (_currentSessionFilename != null) {
      final index = _indexOfOwned(_currentSessionFilename!);
      if (index != -1) {
        final existing = _sessions[index];
        final updatedData = Map<String, dynamic>.from(existing.data);
        updatedData['pings'] = pings;
        updatedData['ping_count'] = pings.length;
        final effectiveRadioConfig = radioConfig ?? existing.radioConfig;
        if (effectiveRadioConfig != null) {
          updatedData['radio_config'] = effectiveRadioConfig;
        }
        final effectiveDeviceModel = deviceModel ?? existing.deviceModel;
        if (effectiveDeviceModel != null) {
          updatedData['device_model'] = effectiveDeviceModel;
        }
        final effectivePowerLevel = powerLevel ?? existing.powerLevel;
        if (effectivePowerLevel != null) {
          updatedData['power_level'] = effectivePowerLevel;
          updatedData['power_dbm'] = outputDbm(effectivePowerLevel);
        }
        final effectiveAppVersion = appVersion ?? existing.appVersion;
        if (effectiveAppVersion != null) {
          updatedData['app_version'] = effectiveAppVersion;
        }

        _sessions[index] = OfflineSession(
          filename: existing.filename,
          createdAt: existing.createdAt,
          pingCount: pings.length,
          data: updatedData,
          devicePublicKey: devicePublicKey ?? existing.devicePublicKey,
          deviceName: deviceName ?? existing.deviceName,
          contactUri: contactUri ?? existing.contactUri,
          radioConfig: effectiveRadioConfig,
          deviceModel: effectiveDeviceModel,
          powerLevel: effectivePowerLevel,
          appVersion: effectiveAppVersion,
          server: existing.server,
        );
        await _saveSessions();
        debugLog(
            '[OFFLINE] Updated session: ${existing.filename} with ${pings.length} pings');
        return;
      }
      // Session was deleted externally — fall through to create new
      debugWarn(
          '[OFFLINE] Tracked session $_currentSessionFilename not found, creating new');
      _currentSessionFilename = null;
    }

    // No current session — create a new one and track it
    await saveSession(
      pings,
      devicePublicKey: devicePublicKey,
      deviceName: deviceName,
      contactUri: contactUri,
      radioConfig: radioConfig,
      deviceModel: deviceModel,
      powerLevel: powerLevel,
      appVersion: appVersion,
    );
    // saveSession inserts at index 0 (newest first)
    if (_sessions.isNotEmpty && belongsToActiveServer(_sessions.first)) {
      _currentSessionFilename = _sessions.first.filename;
      debugLog(
          '[OFFLINE] Tracking new auto-save session: $_currentSessionFilename');
    }
  }

  /// Clear the current session tracker so the next save creates a fresh session file.
  /// Called after final saves (mode switch, disconnect) to create a clean break.
  void finalizeCurrentSession() {
    if (_currentSessionFilename != null) {
      debugLog('[OFFLINE] Finalized session: $_currentSessionFilename');
      _currentSessionFilename = null;
    }
  }

  /// Mark a session as uploaded without deleting it. Optionally records the
  /// per-region placement summary + too-far count returned by the server.
  Future<void> markAsUploaded(
    String filename, {
    Map<String, int>? placementCounts,
    int? tooFarRegion,
  }) async {
    final index = _indexOfOwned(filename);
    if (index == -1) {
      debugLog('[OFFLINE] Session not found for marking uploaded: $filename');
      return;
    }

    _sessions[index] = _sessions[index].copyWith(
      uploaded: true,
      placementCounts: placementCounts,
      tooFarRegion: tooFarRegion,
    );
    await _saveSessions();
    debugLog('[OFFLINE] Marked session as uploaded: $filename');
  }

  /// Remove the first [processedCount] pings from a session.
  /// Called after partial upload so retries don't re-send already-processed data.
  /// Returns the number of remaining pings, or null if session not found.
  Future<int?> removeProcessedPings(String filename, int processedCount) async {
    final index = _indexOfOwned(filename);
    if (index == -1) {
      debugWarn('[OFFLINE] Session not found for ping removal: $filename');
      return null;
    }

    final session = _sessions[index];
    final pings = (session.data['pings'] as List<dynamic>?) ?? [];

    if (processedCount >= pings.length) {
      _sessions[index] = session.copyWith(uploaded: true);
      await _saveSessions();
      debugLog(
          '[OFFLINE] All pings processed, marking session complete: $filename');
      return 0;
    }

    final remaining = pings.sublist(processedCount);
    final updatedData = Map<String, dynamic>.from(session.data);
    updatedData['pings'] = remaining;
    updatedData['ping_count'] = remaining.length;

    _sessions[index] = session.copyWith(
      data: updatedData,
      pingCount: remaining.length,
    );
    await _saveSessions();
    debugLog(
        '[OFFLINE] Removed $processedCount processed pings from $filename, ${remaining.length} remain');
    return remaining.length;
  }

  /// Replace a session's whole ping list (not just a leading prefix) and
  /// persist immediately. Used to strip rows the upload auth cannot accept
  /// before any chunk is built, so the partial-upload cleanup that follows
  /// (which removes a prefix by uploaded count) counts against the rows
  /// that are actually sent.
  Future<void> replacePings(
      String filename, List<Map<String, dynamic>> pings) async {
    final index = _indexOfOwned(filename);
    if (index == -1) {
      debugWarn('[OFFLINE] Session not found for ping replacement: $filename');
      return;
    }

    final session = _sessions[index];
    final updatedData = Map<String, dynamic>.from(session.data);
    updatedData['pings'] = pings;
    updatedData['ping_count'] = pings.length;

    _sessions[index] = session.copyWith(
      data: updatedData,
      pingCount: pings.length,
    );
    await _saveSessions();
    debugLog('[OFFLINE] Replaced pings for $filename: ${pings.length} remain');
  }

  /// Index of the active server's session named [filename], or -1. A
  /// session of another server is never found, so nothing here can read,
  /// change or upload one.
  int _indexOfOwned(String filename) => _sessions
      .indexWhere((s) => s.filename == filename && belongsToActiveServer(s));

  /// Get a session by filename
  OfflineSession? getSession(String filename) {
    final index = _indexOfOwned(filename);
    return index == -1 ? null : _sessions[index];
  }

  /// Delete a session
  Future<void> deleteSession(String filename) async {
    _sessions
        .removeWhere((s) => s.filename == filename && belongsToActiveServer(s));
    await _saveSessions();
    debugLog('[OFFLINE] Deleted session: $filename');
  }

  /// Get session data for upload
  Map<String, dynamic>? getSessionData(String filename) {
    return getSession(filename)?.data;
  }

  /// Clear all sessions of the active server
  Future<void> clearAll() async {
    _sessions.removeWhere(belongsToActiveServer);
    await _saveSessions();
    debugLog('[OFFLINE] Cleared all sessions');
  }

  void dispose() {
    // Nothing to dispose
  }
}
