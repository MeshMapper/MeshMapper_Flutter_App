import 'dart:convert';

import 'package:hive/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/debug_logger_io.dart';
import '../utils/constants.dart';
import '../utils/reporting_watts.dart';
import 'server_config.dart';
import 'app_auth/grant_coordinator.dart';
import 'app_auth/models.dart';
import 'app_auth/native_keys.dart';
import 'app_auth/recording_manifest.dart';
import 'app_auth/recording_journal.dart';

dynamic _freeze(dynamic value) {
  if (value is Map) {
    return Map<String, dynamic>.unmodifiable(
        {for (final key in value.keys) key as String: _freeze(value[key])});
  }
  if (value is List) return List.unmodifiable(value.map(_freeze));
  return value;
}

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
  final String? transferOwner;
  final RecordingFields? source;
  final RecordingFields delivery;
  final bool migrated;
  final bool bindingSaved;
  final bool localOnly;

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
    this.transferOwner,
    this.source,
    this.delivery = const {},
    this.migrated = false,
    this.bindingSaved = false,
    this.localOnly = false,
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
      transferOwner: json['transferOwner'] as String?,
      source: _freeze(json['recordingV1']),
      delivery: _freeze(json['deliveryV1'] ?? {}),
      migrated: json['migratedV1'] == true,
      bindingSaved: json['bindingSaved'] == true,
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
      if (transferOwner != null) 'transferOwner': transferOwner,
      if (source != null) 'recordingV1': source,
      if (delivery.isNotEmpty) 'deliveryV1': delivery,
      if (migrated) 'migratedV1': true,
      if (bindingSaved) 'bindingSaved': true,
    };
  }

  /// Create a copy with updated fields
  OfflineSession copyWith({
    bool? uploaded,
    bool? migrated,
    String? transferOwner,
    bool? localOnly,
    RecordingFields? source,
    RecordingFields? delivery,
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
      transferOwner: transferOwner ?? this.transferOwner,
      migrated: migrated ?? this.migrated,
      bindingSaved: bindingSaved || delivery?['binding'] != null,
      localOnly: localOnly ?? this.localOnly,
      source: source == null ? this.source : _freeze(source),
      delivery: delivery == null ? this.delivery : _freeze(delivery),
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
      if (coverage > 0 || adverts == 0)
        '$coverage ping${coverage == 1 ? '' : 's'}',
      if (adverts > 0) '$adverts advert${adverts == 1 ? '' : 's'}',
    ].join(' • ');
  }

  static bool _isCoverage(Map row) =>
      !const {'SCOPES', 'ADVERT', 'DEFER'}.contains(row['type']);

  /// Display-friendly date
  String get displayDate {
    final local = createdAt.toLocal();
    return '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')} '
        '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  }
}

/// The drive was replaced or removed after the upload read it.
class OfflineSessionChanged implements Exception {
  const OfflineSessionChanged();
}

class OfflineSaveException implements Exception {
  const OfflineSaveException({this.retained = false});
  final bool retained;
}

/// Service for managing offline wardriving sessions
/// Mobile uses a flushed recording journal. The browser retains preferences.
class OfflineSessionService {
  OfflineSessionService()
      : _auth = null,
        _keys = const NativeKeys();
  OfflineSessionService.mobile(GrantCoordinator? Function() auth,
      {NativeKeys keys = const NativeKeys(), RecordingJournal? journal})
      : _journal = journal,
        _auth = auth,
        _keys = keys;

  final GrantCoordinator? Function()? _auth;
  final NativeKeys _keys;
  RecordingJournal? _journal;
  bool get signed => _auth != null;
  static const _format = '{"offline_format":1}';
  final _opaque = <String>[];
  final _original = Expando<String>();
  bool _ready = false;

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
  /// keeps these copies hidden through any failed recording write.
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
    try {
      if (signed) _journal ??= await RecordingJournal.open();
      await _loadSessions();
    } catch (_) {
      throw const OfflineSaveException();
    }
    debugLog('[OFFLINE] Initialized with ${_sessions.length} stored sessions');
  }

  // The format fence and every migrated ID commit in the same write.
  // Rows arriving later without proofs are never granted legacy eligibility.
  Future<void> _loadSessions() async {
    final committed = await _journal?.read();
    if (committed == null) _prefs = await SharedPreferences.getInstance();
    final stored = committed ?? _prefs!.getStringList(_sessionsKey) ?? [];
    final upgrade = signed &&
        committed == null &&
        !stored.any((row) {
          try {
            // Even duplicate or escaped marker names must fence migration.
            // The strict decoder below still preserves ambiguous entries.
            final decoded = jsonDecode(row);
            return decoded is Map && decoded.containsKey('offline_format');
          } catch (_) {
            return row.contains('"offline_format"');
          }
        });
    if (signed && committed == null) {
      _journal!.migratedPreferencesDigest =
          stored.isEmpty ? null : authDigest(utf8.encode(jsonEncode(stored)));
      _journal!.legacyTransfers.clear();
      if (upgrade) await _rememberTransfers();
    }
    final next = <OfflineSession>[];
    _opaque.clear();
    for (final text in stored) {
      if (signed && text == _format) continue;
      try {
        final json = authJsonObject(text).cast<String, dynamic>();
        if (json.containsKey('offline_format')) {
          _opaque.add(text);
          continue;
        }
        var session = OfflineSession.fromJson(json);
        if (!ServerEnvironment.values
            .any((s) => s.recordTag == session.server)) {
          _opaque.add(text);
          continue;
        }
        var original = text;
        if (signed) {
          final data = session.data;
          if (data['pings'] is! List ||
              !((data['pings'] as List).every((p) => p is Map))) {
            throw const FormatException();
          }
          // Some older releases stored radio metadata only in the payload.
          session = OfflineSession.fromJson({
            ...json,
            for (final pair in const {
              'devicePublicKey': 'device_public_key',
              'deviceName': 'device_name',
              'radioConfig': 'radio_config',
              'deviceModel': 'device_model',
              'appVersion': 'app_version',
              'powerLevel': 'power_level',
              'power_dbm': 'power_dbm'
            }.entries)
              if (json[pair.key] == null && data[pair.value] != null)
                pair.key: data[pair.value]
          }).copyWith(data: _freeze(data));
          if (upgrade && !session.uploaded && _released(json, data)) {
            try {
              session = session.copyWith(
                  source: RecordingManifest.migrate(session), migrated: true);
              original = jsonEncode({
                ...json,
                'createdAt': session.createdAt.toUtc().toIso8601String(),
                'recordingV1': session.source,
                'migratedV1': true
              });
            } catch (_) {
              // An ambiguous legacy source remains available for data export.
            }
          }
          if (session.source == null ||
              session.source?['alias'] == null &&
                  session.source?['stage'] != 'sealed') {
            session = session.copyWith(localOnly: true);
          }
        }
        _original[session] = original;
        next.add(session);
      } catch (_) {
        _opaque.add(text);
        debugError('[OFFLINE] Kept an unreadable recording for local recovery');
      }
    }
    if (signed && committed == null) {
      await _persist(next);
    }
    // The original list may have changed while flushing, or before recovery
    // of a split commit. Retire only the exact input to this migration.
    final migrated = _journal?.migratedPreferencesDigest;
    if (migrated != null) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        final current = prefs.getStringList(_sessionsKey);
        if (current != null &&
            authDigest(utf8.encode(jsonEncode(current))) == migrated) {
          await prefs.setStringList(_sessionsKey, [_format]);
        }
      } catch (_) {
        // Both journal copies verified. Cleanup can wait for another boot.
      }
    }
    _ready = true;
    _sessions = next..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    _awaitingRecovery
        .addAll(_sessions.map((s) => s.transferId).whereType<String>());
  }

  /// Capture eligibility in the same commit as the migration fence. An
  /// interrupted transfer can predate its first destination write. Only
  /// the exact old marker and owner may later claim this exception.
  Future<void> _rememberTransfers() async {
    const name = 'drive_transfers_v1';
    if (!await Hive.boxExists(name)) return;
    final box = await Hive.openBox<String>(name, crashRecovery: false);
    final openings = await Hive.boxExists('drive_openings_v1')
        ? await Hive.openBox<String>('drive_openings_v1', crashRecovery: false)
        : null;
    const fields = {
      'id',
      'server',
      'session',
      'created',
      'source',
      'rows',
      'metadata'
    };
    for (final owner in box.keys.whereType<String>()) {
      if (owner.startsWith('discard:') ||
          box.containsKey('discard:$owner') ||
          openings?.containsKey(owner) == true) {
        continue;
      }
      final raw = box.get(owner)!;
      try {
        final marker = authJsonObject(raw);
        if (marker.length != fields.length ||
            !fields.containsAll(marker.keys)) {
          continue;
        }
        authDecodeBase64Url(marker['id'] as String, length: 16);
        _journal!.legacyTransfers.add(authDigest(utf8.encode('$owner\n$raw')));
      } catch (_) {
        // Never infer eligibility from an incomplete or newer marker.
      }
    }
  }

  static bool _released(RecordingFields row, RecordingFields data) {
    const top = {
      'filename',
      'createdAt',
      'pingCount',
      'data',
      'devicePublicKey',
      'deviceName',
      'contactUri',
      'radioConfig',
      'deviceModel',
      'powerLevel',
      'power_dbm',
      'appVersion',
      'uploaded',
      'placementCounts',
      'tooFarRegion',
      'server',
      'transferId'
    };
    const payload = {
      'offline',
      'created_at',
      'ping_count',
      'pings',
      'device_public_key',
      'device_name',
      'radio_config',
      'device_model',
      'power_level',
      'power_dbm',
      'app_version',
      'processed_coverage',
      'processed_adverts'
    };
    return top.containsAll(row.keys) &&
        payload.containsAll(data.keys) &&
        (data['ping_count'] == null ||
            data['ping_count'] == row['pingCount']) &&
        (row['devicePublicKey'] == null ||
            data['device_public_key'] == null ||
            (row['devicePublicKey'] as String).toUpperCase() ==
                (data['device_public_key'] as String).toUpperCase()) &&
        (row['appVersion'] == null ||
            data['app_version'] == null ||
            row['appVersion'] == data['app_version']);
  }

  Future<void> _persist(List<OfflineSession> next) async {
    final rows = [
      if (signed) _format,
      for (final session in next)
        _original[session] ?? jsonEncode(session.toJson()),
      ..._opaque,
    ];
    if (signed) {
      try {
        await _journal!.write(rows);
        return;
      } catch (_) {
        throw const OfflineSaveException();
      }
    }
    try {
      if (await _prefs?.setStringList(_sessionsKey, rows) != true) {
        throw const OfflineSaveException();
      }
    } catch (_) {
      // The preferences cache changes before platform acknowledgement.
      try {
        await _prefs?.reload();
      } catch (_) {}
      throw const OfflineSaveException();
    }
  }

  // Serialize read-modify-write operations across timer, pause, disconnect
  // and upload. A later write must include any uncommitted final snapshot.
  Future<T> _edit<T>(
    T Function(List<OfflineSession>) change, {
    bool retainOnFailure = false,
    bool retryOnly = false,
    void Function(T result)? onCommit,
    Future<void> Function(List<OfflineSession>, T)? prepare,
  }) {
    final revision = ServerConfig.revision.value;
    _writesInFlight++;
    final write = _writes.then((_) async {
      if (!_ready || revision != ServerConfig.revision.value) {
        throw const OfflineSaveException();
      }
      final next = List.of(_pending ?? _sessions);
      final result = change(next);
      if (retryOnly && _pending == null) return result;
      try {
        if (prepare != null) await prepare(next, result);
        if (revision != ServerConfig.revision.value) {
          throw const OfflineSaveException();
        }
        await _persist(next);
      } catch (_) {
        if (retainOnFailure) _pending = next;
        throw OfflineSaveException(retained: retainOnFailure);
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

  Future<void> prepareLive(
      RecordingFields metadata,
      DateTime started,
      RecordingFields? prior,
      Future<void> Function(RecordingFields) save) async {
    final source = prior ?? RecordingManifest.reserve(_auth!());
    if (prior == null) await save(source);
    final scratch = OfflineSession(
        filename: '',
        createdAt: started,
        pingCount: 0,
        data: const {},
        devicePublicKey: metadata['devicePublicKey'],
        deviceName: metadata['deviceName'],
        radioConfig: metadata['radioConfig'],
        deviceModel: metadata['deviceModel'],
        powerLevel: metadata['powerLevel'],
        appVersion: metadata['appVersion'],
        server: ServerConfig.recordTag,
        source: source);
    await RecordingManifest.checkpoint(scratch, _keys, save, finalize: false);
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
    String? transferOwner,
    String? verifiedMarker,
    RecordingFields? reservation,
    bool finalize = true,
    DateTime? transferTime,
    bool retainOnFailure = false,
    bool trackCurrent = false,
  }) async {
    if (pings.isEmpty) return;
    final instant = transferTime ?? DateTime.now();
    final now = signed ? instant.toUtc() : instant;
    final server = ServerConfig.recordTag;
    final reserved = !signed
        ? null
        : reservation ??
            (transferId == null
                ? RecordingManifest.reserve(_auth!())
                : const <String, dynamic>{'stage': 'unavailable'});
    final rows = signed ? _freeze(pings) as List : pings;
    final filename = await _edit<String>(
        (next) {
          var oldTransfer = false;
          if (transferId != null) {
            for (final existing in next) {
              if (existing.transferId == transferId &&
                  belongsToActiveServer(existing)) {
                if (existing.transferOwner != null &&
                        existing.transferOwner != transferOwner ||
                    existing.devicePublicKey?.toUpperCase() !=
                        devicePublicKey?.toUpperCase() ||
                    jsonEncode(existing.data['pings']) != jsonEncode(rows)) {
                  throw const OfflineSaveException();
                }
                if (existing.transferOwner == null && transferOwner != null) {
                  final claimed =
                      existing.copyWith(transferOwner: transferOwner);
                  final raw = _original[existing];
                  if (raw != null) {
                    _original[claimed] = jsonEncode({
                      ...authJsonObject(raw),
                      'transferOwner': transferOwner
                    });
                  }
                  next[next.indexOf(existing)] = claimed;
                }
                return existing.filename;
              }
            }
            oldTransfer = signed &&
                reservation == null &&
                verifiedMarker != null &&
                _journal!.legacyTransfers.contains(verifiedMarker);
            if (signed && reservation == null && !oldTransfer) {
              // Keep the source and marker for inspection. No missing
              // signature can be reclassified as a released transfer.
              throw const OfflineSaveException();
            }
          }
          final index = trackCurrent && _currentSessionFilename != null
              ? _indexOfOwned(next, _currentSessionFilename!)
              : -1;
          final previous = index < 0 ? null : next[index];
          if (signed && previous != null) {
            if (previous.source == null ||
                previous.pingCount > rows.length ||
                jsonEncode(previous.data['pings']) !=
                    jsonEncode(rows.take(previous.pingCount).toList()) ||
                previous.source!['stage'] == 'sealed' ||
                previous.source!['stage'] == 'final' && !finalize ||
                previous.devicePublicKey != devicePublicKey) {
              throw const OfflineSaveException();
            }
            next[index] = previous.copyWith(
                pingCount: rows.length,
                data: _freeze({
                  ...previous.data,
                  'pings': rows,
                  'ping_count': rows.length
                }));
            return previous.filename;
          }
          final created = previous?.createdAt ?? now;
          final key = devicePublicKey ?? previous?.devicePublicKey;
          final name = deviceName ?? previous?.deviceName;
          final config = radioConfig ?? previous?.radioConfig;
          final model = deviceModel ?? previous?.deviceModel;
          final power = powerLevel ?? previous?.powerLevel;
          final version = appVersion ??
              previous?.appVersion ??
              (signed && !oldTransfer ? AppConstants.appVersion : null);
          var session = OfflineSession(
            filename: previous?.filename ?? _generateFilename(next),
            createdAt: created,
            pingCount: pings.length,
            data: {
              ...?previous?.data,
              'offline': true,
              'created_at': created.toIso8601String(),
              'ping_count': pings.length,
              'pings': rows,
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
            transferOwner: transferOwner,
            source: reserved,
          );
          if (oldTransfer) {
            session = session.copyWith(
                source: RecordingManifest.migrate(session),
                data: _freeze(session.data),
                migrated: true);
          }
          if (index < 0) {
            next.insert(0, session);
          } else {
            next[index] = session;
          }
          return session.filename;
        },
        prepare: !signed
            ? null
            : (next, name) async {
                // Consume the exception in the same snapshot as the first
                // manual copy. Later retries match that copy by transfer ID.
                if (verifiedMarker != null) {
                  _journal!.legacyTransfers.remove(verifiedMarker);
                }
                final index = next.indexWhere((s) =>
                    s.filename == name &&
                    belongsToActiveServer(s) &&
                    s.transferId == transferId);
                if (transferId != null &&
                    (next[index].source == null ||
                        next[index].source?['stage'] == 'sealed')) {
                  return;
                }
                next[index] =
                    next[index].copyWith(data: _freeze(next[index].data));
                if (trackCurrent) _currentSessionFilename = name;
                await _persist(next);
                await _checkpoint(next, index, finalize);
              },
        retainOnFailure: retainOnFailure || signed,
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
    bool finalize = false,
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
        finalize: finalize,
        retainOnFailure: retainOnFailure,
      );

  Future<void> _checkpoint(
      List<OfflineSession> next, int index, bool finalize) async {
    try {
      await RecordingManifest.checkpoint(next[index], _keys, (source) async {
        next[index] = next[index].copyWith(source: source, localOnly: false);
        await _persist(next);
      }, finalize: finalize);
    } on OfflineSaveException {
      rethrow;
    } catch (_) {
      // Retain the exact interrupted checkpoint. A later explicit Upload
      // can finish it if the original alias is still available.
      next[index] = next[index].copyWith(localOnly: true);
    }
  }

  Future<OfflineSession> finishRecording(OfflineSession expected) async {
    if (expected.source == null || expected.source!['stage'] == 'sealed') {
      return expected;
    }
    late OfflineSession finished;
    await _edit<int>(
        (next) => _indexOfOwned(next, expected.filename, expected: expected),
        prepare: (next, i) async {
      await _checkpoint(next, i, true);
      finished = next[i];
    }, retainOnFailure: true);
    return finished;
  }

  Future<OfflineSession> checkpointDelivery(
          OfflineSession expected, RecordingFields delivery,
          {bool complete = false, Map<String, int>? placements, int? tooFar}) =>
      _edit<OfflineSession>((next) {
        final index =
            _indexOfOwned(next, expected.filename, expected: expected);
        if (expected.uploaded || expected.source?['stage'] != 'sealed') {
          throw const OfflineSessionChanged();
        }
        return next[index] = expected.copyWith(
            delivery: delivery,
            uploaded: complete,
            placementCounts: placements,
            tooFarRegion: tooFar);
      }, retainOnFailure: true);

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
  }) =>
      _edit<void>((next) {
        if (signed) throw const OfflineSessionChanged();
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
  }) =>
      _edit<int?>((next) {
        if (signed) throw const OfflineSessionChanged();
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
  }) =>
      _edit<OfflineSession?>((next) {
        if (signed) throw const OfflineSessionChanged();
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
        (index < 0 ||
            isRecording(filename) ||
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
