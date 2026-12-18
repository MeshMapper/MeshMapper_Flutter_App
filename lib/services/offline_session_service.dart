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

  /// Original destination field. Null means Live and the exact Dev domain
  /// means Dev. Keep any unrecognized value intact for local recovery.
  final Object? server;
  // Local handoff identity only. Never included in recording or API data.
  final String? transferId;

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
    this.transferId,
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
      server: json['server'],
      transferId: json['transferId'] as String?,
    );
  }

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
      if (transferId != null) 'transferId': transferId,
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
      transferId: transferId,
    );
  }

  /// pingCount is the stored row count for compatibility. Show the remaining
  /// work during a retry and the entire drive once the last batch succeeds.
  late final String recordSummary = _recordSummary();

  String _recordSummary() {
    final rows = (data['pings'] as List? ?? const []).whereType<Map>();
    var adverts = rows.where((row) => row['type'] == 'ADVERT').length;
    var coverage = rows.where(_isCoverage).length;
    if (uploaded) {
      coverage += (data['processed_coverage'] as int?) ?? 0;
      adverts += (data['processed_adverts'] as int?) ?? 0;
    }
    return [
      if (coverage > 0 || adverts == 0) '$coverage ping${coverage == 1 ? '' : 's'}',
      if (adverts > 0) '$adverts advert${adverts == 1 ? '' : 's'}',
    ].join(' • ');
  }

  static bool _isCoverage(Map row) =>
      !const {'SCOPES', 'ADVERT', 'DEFER'}.contains(row['type']);

  /// Display-friendly date
  String get displayDate {
    return '${createdAt.year}-${createdAt.month.toString().padLeft(2, '0')}-${createdAt.day.toString().padLeft(2, '0')} '
        '${createdAt.hour.toString().padLeft(2, '0')}:${createdAt.minute.toString().padLeft(2, '0')}';
  }
}

/// The drive was replaced or removed after the upload read it.
class OfflineSessionChanged implements Exception {
  const OfflineSessionChanged();
}

class OfflineSaveException implements Exception {
  const OfflineSaveException();
}

/// Service for managing offline wardriving sessions
/// Stores sessions locally using SharedPreferences
class OfflineSessionService {
  static const String _sessionsKey = 'offline_sessions';

  SharedPreferences? _prefs;
  // Only committed sessions are visible to callers. A failed final handoff
  // or upload acknowledgement has no other owner and stays here for retry.
  List<OfflineSession> _sessions = [];
  List<OfflineSession>? _pending;
  Future<void> _writes = Future.value();
  int _writesInFlight = 0;

  final _heldTransfers = <String>{};
  final _awaitingRecovery = <String>{};
  bool _hidden(OfflineSession row) =>
      _heldTransfers.contains(row.transferId) ||
      _awaitingRecovery.contains(row.transferId);

  /// A saved copy can be present on disk together with a terminal marker.
  /// Do not expose it while startup or a server change reads the journal.
  void transfersReconciled() {
    _awaitingRecovery.removeAll(_sessions
        .where(belongsToActiveServer)
        .map((row) => row.transferId)
        .whereType<String>());
    onSessionsUpdated?.call(sessions);
  }

  void holdTransfer(String id) => _heldTransfers.add(id);
  void releaseTransfer(String id) {
    _heldTransfers.remove(id);
    onSessionsUpdated?.call(sessions);
  }

  /// Idempotent cleanup after a stationary refusal. The transfer marker
  /// keeps these copies hidden through any failed preferences write.
  Future<void> discardTransfers(Set<String> ids) async {
    bool matching(OfflineSession row) =>
        belongsToActiveServer(row) && ids.contains(row.transferId);
    await _edit<void>((next) => next.removeWhere(matching));
  }

  bool get isSaving => _writesInFlight > 0;
  bool get hasPendingSave => _pending != null;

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
  List<OfflineSession> get sessions => List.unmodifiable(
      _sessions.where((s) => belongsToActiveServer(s) && !_hidden(s)));

  /// Get count of stored sessions (active server only)
  int get sessionCount => sessions.length;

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

    _awaitingRecovery
        .addAll(_sessions.map((s) => s.transferId).whereType<String>());
    // Sort by date, newest first
    _sessions.sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  // Serialize read-modify-write operations across timer, pause, disconnect
  // and upload. A later write must include any uncommitted final snapshot.
  Future<T> _edit<T>(
    T Function(List<OfflineSession>) change, {
    bool retainOnFailure = false,
    bool retryOnly = false,
    void Function(T result)? onCommit,
  }) {
    final revision = ServerConfig.revision.value;
    _writesInFlight++;
    final write = _writes.then((_) async {
      if (revision != ServerConfig.revision.value) {
        throw const OfflineSaveException();
      }
      final next = List.of(_pending ?? _sessions);
      final result = change(next);
      if (retryOnly && _pending == null) return result;
      try {
        final rows = next.map((s) => jsonEncode(s.toJson())).toList();
        if (await _prefs?.setStringList(_sessionsKey, rows) != true) {
          throw const OfflineSaveException();
        }
      } catch (e) {
        // SharedPreferences updates its cache before the platform answers.
        if (retainOnFailure) _pending = next;
        debugError('[OFFLINE] Failed to store sessions: ${e.runtimeType}');
        try {
          await _prefs?.reload();
        } catch (_) {
          // Keep serving our last committed snapshot until storage recovers.
        }
        throw const OfflineSaveException();
      }
      _pending = null;
      _sessions = next;
      onCommit?.call(result);
      onSessionsUpdated?.call(sessions);
      return result;
    });
    final settled = write.whenComplete(() => _writesInFlight--);
    _writes = settled.then<void>((_) {}, onError: (Object _) {});
    return settled;
  }

  Future<void> retryPendingSave() => _edit<void>((_) {}, retryOnly: true);

  /// Generate filename for new session
  String _generateFilename(List<OfflineSession> sessions) {
    final now = DateTime.now();
    final dateStr =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';

    // Check if we already have sessions for today
    final names = sessions.map((session) => session.filename).toSet();
    var candidate = '$dateStr.json';
    for (var suffix = 2; names.contains(candidate); suffix++) {
      candidate = '$dateStr-$suffix.json';
    }
    return candidate;
  }

  /// Store a separate drive, or update the one being recorded in place.
  Future<void> saveSession(
    List<Map<String, dynamic>> pings, {
    String? devicePublicKey,
    String? deviceName,
    String? contactUri,
    String? radioConfig,
    String? deviceModel,
    double? powerLevel,
    String? appVersion,
    String? transferId,
    DateTime? transferTime,
    bool retainOnFailure = false,
    bool trackCurrent = false,
  }) async {
    if (pings.isEmpty) return;
    final now = transferTime ?? DateTime.now();
    final server = ServerConfig.recordTag;
    final filename = await _edit<String>(
        (next) {
          if (transferId != null) {
            for (final existing in next) {
              if (existing.transferId == transferId &&
                  belongsToActiveServer(existing)) {
                return existing.filename;
              }
            }
          }
          final index = trackCurrent && _currentSessionFilename != null
              ? _indexOfOwned(next, _currentSessionFilename!)
              : -1;
          final previous = index < 0 ? null : next[index];
          final created = previous?.createdAt ?? now;
          final key = devicePublicKey ?? previous?.devicePublicKey;
          final name = deviceName ?? previous?.deviceName;
          final config = radioConfig ?? previous?.radioConfig;
          final model = deviceModel ?? previous?.deviceModel;
          final power = powerLevel ?? previous?.powerLevel;
          final version = appVersion ?? previous?.appVersion;
          final session = OfflineSession(
            filename: previous?.filename ?? _generateFilename(next),
            createdAt: created,
            pingCount: pings.length,
            data: {
              ...?previous?.data,
              'offline': true,
              'created_at': created.toIso8601String(),
              'ping_count': pings.length,
              'pings': pings,
              if (key != null) 'device_public_key': key,
              if (name != null) 'device_name': name,
              if (config != null) 'radio_config': config,
              if (model != null) 'device_model': model,
              if (power != null) 'power_level': power,
              if (power != null) 'power_dbm': outputDbm(power),
              if (version != null) 'app_version': version,
            },
            devicePublicKey: key,
            deviceName: name,
            contactUri: contactUri ?? previous?.contactUri,
            radioConfig: config,
            deviceModel: model,
            powerLevel: power,
            appVersion: version,
            server: server,
            transferId: transferId,
          );
          if (index < 0) {
            next.insert(0, session);
          } else {
            next[index] = session;
          }
          return session.filename;
        },
        retainOnFailure: retainOnFailure,
        onCommit: (name) {
          // Publish the tracker inside the same serialized operation. A queued
          // final save may run before the caller resumes after its await.
          if (trackCurrent && ServerConfig.ownsRecord(server)) {
            _currentSessionFilename = name;
          }
        });
    debugLog('[OFFLINE] Stored $filename with ${pings.length} records');
  }

  /// Periodic snapshots and the final save share a single filename.
  Future<void> updateCurrentSession(
    List<Map<String, dynamic>> pings, {
    String? devicePublicKey,
    String? deviceName,
    String? contactUri,
    String? radioConfig,
    String? deviceModel,
    double? powerLevel,
    String? appVersion,
    bool retainOnFailure = false,
  }) =>
      saveSession(
        pings,
        devicePublicKey: devicePublicKey,
        deviceName: deviceName,
        contactUri: contactUri,
        radioConfig: radioConfig,
        deviceModel: deviceModel,
        powerLevel: powerLevel,
        appVersion: appVersion,
        trackCurrent: true,
        retainOnFailure: retainOnFailure,
      );

  /// Clear the current session tracker so the next save creates a fresh session file.
  /// Called after final saves (mode switch, disconnect) to create a clean break.
  void finalizeCurrentSession() {
    if (_currentSessionFilename != null) {
      debugLog('[OFFLINE] Finalized session: $_currentSessionFilename');
      _currentSessionFilename = null;
    }
  }

  bool isRecording(String filename) => _currentSessionFilename == filename;

  /// A periodic snapshot remains owned by the recorder through its final
  /// write. A failed handoff is eligible only after Retry save succeeds.
  OfflineSession? sessionForUpload(String filename) {
    if (hasPendingSave || isRecording(filename)) return null;
    final session = getSession(filename);
    return session == null || session.uploaded ? null : session;
  }

  /// Commit the placement totals and acknowledgement together. If storage
  /// fails, retry the acknowledgement before allowing another network upload.
  Future<void> markAsUploaded(
    String filename, {
    OfflineSession? expected,
    Map<String, int>? placementCounts,
    int? tooFarRegion,
  }) => _edit<void>((next) {
    final index = _indexOfOwned(next, filename, expected: expected);
    if (index == -1) return;
    next[index] = next[index].copyWith(
      uploaded: true,
      placementCounts: placementCounts,
      tooFarRegion: tooFarRegion,
    );
  }, retainOnFailure: true);

  Future<int?> removeProcessedPings(
    String filename,
    int processedCount, {
    OfflineSession? expected,
    Map<String, int>? placementCounts,
    int? tooFarRegion,
  }) => _edit<int?>((next) {
    final index = _indexOfOwned(next, filename, expected: expected);
    if (index == -1) return null;
    final session = next[index];
    final pings = session.data['pings'] as List? ?? const [];
    final completed = session.copyWith(
      placementCounts: placementCounts,
      tooFarRegion: tooFarRegion,
    );
    if (processedCount >= pings.length) {
      next[index] = completed.copyWith(uploaded: true);
      return 0;
    }
    final processed = pings.take(processedCount).whereType<Map>();
    final remaining = pings.sublist(processedCount);
    next[index] = completed.copyWith(
      data: {
        ...session.data,
        'pings': remaining,
        'ping_count': remaining.length,
        'processed_coverage': (session.data['processed_coverage'] ?? 0) +
            processed.where(OfflineSession._isCoverage).length,
        'processed_adverts': (session.data['processed_adverts'] ?? 0) +
            processed.where((row) => row['type'] == 'ADVERT').length,
      },
      pingCount: remaining.length,
    );
    return remaining.length;
  }, retainOnFailure: true);

  /// Persist the actual upload order before acknowledging any prefix.
  Future<OfflineSession?> replacePings(
    String filename,
    List<Map<String, dynamic>> pings, {
    OfflineSession? expected,
  }) => _edit<OfflineSession?>((next) {
    final index = _indexOfOwned(next, filename, expected: expected);
    if (index == -1) return null;
    final session = next[index];
    next[index] = session.copyWith(
      data: {...session.data, 'pings': pings, 'ping_count': pings.length},
      pingCount: pings.length,
    );
    return next[index];
  });

  int _indexOfOwned(List<OfflineSession> sessions, String filename,
      {OfflineSession? expected}) {
    final index = sessions.indexWhere((s) =>
        s.filename == filename && belongsToActiveServer(s) && !_hidden(s));
    // Each edit publishes a new immutable session object. Check inside the
    // serialized edit so a queued write cannot reuse a stale filename.
    if (expected != null &&
        (index < 0 || isRecording(filename) ||
            !identical(sessions[index], expected))) {
      throw const OfflineSessionChanged();
    }
    return index;
  }

  OfflineSession? getSession(String filename) {
    final index = _indexOfOwned(_sessions, filename);
    return index == -1 ? null : _sessions[index];
  }

  Future<void> deleteSession(String filename, {OfflineSession? expected}) =>
      _edit<void>((next) {
        final index = _indexOfOwned(next, filename, expected: expected);
        if (index >= 0) next.removeAt(index);
      });

  /// Get session data for upload
  Map<String, dynamic>? getSessionData(String filename) {
    return getSession(filename)?.data;
  }

  /// Clear all sessions of the active server
  Future<void> clearAll() => _edit<void>((next) {
        next.removeWhere((s) => belongsToActiveServer(s) && !_hidden(s));
      });

  void dispose() {
    // Nothing to dispose
  }
}
