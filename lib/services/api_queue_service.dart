import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import '../models/api_queue_item.dart';
import '../utils/debug_logger_io.dart';
import '../utils/public_key.dart';
import 'api_service.dart';
import 'app_auth/ended_batches.dart';
import 'app_auth/live_queue_transfers.dart';
import 'app_auth/live_batch_journal.dart';
import 'offline_session_service.dart';
import 'custom_api_service.dart';
import 'network_state_service.dart';

/// Extracts the public key a DISC item reports, or null when the item is
/// not a successful DISC (a failed discovery's heardRepeats is `'None'`, and
/// nothing else carries this shape). Used to line a SCOPES item up with the
/// DISC that must precede it.
String? _discKeyOf(ApiQueueItem item) {
  if (item.type != 'DISC' || item.heardRepeats == 'None') return null;
  // "repeaterId:nodeType:localSnr:localRssi:remoteSnr:pubkeyFull"
  final parts = item.heardRepeats.split(':');
  if (parts.length < 6 || parts[5].isEmpty) return null;
  return parts[5].toUpperCase();
}

/// Selects which eligible items belong in the next batch, holding a SCOPES
/// item back until its DISC has either already left in an earlier batch (no
/// longer anywhere in the queue) or rides along in this same batch.
///
/// The server records every DISC-heard key of a batch before it checks any
/// SCOPES in it, but refuses a SCOPES whose DISC only arrives LATER, so a
/// SCOPES item must never be uploaded ahead of the DISC it depends on.
///
/// [eligible] is every item ready for this batch, in the existing order
/// (retry eligibility, Hive before memory). [allQueued] is every item
/// currently held, Hive and memory alike, regardless of retry eligibility:
/// a DISC sitting in retry backoff still counts as "not yet delivered", so
/// its SCOPES must wait for it even though the DISC itself is not eligible
/// for this batch.
///
/// Non-SCOPES items are selected first, up to [batchSize], so a run of
/// blocked SCOPES at the head of the queue can never crowd out the DISC
/// items behind them; a held-back SCOPES never occupies a slot.
List<ApiQueueItem> selectBatchWithScopesDependency({
  required List<ApiQueueItem> eligible,
  required List<ApiQueueItem> allQueued,
  required int batchSize,
}) {
  final discKeysAnywhere = <String>{};
  for (final item in allQueued) {
    final key = _discKeyOf(item);
    if (key != null) discKeysAnywhere.add(key);
  }

  final nonScopes = <ApiQueueItem>[];
  final scopesCandidates = <ApiQueueItem>[];
  for (final item in eligible) {
    if (item.type == 'SCOPES') {
      scopesCandidates.add(item);
    } else {
      nonScopes.add(item);
    }
  }

  final selected = nonScopes.take(batchSize).toList();

  final selectedDiscKeys = <String>{};
  for (final item in selected) {
    final key = _discKeyOf(item);
    if (key != null) selectedDiscKeys.add(key);
  }

  var remaining = batchSize - selected.length;
  if (remaining > 0) {
    for (final scopeItem in scopesCandidates) {
      if (remaining <= 0) break;
      final key = scopeItem.heardRepeats.toUpperCase();
      final discAlreadyDelivered = !discKeysAnywhere.contains(key);
      if (selectedDiscKeys.contains(key) || discAlreadyDelivered) {
        selected.add(scopeItem);
        remaining--;
      }
    }
  }

  return selected;
}

/// Stable-partitions API JSON rows so every SCOPES row comes after every
/// other row, preserving relative order within each group. The server
/// records a batch or offline chunk's DISC-heard keys before it checks any
/// SCOPES in it, but refuses a SCOPES whose DISC only arrives in a LATER
/// batch or chunk, so every export and every chunk boundary must keep DISC
/// (and everything else) ahead of SCOPES, whatever order the rows were
/// recorded or stored in.
List<Map<String, dynamic>> orderDiscBeforeScopes(
    List<Map<String, dynamic>> rows) {
  final others = rows.where((r) => r['type'] != 'SCOPES').toList();
  final scopes = rows.where((r) => r['type'] == 'SCOPES').toList();
  return [...others, ...scopes];
}

/// The two altitude references the app ever labels.
const Set<String> kAltitudeReferences = {'msl', 'ellipsoid'};

/// One short phrase per upload saying how many rows carried a labelled
/// altitude, by type, for the Android 14 device check. Batch level only,
/// never per fix. Example: `altitude_ref 3/5 (TX 2/3, RX 1/2)`.
String altitudeLabelSummary(List<Map<String, dynamic>> entries) {
  final byType = <String, (int labelled, int total)>{};
  var labelled = 0;
  var total = 0;
  for (final e in entries) {
    final type = e['type']?.toString() ?? '?';
    if (type == 'DEFER' || type == 'SCOPES' || type == 'ADVERT') continue;
    final has = kAltitudeReferences.contains(e['altitude_ref']);
    total++;
    if (has) labelled++;
    final prev = byType[type] ?? (0, 0);
    byType[type] = (prev.$1 + (has ? 1 : 0), prev.$2 + 1);
  }
  if (total == 0) return 'altitude_ref 0/0';
  final parts = byType.entries
      .map((kv) => '${kv.key} ${kv.value.$1}/${kv.value.$2}')
      .join(', ');
  return 'altitude_ref $labelled/$total ($parts)';
}

/// Removes `altitude`, `altitude_ref` and `altitude_acc` from every row whose
/// reference is not one of [kAltitudeReferences]. An altitude never leaves
/// the phone without a proved reference, and a row saved by an older build
/// (an offline session from before the reference existed) was serialized
/// before that rule, so it is cleaned here, at the doors it leaves through.
/// No reference is ever guessed. Row order and count are unchanged.
List<Map<String, dynamic>> withoutUnlabelledAltitude(
    List<Map<String, dynamic>> rows) {
  return rows.map((r) {
    final ref = r['altitude_ref'];
    if (ref is String && kAltitudeReferences.contains(ref)) return r;
    if (!r.containsKey('altitude') &&
        !r.containsKey('altitude_ref') &&
        !r.containsKey('altitude_acc')) {
      return r;
    }
    return Map<String, dynamic>.from(r)
      ..remove('altitude')
      ..remove('altitude_ref')
      ..remove('altitude_acc');
  }).toList();
}

/// Removes every SCOPES row from a list of API JSON rows, preserving the
/// order of everything else. Used before an offline upload when the auth
/// answer did not offer scope discovery: the server would refuse every one
/// of them, so they are stripped before the partial-upload cleanup counts
/// rows by how many were actually uploaded.
List<Map<String, dynamic>> withoutScopesItems(List<Map<String, dynamic>> rows) {
  return rows.where((r) => r['type'] != 'SCOPES').toList();
}

/// Raw packets are private to the MeshMapper upload.
List<Map<String, dynamic>> withoutAdvertItems(List<Map<String, dynamic>> rows) {
  return rows.where((r) => r['type'] != 'ADVERT').toList();
}

/// Result of [runOfflineChunkedUpload].
class OfflineChunkedUploadResult {
  /// Stored order for prefix cleanup, including any deferred adverts.
  final List<Map<String, dynamic>> orderedRows;

  /// How many of [orderedRows], counting from the start, were successfully
  /// uploaded before the first chunk that was not.
  final int uploadedCount;

  /// How many SCOPES rows were stripped because the upload auth did not
  /// offer scope discovery (0 when it did).
  final int removedScopesCount;

  const OfflineChunkedUploadResult({
    required this.orderedRows,
    required this.uploadedCount,
    required this.removedScopesCount,
  });
}

/// Orchestrates an offline session's chunked upload, kept free of network
/// and storage specifics so it is testable without an `AppStateProvider`.
///
/// Strips every SCOPES row when [scopeDiscoveryOffered] is false, then moves
/// every remaining SCOPES row after every other row (DISC before SCOPES, a
/// stable partition, [orderDiscBeforeScopes]). When [rows] held ANY SCOPES
/// row, the resulting order is handed to [persistRows] BEFORE the first
/// chunk is built: the caller's partial-upload cleanup later removes a
/// PREFIX of the stored rows by uploaded count, and that prefix only lines
/// up with what was actually sent when the stored file holds the same order
/// that was chunked.
///
/// [uploadChunk] is called once per fixed-size chunk, in order, with the
/// chunk's rows, its 1-based number and the total chunk count; it must
/// perform whatever retry the caller wants and return true only on an
/// eventual success. The loop stops at the first chunk that returns false,
/// so every row from that chunk on is left un-uploaded.
///
/// This function, not [uploadChunk], decides what reaches the custom API:
/// [forwardChunk] gets each uploaded chunk without adverts, skipping empty
/// results. A chunk that failed and every
/// chunk after it are never forwarded, and no chunk is forwarded twice.
///
/// Keep unsupported adverts after the sendable prefix. The caller removes
/// only the successfully uploaded prefix, leaving even advert-only sessions
/// available for a later retry.
///
/// Every row also loses a bare altitude first (`withoutUnlabelledAltitude`),
/// so a session saved by an older build never uploads or forwards an
/// altitude without its reference.
Future<OfflineChunkedUploadResult> runOfflineChunkedUpload(
  List<Map<String, dynamic>> rows, {
  required bool scopeDiscoveryOffered,
  bool advertCollectionOffered = false,
  required int batchSize,
  required Future<void> Function(List<Map<String, dynamic>> orderedRows)
      persistRows,
  required Future<bool> Function(
    List<Map<String, dynamic>> chunk,
    int chunkNumber,
    int totalChunks,
  ) uploadChunk,
  required void Function(List<Map<String, dynamic>> chunk, int chunkNumber)
      forwardChunk,
}) async {
  final cleaned = withoutUnlabelledAltitude(rows);
  final scopesStripped =
      scopeDiscoveryOffered ? cleaned : withoutScopesItems(cleaned);
  final removedScopesCount = rows.length - scopesStripped.length;
  // Keep adverts last, even when enabled. Their transient ingest errors
  // can then retry without resubmitting any accepted coverage.
  final ordered = orderDiscBeforeScopes(withoutAdvertItems(scopesStripped));
  final adverts =
      scopesStripped.where((row) => row['type'] == 'ADVERT').toList();
  final stored = [...ordered, ...adverts];
  if (adverts.isNotEmpty || rows.any((r) => r['type'] == 'SCOPES')) {
    await persistRows(stored);
  }

  final chunks = <List<Map<String, dynamic>>>[];
  for (final group in [ordered, if (advertCollectionOffered) adverts]) {
    for (var i = 0; i < group.length; i += batchSize) {
      chunks.add(group.sublist(i, (i + batchSize).clamp(0, group.length)));
    }
  }
  var uploadedCount = 0;
  for (final (index, chunk) in chunks.indexed) {
    final ok = await uploadChunk(chunk, index + 1, chunks.length);
    if (!ok) break;
    uploadedCount += chunk.length;
    if (chunk.first['type'] != 'ADVERT') forwardChunk(chunk, index + 1);
  }

  return OfflineChunkedUploadResult(
    orderedRows: stored,
    uploadedCount: uploadedCount,
    removedScopesCount: removedScopesCount,
  );
}

/// API queue service with batch upload and retry logic
/// Ported from apiQueue and batchUpload() in wardrive.js
///
/// Features:
/// - Queue pings locally with Hive persistence
/// - Upload batches contain up to 50 entries and use network-aware timers
/// - RX buffering: group by repeater ID (max 4 per batch)
/// - Retry with exponential backoff for failed uploads
/// - Offline mode: accumulates pings without uploading
class ApiQueueService {
  static const String _boxName = 'api_queue';
  static const int _batchSize = 50;
  static const Duration _batchTimeout = Duration(seconds: 15);
  // Wider cadence while on a constrained (e.g. satellite) link: fewer, larger
  // batches beat frequent small ones when every round trip carries high
  // per-request latency.
  static const Duration _batchTimeoutConstrained = Duration(seconds: 60);
  static const Duration _pingFlushTimeout = Duration(seconds: 5);
  static const Duration _pingFlushTimeoutConstrained = Duration(seconds: 60);
  static const int _maxRetries = 5;
  static const int maxQueuedAdverts = 512;
  static const int _maxRxPerRepeater = 4;

  final ApiService _apiService;
  final NetworkStateSource _networkState;
  Box<ApiQueueItem>? _box;
  Timer? _batchTimer;
  Timer? _pingFlushTimer;
  StreamSubscription<NetworkState>? _networkStateSubscription;
  late bool _lastIsConstrained;
  bool _isUploading = false;
  Completer<void>? _uploadInFlight;
  bool _isRecovering = false;

  // Scheduled-upload pause (see pauseScheduledUploads). The two flags
  // remember what the pause interrupted, or what asked for a timer while it
  // held, so the resume puts back exactly that.
  bool _scheduledUploadsPaused = false;
  bool _batchTimerOwed = false;
  bool _pingFlushOwed = false;

  // In-memory fallback when Hive is corrupted/unavailable
  final List<ApiQueueItem> _memoryQueue = [];

  // Offline mode
  bool offlineMode = false;
  Future<void> Function()? onOfflineRow;
  OfflineSessionService? recordings;

  Future<void> _record(ApiQueueItem item) async {
    final row = item.recordingRow();
    if (row == null) return;
    _offlinePings.add(row);
    await onOfflineRow?.call();
  }

  final List<Map<String, dynamic>> _offlinePings = [];

  /// Airborne block for Offline Mode. While set, accepted fixes are NOT
  /// appended to the offline recording: an offline upload is the one path
  /// that could carry in-flight rows to the server after the forced app
  /// upgrade (the online queue is dropped by the session end), and the server
  /// owner chose the app as the only control on it. Driven by the provider on
  /// every latch flip; logged once on pause and once on resume, never per row.
  bool _offlineRecordingPaused = false;
  int _offlineRowsDroppedWhilePaused = 0;

  // RX buffer for grouping by repeater
  final Map<String, List<ApiQueueItem>> _rxBuffer = {};

  /// Bumped every time the queue is cleared ([clear], [clearBeforeConnect],
  /// [clearOnDisconnect], and the stale-item sweep in [init]). A scope
  /// discovery answer's send and its enqueue are separated by a mesh round
  /// trip, so the queue can be cleared out from under a call that is still
  /// in flight; the caller reads this before starting and passes it back so
  /// a late insertion can tell whether the queue it was aimed at still
  /// exists.
  int _generation = 0;

  /// The current queue generation. Read before a scope answer's send, then
  /// passed back to [enqueueScopes] as `expectedGeneration`.
  int get generation => _generation;

  /// Bumps [generation]. Called FIRST by every clear path, before the clear
  /// itself, so a write already in flight against the old generation sees
  /// the new one before (or regardless of whether) the clear it raced
  /// finishes, and cannot resurrect a stale item into a queue that is being
  /// or has just been emptied.
  void _bumpGeneration() => _generation++;

  /// Callback for queue updates
  void Function(int queueSize)? onQueueUpdated;

  /// Callback for successful uploads. Passes the count AND the uploaded items
  /// so the listener can compute which coverage tiles the batch touched (the
  /// post-wardrive vector tile refresh needs the ping coordinates).
  void Function(int uploadedCount, List<ApiQueueItem> uploadedItems)?
      onUploadSuccess;

  /// Callback when persistence fails (for user-visible error logging)
  void Function(String errorMessage)? onPersistenceError;

  /// Callback when storage was cleaned up (for user-visible info logging)
  void Function(String infoMessage)? onStorageCleanup;

  /// Custom API service for forwarding pings to third-party endpoint
  CustomApiService? customApiService;

  /// The auto mode running right now, as the server's enum, or null when
  /// nothing is wired. Read by every enqueue when it builds its item, so one
  /// wire covers every producer (PingService, RxLogger) with the callers
  /// untouched. An item is stamped when its enqueue is called. For RX that is
  /// when RxLogger hands the row over (up to 30 s or 25 m after the packet was
  /// heard), not when the queue's own buffer flushes.
  String Function()? autoModeGetter;

  /// The live radio's configuration tag (`freqMHz,bwKHz,SF,CR`) or null,
  /// read at every enqueue the same way [autoModeGetter] is. Live only: the
  /// stamp says what the radio was running when the item was recorded, so
  /// the provider wires the connection's SelfInfo here, never a remembered
  /// value.
  String? Function()? radioConfigGetter;

  /// Whether the region has offered scope discovery, wired to
  /// `ApiService.scopeDiscoveryOffered`. Null (not wired) is read as
  /// allowed; the batch builder drops every queued SCOPES item the moment
  /// this returns `false`, whatever the queue holds.
  bool Function()? scopesAllowedGetter;

  /// Bound live outage storage without limiting coverage or offline drives.
  bool get canRecordAdvert {
    if (offlineMode) return !_offlineRecordingPaused;
    if (_scheduledUploadsPaused || !_apiService.advertCollectionOffered) {
      return false;
    }
    if (queueSize < maxQueuedAdverts) return true;
    bool advert(ApiQueueItem item) => item.type == 'ADVERT';
    final persisted = _safeRead((box) => box.values.where(advert).length, 0);
    return persisted + _memoryQueue.where(advert).length < maxQueuedAdverts;
  }

  /// Number of pings accumulated in current offline session
  int get offlinePingCount => _offlinePings.length;

  /// Whether the airborne pause is holding the offline recording.
  bool get isOfflineRecordingPaused => _offlineRecordingPaused;

  /// Pause or resume the offline recording (see [_offlineRecordingPaused]).
  void setOfflineRecordingPaused(bool paused) {
    if (paused == _offlineRecordingPaused) return;
    _offlineRecordingPaused = paused;
    if (paused) {
      _offlineRowsDroppedWhilePaused = 0;
      if (offlineMode) {
        debugWarn(
            '[OFFLINE] Recording paused: airborne (no rows until the latch clears)');
      }
    } else if (offlineMode) {
      debugLog(
          '[OFFLINE] Recording resumed ($_offlineRowsDroppedWhilePaused rows dropped while airborne)');
    }
  }

  /// True when the airborne pause swallowed this offline row.
  bool _dropOfflineRowIfPaused() {
    if (!_offlineRecordingPaused) return false;
    _offlineRowsDroppedWhilePaused++;
    return true;
  }

  ApiQueueService({
    required ApiService apiService,
    NetworkStateSource? networkState,
  })  : _apiService = apiService,
        _networkState = networkState ?? NetworkStateService.instance {
    _lastIsConstrained = _networkState.current.isConstrained;
    _networkStateSubscription =
        _networkState.stream.listen(_handleNetworkState);
  }

  /// Initialize the queue (must be called before use)
  Future<void> init() async {
    debugLog('[API QUEUE] init() starting...');

    // Register adapters if not already registered
    debugLog('[API QUEUE] Checking adapter registration...');
    if (!Hive.isAdapterRegistered(3)) {
      debugLog('[API QUEUE] Registering ApiQueueItemAdapter...');
      Hive.registerAdapter(ApiQueueItemAdapter());
    }
    debugLog('[API QUEUE] Adapter check complete');

    if (_apiService.installation != null) {
      _apiService.bindDrive = _bindDrive;
      _apiService.onStationary = discardStationary;
      _apiService.retryTagTransfer = _retryTagTransfer;
      try {
        await sweepHeld();
      } catch (_) {
        // The count is for display. Each owner's records are read at bind.
      }
      _startBatchTimer();
      return;
    }
    // Released browser rows have neither an owner nor a destination.
    // Leave them in place. An unrelated connection cannot adopt them.
    _box = await _openBoxSafely();
    if (_box?.isNotEmpty == true) {
      _box = null;
      onPersistenceError?.call(
          'An older queue has no saved radio identity. Kept for local recovery.');
    }

    // Start batch timer
    debugLog('[API QUEUE] Starting batch timer...');
    _startBatchTimer();

    debugLog('[API QUEUE] init() complete');
  }

  final _transfers = LiveQueueTransfers();
  bool _transferring = false;
  int _uploadRevision = 0;
  bool _transferReadFailed = false;
  bool get hasPendingTransfer => _transferReadFailed || _transfers.pending;
  @visibleForTesting
  set beforeTransferAck(Future<void> Function()? callback) =>
      _transfers.beforeAck = callback;

  Future<void> recoverTransfers(OfflineSessionService destination) async {
    if (_apiService.installation == null) return;
    try {
      await _discarding;
      await _transfers.recover(destination);
      destination.transfersReconciled();
      if (_batch?.items?.any((item) => !item.isInBox) == true) _batch = null;
      _transferReadFailed = false;
    } catch (_) {
      _transferReadFailed = true;
      rethrow;
    }
    onQueueUpdated?.call(queueSize);
  }

  Future<int> transferForDisconnect(OfflineSessionService destination,
      {required String? devicePublicKey,
      String? deviceName,
      String? contactUri,
      String? radioConfig,
      String? deviceModel,
      double? powerLevel,
      String? appVersion}) async {
    final owner = _owner;
    final id = _session;
    final source = _box;
    if (owner == null ||
        id == null ||
        source == null ||
        _transferring ||
        _terminal) {
      throw const OfflineSaveException();
    }
    _transferring = true;
    try {
      await _transfers.checkAvailable(owner);
      _uploadRevision++;
      await _batch?.settle(source);
      final batch = _batch;
      if (batch != null && batch.unsettled) {
        if (batch.held && !_isUploading) {
          // The drive is still open, and a retry here can finish the batch
          // exactly once. No later read of its record can do that.
          await _reconcile(batch)
              .timeout(const Duration(seconds: 10), onTimeout: () {});
          if (_owner != owner || _session != id || _terminal) {
            throw const OfflineSaveException();
          }
        }
        if (batch.held) {
          // It may be on the server and has no answer. Only its own rows
          // are kept back, apart from the queue, for the server's record of
          // that operation. Everything else is saved below as usual.
          final parked = batch.size;
          final operation = batch.saved()['batch_id'] as String;
          await batch.park();
          await _loadEnded(owner);
          // A batch whose record can no longer be read was dropped at once.
          if (_ended.any((kept) => kept.operation == operation)) {
            onUploadHeld?.call(parked);
          }
        } else if (batch.unsettled) {
          // Frozen for a request that never left the phone.
          await batch.release();
        }
      }
      await _retryTagTransfer();
      await _flushRxBuffer();
      // A fallback row needs an address before the marker can refer to it.
      for (final item in _memoryQueue.toList()) {
        await source.add(item);
        _memoryQueue.remove(item);
      }
      await source.flush();
      if (_owner != owner || _session != id || _terminal) {
        throw const OfflineSaveException();
      }
      if (source.isEmpty) {
        // Settled by the server's record or kept back. Nothing to save.
        onQueueUpdated?.call(queueSize);
        _batch = null;
        return 0;
      }
      final rows = [
        for (final item in source.values)
          if (item.recordingRow() case final row?) row
      ];
      await _transfers.stage(
          owner,
          id,
          source,
          rows,
          {
            'devicePublicKey': devicePublicKey,
            'deviceName': deviceName,
            'contactUri': contactUri,
            'radioConfig': radioConfig,
            'deviceModel': deviceModel,
            'powerLevel': powerLevel,
            'appVersion': appVersion,
          },
          destination);
      onQueueUpdated?.call(queueSize);
      _batch = null;
      return rows.length;
    } finally {
      _transferring = false;
    }
  }

  /// True while a save of this queue for manual upload is running.
  bool get isTransferring => _transferring;

  Future<void> Function()? stopTerminalWriters;
  bool _terminal = false;
  Future<void>? _discarding;

  Future<void> discardStationary(String owner, String id) async {
    if (owner != _owner || id != _session) return;
    _terminal = true;
    _bumpGeneration();
    final done = Completer<void>();
    _discarding = done.future;
    try {
      await _transfers.discard(owner, id, () async {
        try {
          await stopTerminalWriters?.call();
        } catch (_) {
          // A failed writer cannot prevent the final discard.
          _apiService.onDriveStorageError?.call();
        }
        await _flushRxBuffer();
        if (owner != _owner || id != _session) {
          throw const OfflineSaveException();
        }
        final pending = _apiService.reservations.pending;
        if (pending != null) {
          await _apiService.reservations.finish(id, pending.pingCounter!, null);
        }
        _deferredTag = null;
        _memoryQueue.clear();
        _rxBuffer.clear();
      }).timeout(const Duration(seconds: 5));
      await _loadEnded(owner);
      onQueueUpdated?.call(queueSize);
    } finally {
      done.complete();
    }
  }

  (String, int, String?)? _deferredTag;
  Future<void> _retryTagTransfer() async {
    final retry = _deferredTag;
    if (retry != null && retry.$1 == _session && !_terminal) {
      await finishTag(retry.$1, retry.$2, retry.$3);
    }
  }

  LiveBatchJournal? _batch;
  @visibleForTesting
  Future<void> Function(bool deleted)? onBatchClear;

  int _reissues = 0;
  Future<void>? _reconciling;

  /// Settles a frozen batch by the server's own record. The exact saved
  /// bytes go out again under the original operation ID with a new proof.
  /// A recorded success is acknowledged once. A repeated conflict means
  /// the server wrote nothing for these bytes, so their rows are released
  /// to a new operation that embeds no refill. Anything else leaves the
  /// batch held. Nothing here discards a row.
  Future<void> _reconcile(LiveBatchJournal batch) {
    final running = _reconciling;
    if (running != null) return running;
    final work = _settle(batch).whenComplete(() {
      _reconciling = null;
    });
    return _reconciling = work;
  }

  Future<void> _settle(LiveBatchJournal batch) async {
    if (batch != _batch || !batch.unsettled) return;
    if (batch.session != _session || batch.session != _apiService.sessionId) {
      return;
    }
    // Two new operations already met the same refusal on this drive. The
    // rows stay held until the drive changes or the driver clears them.
    if (batch.conflicted && _reissues >= 2) return;
    final saved = batch.saved();
    final rows = [
      for (final row in saved['data'] as List)
        Map<String, dynamic>.from(row as Map)
    ];
    _apiService.freezeBatch = (_) async => saved;
    _apiService.frozenBatchText = () => batch.text;
    _watch(batch);
    final UploadResult result;
    try {
      result = await _apiService.uploadBatch(rows);
    } finally {
      _apiService.freezeBatch = null;
      _apiService.frozenBatchText = null;
      _unwatch();
    }
    if (batch != _batch || !batch.unsettled) return;
    if (result == UploadResult.success) {
      // The recorded result carries the same counts as the first answer
      // would have. Credit them once, exactly as that answer would.
      final sent = [
        for (final item in batch.items ?? const <ApiQueueItem>[])
          if (item.type != 'ADVERT') item
      ];
      final rejected = _apiService.lastUploadRejected;
      final credit = sent.length - rejected;
      if (rejected > 0) sent.removeWhere((item) => item.hasWireTag);
      await batch.acknowledge();
      _reissues = 0;
      _reviveFailedItems();
      if (credit > 0) onUploadSuccess?.call(credit, sent);
      if (sent.isNotEmpty) {
        final forwardable = withoutAdvertItems(rejected > 0
            ? rows.where((row) => row['wire_tag'] == null).toList()
            : rows);
        customApiService?.forwardPings(scopesAllowedGetter?.call() == false
            ? withoutScopesItems(forwardable)
            : forwardable);
      }
      onQueueUpdated?.call(queueSize);
    } else if (result == UploadResult.operationConflict) {
      if (!batch.conflicted) await batch.quarantine();
      _reissues++;
      _apiService.omitEmbeddedRefill();
      await batch.release();
    }
  }

  /// Follows one upload of the frozen [batch]. The journal learns that a
  /// request may leave before it does, and that it stayed when it could
  /// not even open a connection. A session refusal that answers the first
  /// request that could have reached the server frees the rows: the server
  /// holds nothing for them. A refusal of a later retry proves less, since
  /// an earlier request may have been committed, and leaves the batch held.
  void _watch(LiveBatchJournal batch) {
    var first = false;
    var departures = 0;
    _apiService.batchLeaving = (generation, identity) async {
      departures++;
      final marked = await batch.leaving(
          generation, identity, clock.now().millisecondsSinceEpoch);
      first = first || marked;
    };
    _apiService.batchStayed = () async {
      if (first && departures == 1) {
        await batch.stayed();
        first = false;
      }
    };
    _apiService.batchRefused = () async {
      if (first && batch.unsettled && !batch.conflicted) {
        await batch.release();
      }
    };
  }

  void _unwatch() {
    _apiService.batchLeaving = null;
    _apiService.batchStayed = null;
    _apiService.batchRefused = null;
  }

  /// Observations of batches that were sent, never answered and kept back
  /// when their drive ended, for every owner on the selected server. They
  /// are in no queue and no manual recording, and the server's record can
  /// still settle each of them.
  int get heldRecordCount => _heldRecords;
  int _heldRecords = 0;

  /// A batch of this many observations was kept back from a save because
  /// the server may already hold it.
  void Function(int rows)? onUploadHeld;

  /// This many kept-back observations were dropped: the server's record of
  /// their batches can never be read again.
  void Function(int rows)? onUploadDropped;

  var _ended = <EndedBatch>[];
  final _unknowable = <String>{};
  int _endedTries = 0;
  DateTime? _endedRetryAt;
  static const _endedTryLimit = 8;
  static const _recordLifetime = EndedBatches.recordLifetime;

  Future<void> _sweeps = Future.value();
  ({String identity, int generation})? _sweptFor;

  /// The enrolled installation may have changed: a key rotation, another
  /// account or a first enrollment. Sweeps once for each new state, and
  /// only once [init] has read the store: before that the sweep of [init]
  /// itself is still to come.
  void enrollmentChanged() {
    final now = _apiService.installation?.enrolled;
    if (now == null || now == _sweptFor || !EndedBatches.opened) return;
    unawaited(sweepHeld().catchError((Object _) {
      debugWarn('[API QUEUE] Could not review unanswered batches');
    }));
  }

  /// Drops the kept-back batches whose record can never be read again: sent
  /// 90 days ago or more, under another key generation, or for another
  /// installation, method or approval than the one enrolled now. Then
  /// counts what is left. Runs when the app starts, at every bind, before
  /// each round of reads and whenever the enrolled installation changes.
  /// Sweeps never overlap, and the log carries counts only.
  Future<void> sweepHeld() {
    final run = _sweeps.then((_) async {
      final gateway = _apiService.installation;
      if (gateway == null) return;
      final enrolled = gateway.enrolled;
      final dropped = await EndedBatches.dropUnknowable(
          clock.now().millisecondsSinceEpoch, enrolled);
      _sweptFor = enrolled;
      final owner = _owner;
      if (owner != null && dropped.batches > 0) {
        _ended = await EndedBatches.of(owner);
      }
      _heldRecords = await EndedBatches.count();
      if (dropped.batches > 0) {
        debugLog('[API QUEUE] Dropped ${dropped.batches} unanswered '
            'batch(es), ${dropped.rows} row(s): the server record can no '
            'longer be read');
        onUploadDropped?.call(dropped.rows);
        onQueueUpdated?.call(queueSize);
      }
    });
    _sweeps = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  Future<void> _loadEnded(String owner) async {
    await sweepHeld();
    _ended = await EndedBatches.of(owner);
    _heldRecords = await EndedBatches.count();
  }

  /// Asks the server what it recorded for each batch of this owner that
  /// was sent and never answered before its drive ended. The saved bytes
  /// go out under their original session and operation with a new proof.
  ///
  /// A recorded result is credited once and the batch forgotten. A refusal
  /// frees the untagged rows for a new operation only when it is a verdict:
  /// the grant and key were accepted on another request close in time, the
  /// key generation is the one the batch was sent under, the batch is less
  /// than 90 days old, no admission or release of our own is on the wire,
  /// and a second request gets the same refusal. Any other answer leaves
  /// the rows where they are. Past 90 days or under another key generation
  /// no answer can say what happened. Such a batch is dropped before it is
  /// asked about. One that turns out so only with the reply is not asked
  /// about again on this drive and is dropped by the next sweep.
  Future<void> _settleEnded() async {
    final owner = _owner;
    final box = _box;
    if (owner == null || box == null || _ended.isEmpty || _terminal) return;
    await sweepHeld();
    if (_owner != owner || _box != box || _ended.isEmpty || _terminal) return;
    if (_endedRetryAt?.isAfter(clock.now()) == true ||
        _endedTries >= _endedTryLimit) {
      return;
    }
    final generation = _generation;
    // A save or a clear that started meanwhile owns the queue. An answer
    // that arrives then is not applied, and the record answers again later.
    bool current() =>
        _owner == owner &&
        _box == box &&
        !_terminal &&
        !_transferring &&
        generation == _generation &&
        _apiService.driveOwner == owner;
    Future<EndedReplay> ask(EndedBatch batch) => _apiService
        .replayEndedBatch(batch.text, batch.operation, current: current);
    var unanswered = false;
    Duration? wait;
    for (final batch in _ended.toList()) {
      if (!current()) return;
      if (_unknowable.contains(batch.operation)) continue;
      final first = await ask(batch);
      if (!current()) return;
      if (first.outcome == EndedOutcome.committed) {
        await _creditEnded(batch, first.rejected);
        continue;
      }
      final age = clock.now().millisecondsSinceEpoch - batch.sentAt;
      if (first.outcome == EndedOutcome.absent &&
          (age < 0 ||
              age >= _recordLifetime.inMilliseconds ||
              first.generation != batch.generation)) {
        _unknowable.add(batch.operation);
        continue;
      }
      if (first.outcome == EndedOutcome.absent &&
          first.vouched &&
          !_apiService.sessionChanging) {
        final second = await ask(batch);
        if (!current()) return;
        if (second.outcome == EndedOutcome.committed) {
          await _creditEnded(batch, second.rejected);
          continue;
        }
        if (second.outcome == EndedOutcome.absent &&
            second.status == first.status &&
            second.vouched &&
            second.generation == batch.generation &&
            !_apiService.sessionChanging) {
          final restored = await EndedBatches.release(batch, box);
          _ended.remove(batch);
          debugLog('[API QUEUE] An unanswered batch was not on the server: '
              '$restored of ${batch.rows} rows are queued again');
          continue;
        }
        wait = _longer(wait, second.retryAfter);
      }
      unanswered = true;
      wait = _longer(wait, first.retryAfter);
    }
    if (unanswered) {
      _endedTries++;
      _endedRetryAt = clock.now().add(_longer(
          wait, Duration(seconds: 30 << (_endedTries - 1).clamp(0, 5)))!);
    }
    _heldRecords = await EndedBatches.count();
    onQueueUpdated?.call(queueSize);
  }

  static Duration? _longer(Duration? a, Duration? b) =>
      a == null || b != null && b > a ? b : a;

  /// The server committed [batch] before its drive ended. Its rows are
  /// forgotten first and then credited exactly as the lost reply would
  /// have, with the same count of rejected transmissions.
  Future<void> _creditEnded(EndedBatch batch, int rejected) async {
    final rows = batch.data();
    final items = await EndedBatches.settle(batch);
    _ended.remove(batch);
    final sent = [
      for (final item in items)
        if (item.type != 'ADVERT' && !(rejected > 0 && item.hasWireTag)) item
    ];
    final credit =
        rows.where((row) => row['type'] != 'ADVERT').length - rejected;
    if (credit > 0) onUploadSuccess?.call(credit, sent);
    final forwardable = withoutAdvertItems(rejected > 0
        ? rows.where((row) => row['wire_tag'] == null).toList()
        : rows);
    if (forwardable.isNotEmpty) {
      customApiService?.forwardPings(scopesAllowedGetter?.call() == false
          ? withoutScopesItems(forwardable)
          : forwardable);
    }
  }

  // A user clear owns every queue write that started before it. Later
  // writes wait for the clear, so they never enter its removal snapshot.
  final _writers = <Future<void>>{};
  Future<void>? _clearing;

  Future<T> _write<T>(Future<T> Function() body) async {
    while (_clearing != null) {
      await _clearing;
    }
    final run = body();
    final done = run.then<void>((_) {}, onError: (Object _) {});
    _writers.add(done);
    try {
      return await run;
    } finally {
      _writers.remove(done);
    }
  }

  /// Persist an online capture, or keep it in memory when storage fails.
  Future<bool> _store(ApiQueueItem item) => _write(() async {
        if (await _safeWrite((box) => box.add(item))) return true;
        _memoryQueue.add(item);
        return false;
      });

  String? _owner;
  String? _session;

  /// Signed queues open only after an authenticated pair is known. Keep the
  /// legacy box untouched. A replacement session under this same owner may
  /// carry untagged work, never a prior transmission.
  Future<void> _bindDrive(String owner, String id, bool Function() current,
      Map<String, dynamic> metadata) async {
    await _discarding;
    await _transfers.checkAvailable(owner);
    if (_transferring) throw const OfflineSaveException();
    // A user clear refuses to start while a bind replaces the journal.
    _binds++;
    try {
      await _bindQueue(owner, id, current, metadata);
    } finally {
      _binds--;
    }
  }

  int _binds = 0;

  Future<void> _bindQueue(String owner, String id, bool Function() current,
      Map<String, dynamic> metadata) async {
    final box =
        await Hive.openBox<ApiQueueItem>('live_$owner', crashRecovery: false);
    if (!current()) throw StateError('Session changed');
    if (_owner != null &&
        _owner != owner &&
        (_memoryQueue.isNotEmpty || _rxBuffer.isNotEmpty)) {
      throw StateError('Unsaved drive');
    }
    if (_session != id || _owner != owner) {
      _deferredTag = null;
      _reissues = 0;
      _bumpGeneration();
    }
    if (recordings?.signed == true) {
      await _transfers.bind(owner, id, metadata, box, recordings!, current);
    }
    final batch = LiveBatchJournal(owner, id, box);
    await batch.recover();
    await EndedBatches.finishReleases(owner, box);
    await _loadEnded(owner);
    _unknowable.clear();
    _endedTries = 0;
    _endedRetryAt = null;
    if (!current()) throw const OfflineSaveException();
    _batch = batch;
    for (final item in box.values.where((i) => i.hasWireTag).toList()) {
      if (item.key != '$id#${item.pingCounter}') {
        if (!current()) throw StateError('Session changed');
        await item.delete();
      }
    }
    if (!current()) throw StateError('Session changed');
    _box = box;
    _owner = owner;
    _session = id;
    _terminal = false;
    await _retryTagTransfer();
    final pending = _apiService.reservations.pending;
    if (pending != null) {
      await finishTag(id, pending.pingCounter!,
          _apiService.reservations.pendingHeard ?? pending.heardRepeats);
    }
    // Batches left unanswered by an earlier drive are asked about first.
    if (_ended.isNotEmpty) _schedulePingFlush();
    onQueueUpdated?.call(queueSize);
  }

  Future<void> finishTag(String id, int counter, String? heard) =>
      _write(() => _finishTag(id, counter, heard));

  Future<void> _finishTag(String id, int counter, String? heard) async {
    final box = _box;
    if (_terminal || _session != id) return;
    try {
      await _apiService.reservations.finish(
          id,
          counter,
          heard == null
              ? null
              : (key, item) async {
                  if (box == null) throw const OfflineSaveException();
                  // If a crash separated these two commits the full echo result in
                  // the queue takes precedence over the pre-send snapshot.
                  if (!box.containsKey(key)) {
                    await box.put(
                        key,
                        ApiQueueItem.fromTx(
                          latitude: item.latitude,
                          longitude: item.longitude,
                          timestamp:
                              item.timestamp.millisecondsSinceEpoch ~/ 1000,
                          heardRepeats: heard,
                          externalAntenna: item.externalAntenna,
                          noiseFloor: item.noiseFloor,
                          power: item.power,
                          pingCounter: counter,
                          wireTag: item.wireTag,
                          altitude: item.altitude,
                          altitudeRef: item.altitudeRef,
                          altitudeAccuracy: item.altitudeAccuracy,
                          autoMode: item.autoMode,
                          radioFreq: item.radioFreq,
                        ));
                  }
                  await box.flush();
                },
          heard: heard);
      if (_deferredTag?.$1 == id && _deferredTag?.$2 == counter) {
        _deferredTag = null;
      }
    } catch (_) {
      if (!_terminal && _session == id) _deferredTag = (id, counter, heard);
      _apiService.onDriveStorageError?.call();
      rethrow;
    }
    _schedulePingFlush();
    onQueueUpdated?.call(queueSize);
  }

  /// Open Hive box with timeout and automatic recovery from corruption
  Future<Box<ApiQueueItem>?> _openBoxSafely() async {
    const timeout = Duration(seconds: 5);

    debugLog('[API QUEUE] Opening Hive box "$_boxName"...');

    try {
      // First attempt with timeout
      final box =
          await Hive.openBox<ApiQueueItem>(_boxName, crashRecovery: false)
              .timeout(timeout);
      debugLog('[API QUEUE] Hive box "$_boxName" opened successfully');
      return box;
    } catch (_) {
      onPersistenceError?.call(
          'Queue storage unavailable. Older data kept for local recovery.');
      return null;
    }
  }

  /// Opens the fresh box [_recoverBox] switches to after deleting the
  /// corrupt one. Production always opens the real queue box; a test swaps
  /// this to control what the recovered box does with the retried write.
  @visibleForTesting
  Future<Box<ApiQueueItem>> Function() reopenBoxForRecovery =
      () => Hive.openBox<ApiQueueItem>(_boxName);

  /// Recover from runtime Hive corruption by closing, deleting, and reopening the box
  Future<void> _recoverBox() async {
    if (_apiService.installation != null) {
      onPersistenceError?.call('Drive storage unavailable. Keep the app open.');
      return;
    }
    if (_isRecovering) {
      debugLog('[API QUEUE] Recovery already in progress, skipping');
      return;
    }
    _isRecovering = true;

    // Deleting the box erases every queued item, exactly as a clear does, so
    // it is a new generation. Bumped synchronously, before the first await
    // below, like the clear paths: a SCOPES whose DISC sat in this box would
    // otherwise be accepted by its retry and uploaded as if the DISC had gone
    // out. That includes a second enqueue that fails while this recovery is
    // still closing the box: it skips recovery (one runs at a time) and must
    // already see the new generation, or it lands in memory under the old one.
    _bumpGeneration();
    debugLog('[API QUEUE] Queue generation bumped for storage recovery');

    try {
      debugLog(
          '[API QUEUE] Runtime corruption detected - recovering box "$_boxName"...');

      // Close the corrupt box
      try {
        await _box?.close();
      } catch (e) {
        debugWarn('[API QUEUE] Failed to close corrupt box: $e');
      }

      // Delete from disk and reopen
      await Hive.deleteBoxFromDisk(_boxName);
      onStorageCleanup?.call('Queue storage was corrupted and has been reset');

      final box =
          await reopenBoxForRecovery().timeout(const Duration(seconds: 5));
      _box = box;
      debugLog('[API QUEUE] Box recovered successfully');
    } catch (e) {
      debugError(
          '[API QUEUE] Runtime recovery failed: $e - operating without persistence');
      _box = null;
      onPersistenceError?.call(
          'Queue storage unavailable - pings will not persist if app closes');
    } finally {
      _isRecovering = false;
    }
  }

  /// Wrap a write operation with corruption recovery and single retry
  Future<bool> _safeWrite(
      Future<void> Function(Box<ApiQueueItem> box) operation) async {
    final box = _box;
    if (box == null) return false;

    try {
      await operation(box);
      return true;
    } catch (e) {
      debugError('[API QUEUE] Write failed: $e - attempting recovery');
      await _recoverBox();
      // Retry once after recovery
      final retryBox = _box;
      if (retryBox == null) return false;
      try {
        await operation(retryBox);
        return true;
      } catch (e2) {
        debugError('[API QUEUE] Write failed after recovery: $e2');
        return false;
      }
    }
  }

  /// Wrap a read operation with corruption recovery, returning fallback on failure
  T _safeRead<T>(T Function(Box<ApiQueueItem> box) operation, T fallback) {
    final box = _box;
    if (box == null) return fallback;

    try {
      return operation(box);
    } catch (e) {
      debugError('[API QUEUE] Read failed: $e - scheduling recovery');
      // Schedule async recovery, return fallback immediately
      _recoverBox();
      return fallback;
    }
  }

  bool get hasLiveRecords => _rxBuffer.isNotEmpty || queueSize > 0;

  int get pendingLiveRecordCount =>
      queueSize +
      _rxBuffer.values.fold(0, (count, items) => count + items.length);

  /// Get current queue size (Hive + in-memory fallback)
  int get queueSize => _safeRead((box) => box.length, 0) + _memoryQueue.length;

  /// Enqueue a TX ping
  /// heardRepeats format: "4e(12.25),77(12.25)" or "None"
  Future<void> enqueueTx({
    required double latitude,
    required double longitude,
    required String heardRepeats,
    required int timestamp,
    required bool externalAntenna,
    int? noiseFloor,
    double? power,
    int? pingCounter,
    String? wireTag,
    double? altitude,
    String? altitudeRef,
    double? altitudeAccuracy,
  }) async {
    if (_terminal && !offlineMode) return;
    final item = ApiQueueItem.fromTx(
      latitude: latitude,
      longitude: longitude,
      heardRepeats: heardRepeats,
      timestamp: timestamp,
      externalAntenna: externalAntenna,
      noiseFloor: noiseFloor,
      power: power,
      pingCounter: pingCounter,
      wireTag: wireTag,
      altitude: altitude,
      altitudeRef: altitudeRef,
      altitudeAccuracy: altitudeAccuracy,
      autoMode: autoModeGetter?.call(),
      radioFreq: radioConfigGetter?.call(),
    );

    // In offline mode, accumulate to offline pings list instead of queue
    if (offlineMode) {
      if (_dropOfflineRowIfPaused()) return;
      await _record(item);
      debugLog('[API QUEUE] TX enqueued (offline): $heardRepeats');
      return;
    }

    final wrote = await _store(item);
    if (!wrote) {
      debugLog(
          '[API QUEUE] TX enqueued (memory fallback): $heardRepeats (queue size: $queueSize)');
    } else {
      debugLog(
          '[API QUEUE] TX enqueued: $heardRepeats (queue size: $queueSize)');
    }
    onQueueUpdated?.call(queueSize);
    _schedulePingFlush();
  }

  /// Enqueue an RX observation
  /// heardRepeats format: "4e(12.0)" (single repeater with SNR)
  Future<void> enqueueRx({
    required double latitude,
    required double longitude,
    required String heardRepeats,
    required int timestamp,
    required String repeaterId,
    required bool externalAntenna,
    int? noiseFloor,
    double? power,
    double? altitude,
    String? altitudeRef,
    double? altitudeAccuracy,
  }) async {
    if (_terminal && !offlineMode) return;
    final item = ApiQueueItem.fromRx(
      latitude: latitude,
      longitude: longitude,
      heardRepeats: heardRepeats,
      timestamp: timestamp,
      externalAntenna: externalAntenna,
      noiseFloor: noiseFloor,
      power: power,
      altitude: altitude,
      altitudeRef: altitudeRef,
      altitudeAccuracy: altitudeAccuracy,
      autoMode: autoModeGetter?.call(),
      radioFreq: radioConfigGetter?.call(),
    );

    // In offline mode, accumulate to offline pings list instead of queue
    if (offlineMode) {
      if (_dropOfflineRowIfPaused()) return;
      await _record(item);
      return;
    }

    if (_owner != null) {
      // A signed queue is also the restart checkpoint. Keep the original
      // capture order and do not strand a lone RX in the batching buffer.
      await _write(() async {
        if (!await _safeWrite((box) async {
          await box.add(item);
          await box.flush();
        })) {
          if (!item.isInBox) _memoryQueue.add(item);
        }
      });
      onQueueUpdated?.call(queueSize);
      return;
    }

    // Buffer RX pings by repeater (max 4 per batch)
    if (!_rxBuffer.containsKey(repeaterId)) {
      _rxBuffer[repeaterId] = [];
    }

    if (_rxBuffer[repeaterId]!.length < _maxRxPerRepeater) {
      _rxBuffer[repeaterId]!.add(item);
    }

    // Check if we should flush RX buffer
    _checkRxBufferFlush();
  }

  /// Enqueue a DISC discovery observation
  /// Each discovered node is queued separately
  Future<void> enqueueDisc({
    required double latitude,
    required double longitude,
    required String repeaterId,
    required String nodeType,
    required double localSnr,
    required int localRssi,
    required double remoteSnr,
    required String pubkeyFull,
    required int timestamp,
    required bool externalAntenna,
    int? noiseFloor,
    double? power,
    double? altitude,
    String? altitudeRef,
    double? altitudeAccuracy,
  }) async {
    if (_terminal && !offlineMode) return;
    final item = ApiQueueItem.fromDisc(
      latitude: latitude,
      longitude: longitude,
      repeaterId: repeaterId,
      nodeType: nodeType,
      localSnr: localSnr,
      localRssi: localRssi,
      remoteSnr: remoteSnr,
      pubkeyFull: pubkeyFull,
      timestamp: timestamp,
      externalAntenna: externalAntenna,
      noiseFloor: noiseFloor,
      power: power,
      altitude: altitude,
      altitudeRef: altitudeRef,
      altitudeAccuracy: altitudeAccuracy,
      autoMode: autoModeGetter?.call(),
      radioFreq: radioConfigGetter?.call(),
    );

    // In offline mode, accumulate to offline pings list instead of queue
    if (offlineMode) {
      if (_dropOfflineRowIfPaused()) return;
      await _record(item);
      debugLog('[API QUEUE] DISC enqueued (offline): $repeaterId');
      return;
    }

    final wrote = await _store(item);
    if (!wrote) {
      debugLog(
          '[API QUEUE] DISC enqueued (memory fallback): $repeaterId ($nodeType) at $latitude, $longitude (queue size: $queueSize)');
    } else {
      debugLog(
          '[API QUEUE] DISC enqueued: $repeaterId ($nodeType) at $latitude, $longitude (queue size: $queueSize)');
    }
    onQueueUpdated?.call(queueSize);
    _schedulePingFlush();
  }

  /// Enqueue a TRACE ping result (targeted zero-hop trace)
  Future<void> enqueueTrace({
    required double latitude,
    required double longitude,
    required String repeaterId,
    required double localSnr,
    required int localRssi,
    required double remoteSnr,
    required int timestamp,
    required bool externalAntenna,
    int? noiseFloor,
    double? power,
    double? altitude,
    String? altitudeRef,
    double? altitudeAccuracy,
  }) async {
    if (_terminal && !offlineMode) return;
    final item = ApiQueueItem.fromTrace(
      latitude: latitude,
      longitude: longitude,
      repeaterId: repeaterId,
      localSnr: localSnr,
      localRssi: localRssi,
      remoteSnr: remoteSnr,
      timestamp: timestamp,
      externalAntenna: externalAntenna,
      noiseFloor: noiseFloor,
      power: power,
      altitude: altitude,
      altitudeRef: altitudeRef,
      altitudeAccuracy: altitudeAccuracy,
      autoMode: autoModeGetter?.call(),
      radioFreq: radioConfigGetter?.call(),
    );

    // In offline mode, accumulate to offline pings list instead of queue
    if (offlineMode) {
      if (_dropOfflineRowIfPaused()) return;
      await _record(item);
      debugLog('[API QUEUE] TRACE enqueued (offline): $repeaterId');
      return;
    }

    final wrote = await _store(item);
    if (!wrote) {
      debugLog(
          '[API QUEUE] TRACE enqueued (memory fallback): $repeaterId at $latitude, $longitude (queue size: $queueSize)');
    } else {
      debugLog(
          '[API QUEUE] TRACE enqueued: $repeaterId at $latitude, $longitude (queue size: $queueSize)');
    }
    onQueueUpdated?.call(queueSize);
    _schedulePingFlush();
  }

  /// Enqueue a failed DISC discovery (no nodes responded)
  Future<void> enqueueDiscDrop({
    required double latitude,
    required double longitude,
    required int timestamp,
    required bool externalAntenna,
    int? noiseFloor,
    double? power,
    double? altitude,
    String? altitudeRef,
    double? altitudeAccuracy,
  }) async {
    if (_terminal && !offlineMode) return;
    final item = ApiQueueItem.fromDiscDrop(
      latitude: latitude,
      longitude: longitude,
      timestamp: timestamp,
      externalAntenna: externalAntenna,
      noiseFloor: noiseFloor,
      power: power,
      altitude: altitude,
      altitudeRef: altitudeRef,
      altitudeAccuracy: altitudeAccuracy,
      autoMode: autoModeGetter?.call(),
      radioFreq: radioConfigGetter?.call(),
    );

    // In offline mode, accumulate to offline pings list instead of queue
    if (offlineMode) {
      if (_dropOfflineRowIfPaused()) return;
      await _record(item);
      debugLog('[API QUEUE] DISC drop enqueued (offline)');
      return;
    }

    final wrote = await _store(item);
    if (!wrote) {
      debugLog(
          '[API QUEUE] DISC drop enqueued (memory fallback) at $latitude, $longitude (queue size: $queueSize)');
    } else {
      debugLog(
          '[API QUEUE] DISC drop enqueued at $latitude, $longitude (queue size: $queueSize)');
    }
    onQueueUpdated?.call(queueSize);
    _schedulePingFlush();
  }

  /// Report a square where smart pinging held a ping. [held] is `tx` or
  /// `disc`. The server verifies the square against its own coverage and
  /// credits it once per session; a dropped one is silent. Modelled on
  /// enqueueDiscDrop: offline rows honour the airborne pause, a closed box
  /// falls back to memory, and the network-aware flush timer sends it on.
  Future<void> enqueueDefer({
    required double latitude,
    required double longitude,
    required int timestamp,
    required String held,
  }) async {
    if (_terminal && !offlineMode) return;
    final item = ApiQueueItem.fromDefer(
      latitude: latitude,
      longitude: longitude,
      timestamp: timestamp,
      held: held,
      radioFreq: radioConfigGetter?.call(),
    );

    // In offline mode, accumulate to offline pings list instead of queue
    if (offlineMode) {
      if (_dropOfflineRowIfPaused()) return;
      await _record(item);
      debugLog('[API QUEUE] DEFER ($held) enqueued (offline)');
      return;
    }

    final wrote = await _store(item);
    if (!wrote) {
      debugLog(
          '[API QUEUE] DEFER ($held) enqueued (memory fallback) at $latitude, $longitude (queue size: $queueSize)');
    } else {
      debugLog(
          '[API QUEUE] DEFER ($held) enqueued at $latitude, $longitude (queue size: $queueSize)');
    }
    onQueueUpdated?.call(queueSize);
    _schedulePingFlush();
  }

  Future<bool> enqueueAdvert({
    required String packet,
    required double latitude,
    required double longitude,
    required int timestamp,
    String? radioFreq,
    required int expectedGeneration,
  }) async {
    if (_terminal && !offlineMode) return false;
    if (!canRecordAdvert ||
        !latitude.isFinite ||
        !longitude.isFinite ||
        latitude.abs() > 90 ||
        longitude.abs() > 180) {
      return false;
    }
    final item = ApiQueueItem.fromAdvert(
      packet: packet,
      latitude: latitude,
      longitude: longitude,
      timestamp: timestamp,
      radioFreq: radioFreq,
    );
    final session = _apiService.sessionId;
    final offline = offlineMode;
    return _enqueueGuarded(item, expectedGeneration,
        stillAllowed: () =>
            offlineMode == offline &&
            session == _apiService.sessionId &&
            (offline ||
                (!_scheduledUploadsPaused &&
                    _apiService.advertCollectionOffered)));
  }

  /// Queue a repeater's scope discovery answer. The public key rides in the
  /// heardRepeats slot, the DISC/DEFER packing precedent, with the answer
  /// itself in [ApiQueueItem.scopes]. Modelled on [enqueueDefer]: offline
  /// rows honour the airborne pause, a closed box falls back to memory, and
  /// the network-aware flush timer sends it on.
  ///
  /// A scope answer's send and its enqueue are separated by a mesh round
  /// trip, during which a disconnect can clear the queue out from under it.
  /// [expectedGeneration] (read from [generation] before the send started)
  /// is checked immediately before every write attempt this call makes,
  /// including a Hive recovery retry and the memory-fallback insertion. A
  /// mismatch at any of those points returns false and leaves nothing
  /// inserted, undoing a write that already landed rather than resurrecting
  /// an item into a queue that no longer exists.
  Future<bool> enqueueScopes({
    required String publicKeyHex,
    required List<String> scopes,
    required double lat,
    required double lon,
    required int timestamp,
    required int expectedGeneration,
    String? radioFreq,
  }) async {
    if (_terminal && !offlineMode) return false;
    if (!lat.isFinite || !lon.isFinite) {
      debugWarn('[API QUEUE] SCOPES dropped: non-finite lat/lon');
      return false;
    }

    // The server rejects the whole item unless this is exactly 64
    // upper-case hex; refuse here rather than upload something it will
    // discard silently.
    final normalizedKey = normalizePublicKey(publicKeyHex);
    if (normalizedKey == null) {
      debugWarn('[API QUEUE] SCOPES dropped: invalid public key');
      return false;
    }

    final item = ApiQueueItem.fromScopes(
      publicKeyHex: normalizedKey,
      scopes: scopes,
      lat: lat,
      lon: lon,
      timestamp: timestamp,
      radioFreq: radioFreq ?? radioConfigGetter?.call(),
    );

    return _enqueueGuarded(item, expectedGeneration);
  }

  Future<bool> _enqueueGuarded(ApiQueueItem item, int expectedGeneration,
      {bool Function()? stillAllowed}) async {
    bool valid() =>
        expectedGeneration == _generation && (stillAllowed?.call() ?? true);

    // In offline mode, accumulate to offline pings list instead of queue
    if (offlineMode) {
      if (_dropOfflineRowIfPaused()) return false;
      if (!valid()) {
        debugWarn('[API QUEUE] ${item.type} dropped: queue or session changed');
        return false;
      }
      await _record(item);
      debugLog('[API QUEUE] ${item.type} enqueued (offline)');
      return true;
    }
    return _write(() => _storeGuarded(item, valid));
  }

  Future<bool> _storeGuarded(ApiQueueItem item, bool Function() valid) async {
    if (!valid()) {
      debugWarn(
          '[API QUEUE] ${item.type} dropped: queue or session changed before write');
      return false;
    }

    final box = _box;
    var wrote = false;
    if (box != null) {
      try {
        await box.add(item);
        wrote = true;
      } catch (e) {
        debugError(
            '[API QUEUE] ${item.type} write failed: $e - attempting recovery');
        await _recoverBox();
        if (!valid()) {
          debugWarn(
              '[API QUEUE] ${item.type} dropped: queue or session changed during recovery');
          return false;
        }
        final retryBox = _box;
        if (retryBox != null) {
          try {
            await retryBox.add(item);
            wrote = true;
          } catch (e2) {
            debugError(
                '[API QUEUE] ${item.type} write failed after recovery: $e2');
          }
        }
      }
    }

    if (wrote) {
      if (!valid()) {
        // The clear that bumped the generation may have run while the write
        // above (or its retry) was in flight. What landed belongs to a queue
        // that no longer exists, so undo it rather than leave it queued.
        try {
          await item.delete();
        } catch (_) {}
        debugWarn(
            '[API QUEUE] ${item.type} dropped: queue or session changed during write');
        return false;
      }
      debugLog('[API QUEUE] ${item.type} enqueued (queue size: $queueSize)');
    } else {
      // Every Hive attempt failed. A clear may have landed while the last
      // of them was failing, so check again before the memory fallback.
      if (!valid()) {
        debugWarn(
            '[API QUEUE] ${item.type} dropped: queue or session changed before memory fallback');
        return false;
      }
      _memoryQueue.add(item);
      debugLog(
          '[API QUEUE] ${item.type} enqueued (memory fallback) (queue size: $queueSize)');
    }
    onQueueUpdated?.call(queueSize);
    _schedulePingFlush();
    return true;
  }

  // Guard to prevent concurrent RX buffer flushes
  Completer<void>? _rxFlush;

  /// Flush RX buffer to main queue
  Future<void> _flushRxBuffer() async {
    // A disconnect snapshot must wait for rows already removed from the
    // buffer but still being written to Hive by the periodic flush.
    while (_rxFlush != null) {
      await _rxFlush!.future;
    }
    if (_rxBuffer.isEmpty) return;
    final done = _rxFlush = Completer<void>();

    try {
      // Make a copy of the buffer and clear it immediately
      // This prevents concurrent calls from trying to add the same items twice
      final itemsToFlush = <ApiQueueItem>[];
      for (final items in _rxBuffer.values) {
        itemsToFlush.addAll(items);
      }
      final bufferSize = _rxBuffer.length;
      _rxBuffer.clear();

      // Now add items to the box (or memory fallback)
      for (final item in itemsToFlush) {
        final ok = await _safeWrite((box) => box.add(item));
        if (!ok) {
          _memoryQueue.add(item);
        }
      }

      debugLog(
          '[API QUEUE] Flushed ${itemsToFlush.length} RX items from $bufferSize repeaters to queue');
      onQueueUpdated?.call(queueSize);
    } finally {
      _rxFlush = null;
      done.complete();
    }
  }

  void _checkRxBufferFlush() {
    // Flush if any repeater has max items
    for (final items in _rxBuffer.values) {
      if (items.length >= _maxRxPerRepeater) {
        _flushRxBuffer();
        return;
      }
    }
  }

  void _handleNetworkState(NetworkState state) {
    if (state.isConstrained == _lastIsConstrained) return;

    _lastIsConstrained = state.isConstrained;
    debugLog('[API QUEUE] Network pacing changed: '
        '${state.isConstrained ? 'constrained' : 'ordinary'}');

    if (_batchTimer != null) _startBatchTimer();
    if (_pingFlushTimer?.isActive ?? false) _schedulePingFlush();
  }

  void _schedulePingFlush() {
    if (_scheduledUploadsPaused) {
      _pingFlushOwed = true;
      return;
    }
    final timeout =
        _lastIsConstrained ? _pingFlushTimeoutConstrained : _pingFlushTimeout;
    _pingFlushTimer?.cancel();
    _pingFlushTimer = Timer(timeout, () {
      debugLog('[API QUEUE] Ping flush timer fired '
          '(${timeout.inSeconds}s delay'
          '${_lastIsConstrained ? ', constrained network' : ''}), '
          '$queueSize queued');
      _flushRxBuffer();
      _uploadBatch(silentWhenEmpty: true);
    });
  }

  void _startBatchTimer() {
    if (_scheduledUploadsPaused) {
      _batchTimerOwed = true;
      return;
    }
    final constrained = _lastIsConstrained;
    final timeout = constrained ? _batchTimeoutConstrained : _batchTimeout;
    _batchTimer?.cancel();
    _batchTimer = Timer.periodic(timeout, (_) {
      // The tick carries the queue depth, so an idle lane is one line instead
      // of this plus an "Upload skipped: queue empty" underneath it. The tick
      // itself stays: its cadence is what shows the lane going quiet.
      debugLog('[API QUEUE] Batch timer fired (${timeout.inSeconds}s interval'
          '${constrained ? ', constrained network' : ''}), '
          '$queueSize queued');
      _flushRxBuffer();
      _uploadBatch(silentWhenEmpty: true);
    });
  }

  /// Manually flush queue (called by TX-triggered flush timer)
  Future<void> flushQueue() async {
    await _flushRxBuffer();
    await _uploadBatch();
  }

  /// Removes every queued SCOPES item when the region has not offered scope
  /// discovery (the key was absent from the live /auth answer). Called at
  /// the top of every upload attempt so a queue built before the app learned
  /// this never tries to send rows the server will refuse.
  Future<void> _dropDisallowedScopesItems() => _dropDisallowedItems(
      'SCOPES', scopesAllowedGetter, 'scope discovery not offered');

  /// The same for ADVERT items when the server has not offered advert
  /// collection.
  Future<void> _dropDisallowedAdvertItems() => _dropDisallowedItems(
      'ADVERT',
      () => _apiService.advertCollectionOffered,
      'advert collection not offered');

  Future<void> _dropDisallowedItems(
      String type, bool Function()? allowedGetter, String why) async {
    if (_owner != null || allowedGetter?.call() != false) return;

    final hiveItems = _safeRead(
      (box) => box.values.where((i) => i.type == type).toList(),
      <ApiQueueItem>[],
    );
    for (final item in hiveItems) {
      try {
        await item.delete();
      } catch (e) {
        debugError('[API QUEUE] Failed to drop disallowed $type item: $e');
      }
    }

    final beforeMemory = _memoryQueue.length;
    _memoryQueue.removeWhere((i) => i.type == type);
    final dropped = hiveItems.length + (beforeMemory - _memoryQueue.length);

    if (dropped > 0) {
      debugWarn('[API QUEUE] Dropped $dropped $type item(s): $why');
      onQueueUpdated?.call(queueSize);
    }
  }

  /// Upload batch of queued items (from Hive box or in-memory fallback)
  ///
  /// [silentWhenEmpty] suppresses the empty-queue line for callers that
  /// already report the depth themselves (the periodic timers). Every other
  /// caller keeps it: on the disconnect flush, "queue empty" is the line that
  /// distinguishes a drained queue from an upload that never ran.
  Future<void> _uploadBatch({
    bool silentWhenEmpty = false,
    bool prioritizePings = false,
  }) async {
    if (_terminal ||
        _transferring ||
        _transfers.holds(_owner) ||
        _owner != null && _batch == null) {
      return;
    }
    final revision = _uploadRevision;
    if (_owner != null &&
        (_apiService.driveOwner != _owner ||
            _session != _apiService.sessionId ||
            !_apiService.driveCurrent)) {
      return;
    }
    if (_isUploading) {
      debugLog('[API QUEUE] Upload skipped: already uploading');
      return;
    }
    // Claim the guard BEFORE any await below (including the scope-removal
    // pass): two overlapping flushes (the batch timer and the ping flush
    // timer can fire close together) both read `_isUploading` in the same
    // event-loop turn if it is set any later, both pass the check, and both
    // select and upload the same items. Released in `finally` so every
    // return path below (including the early ones) clears it.
    _isUploading = true;
    _uploadInFlight = Completer<void>();
    final generation = _generation;

    try {
      if (_batch != null) {
        await _batch!.settle(_box!);
        if (generation != _generation || revision != _uploadRevision) return;
        final held = _batch!;
        if (held.conflicted || _reconciling != null) {
          await _reconcile(held);
          return;
        }
        await _settleEnded();
        if (generation != _generation || revision != _uploadRevision) return;
      }
      await _retryTagTransfer();
      if (generation != _generation || revision != _uploadRevision) return;
      await _dropDisallowedScopesItems();
      if (generation != _generation) return;
      await _dropDisallowedAdvertItems();
      if (generation != _generation) return;

      final hiveEmpty = _safeRead((box) => box.isEmpty, true);
      final memoryEmpty = _memoryQueue.isEmpty;

      if (hiveEmpty && memoryEmpty) {
        if (!silentWhenEmpty) {
          debugLog('[API QUEUE] Upload skipped: queue empty');
        }
        return;
      }

      if (_owner != null && _memoryQueue.isNotEmpty) {
        await _write(() async {
          for (final item in _memoryQueue.toList()) {
            await _box!.add(item);
            _memoryQueue.remove(item);
          }
        });
      }
      if (generation != _generation || revision != _uploadRevision) return;
      // Collect every eligible item from both Hive and memory queue, in the
      // existing order (Hive before memory), uncapped: the SCOPES dependency
      // filter below decides what fills the batch, not this read, or a run
      // of blocked SCOPES at the head of the queue could crowd out the
      // non-SCOPES items behind them.
      final eligibleHive = _safeRead(
          (box) => box.values
              .where((item) =>
                  item.retryCount < _maxRetries &&
                  item.isReadyForRetry &&
                  item.isUploadEligible)
              .toList(),
          <ApiQueueItem>[]);

      final eligibleMemory = _memoryQueue
          .where((item) =>
              item.retryCount < _maxRetries &&
              item.isReadyForRetry &&
              item.isUploadEligible)
          .toList();

      // Every item currently held, regardless of retry eligibility: a DISC
      // still climbing the retry ladder has not been delivered, so its
      // SCOPES must wait for it even though the DISC itself is not eligible
      // for this batch.
      final allQueued = [
        ..._safeRead((box) => box.values.toList(), <ApiQueueItem>[]),
        ..._memoryQueue,
      ];

      // Excluded here independently of whether `_dropDisallowedScopesItems`
      // above actually managed to delete anything: a Hive deletion failure
      // (logged there) must not let a disallowed SCOPES item back into the
      // batch, or the custom-API forward that rides the same `pings` list.
      final scopesBlocked = scopesAllowedGetter?.call() == false;
      final advertsBlocked = !_apiService.advertCollectionOffered;
      final eligible = [...eligibleHive, ...eligibleMemory]
          .where((item) =>
              !(scopesBlocked && item.type == 'SCOPES') &&
              !(advertsBlocked && item.type == 'ADVERT'))
          .toList();

      // An outage can leave hundreds of adverts ahead of the last TX.
      // Give pings the first request during bounded session teardown.
      final pingsReady = selectBatchWithScopesDependency(
        eligible: eligible.where((item) => item.type != 'ADVERT').toList(),
        allQueued: allQueued,
        batchSize: _batchSize,
      );
      final adverts = eligible
          .where((item) => item.type == 'ADVERT')
          .take(_batchSize)
          .toList();
      final sendAdverts = pingsReady.isEmpty ||
          (!prioritizePings &&
              adverts.isNotEmpty &&
              eligible.indexOf(adverts.first) <
                  eligible.indexOf(pingsReady.first));
      final batch = _batch;
      final items = batch?.items ?? (sendAdverts ? adverts : pingsReady);
      if (batch != null &&
          items.any((item) =>
              item.type == 'SCOPES' && scopesBlocked ||
              item.type == 'ADVERT' && advertsBlocked)) {
        return;
      }
      if (items.isEmpty) {
        debugLog('[API QUEUE] Upload skipped: no items ready for upload');
        return;
      }
      if (adverts.isNotEmpty && pingsReady.isNotEmpty && !prioritizePings) {
        _schedulePingFlush();
      }

      final hiveItems = items.where((item) => item.isInBox).toList();
      final memoryItems = items.where((item) => !item.isInBox).toList();

      // Convert to API format
      final pings = items.map((item) => item.toApiJson()).toList();

      // Keep radio tags out of diagnostics.
      for (int i = 0; i < items.length; i++) {
        final item = items[i];
        debugLog(
            '[API QUEUE] Item ${i + 1}/${items.length}: type=${item.type}, external_antenna=${item.externalAntenna}');
      }

      final memoryCount = memoryItems.length;
      if (memoryCount > 0) {
        debugLog(
            '[API QUEUE] Uploading ${items.length} items ($memoryCount from memory fallback)...');
      } else {
        debugLog('[API QUEUE] Uploading ${items.length} items...');
      }

      // Attempt upload
      if (revision != _uploadRevision) return;
      if (batch != null) {
        if (memoryItems.isNotEmpty) return;
        _apiService.freezeBatch = (body) async {
          if (revision != _uploadRevision ||
              generation != _generation ||
              batch != _batch) {
            throw const OfflineSaveException();
          }
          final frozen = await batch.freeze(body, items);
          if (revision != _uploadRevision ||
              generation != _generation ||
              batch != _batch) {
            throw const OfflineSaveException();
          }
          return frozen;
        };
        // The journal's own text goes on the wire, never a second encoding.
        _apiService.frozenBatchText = () => batch.text;
        _watch(batch);
      }
      final UploadResult result;
      try {
        result = await _apiService.uploadBatch(pings);
      } finally {
        _apiService.freezeBatch = null;
        _apiService.frozenBatchText = null;
        _unwatch();
      }
      if (revision != _uploadRevision) return;
      // Disconnect or Offline Mode may have saved and cleared this queue
      // while the HTTP request was still in flight.
      if (generation != _generation) return;

      if (result == UploadResult.operationConflict && batch != null) {
        // Hold the rows under their operation. The next pass replays the
        // exact bytes and lets the server's record decide.
        await batch.quarantine();
        if (_reissues >= 2) {
          onPersistenceError?.call(
              'Upload receipt conflict. The queue is held for reconciliation.');
        }
        return;
      }
      if (result == UploadResult.success) {
        // A replay that left SCOPES out (scope discovery withdrawn while the
        // first attempt failed) still deletes them below, since the region
        // no longer takes them, but they were never sent, so they are not
        // counted as uploaded, handed on, or forwarded.
        final strippedScopes = _apiService.lastUploadDroppedScopes > 0;
        // Adverts never count as ping uploads, even on a successful POST.
        final sentItems = items
            .where((item) =>
                item.type != 'ADVERT' &&
                !(strippedScopes && item.type == 'SCOPES'))
            .toList();
        final rejected = _owner == null ? 0 : _apiService.lastUploadRejected;
        final uploadedCount = sentItems.length - rejected;
        // A partial receipt gives a count but no identities. Never guess
        // which tagged items to forward or use for the local map refresh.
        if (rejected > 0) sentItems.removeWhere((item) => item.hasWireTag);
        if (batch != null) {
          await batch.acknowledge();
        } else {
          for (final item in hiveItems) {
            try {
              await item.delete();
            } catch (_) {}
          }
        }
        // Remove successful memory items
        for (final item in memoryItems) {
          _memoryQueue.remove(item);
        }
        if (generation != _generation) return;
        debugLog('[API QUEUE] Upload complete, credited $uploadedCount');
        _reviveFailedItems();
        if (uploadedCount > 0) onUploadSuccess?.call(uploadedCount, sentItems);
        if (sentItems.isNotEmpty) {
          final forwardable = withoutAdvertItems(rejected > 0
              ? pings.where((row) => row['wire_tag'] == null).toList()
              : pings);
          customApiService?.forwardPings(
              strippedScopes || scopesAllowedGetter?.call() == false
                  ? withoutScopesItems(forwardable)
                  : forwardable);
        }
      } else if (result == UploadResult.nonRetryable && batch == null) {
        // Data is permanently invalid — discard
        for (final item in hiveItems) {
          try {
            await item.delete();
          } catch (_) {}
        }
        for (final item in memoryItems) {
          _memoryQueue.remove(item);
        }
        debugWarn(
            '[API QUEUE] Discarded ${items.length} items (non-retryable error)');
      } else if (result == UploadResult.unreachable) {
        // We never got an answer, so this says nothing about the data. Leave
        // retryCount and lastRetryAt alone: spending a retry here meant ~75s
        // out of coverage wrote every queued ping off for good (#437). The
        // flush cadence is the pacing; there is nothing to back off from.
        debugLog(
            '[API QUEUE] Upload deferred: ${items.length} items held, no route to server');
      } else if (result == UploadResult.held) {
        // The server's storm brake is running for this session and named its
        // own wait; the batch never left. Same rule as unreachable: no retry
        // spent, the timer comes back once the hold has run.
        debugLog(
            '[API QUEUE] Upload held: ${items.length} items wait out the server backoff');
      } else {
        // Mark items as retried
        for (final item in hiveItems) {
          item.markRetried();
        }
        // Memory items: update retry fields directly (no Hive save)
        for (final item in memoryItems) {
          item.retryCount++;
          item.lastRetryAt = DateTime.now();
        }
        debugLog(
            '[API QUEUE] Upload FAILED: ${items.length} items marked for retry');
      }

      onQueueUpdated?.call(queueSize);
    } catch (e) {
      if (_owner != null) _apiService.onDriveStorageError?.call();
      debugError('[API QUEUE] Upload exception: ${e.runtimeType}');
      // Retry later
    } finally {
      _isUploading = false;
      final done = _uploadInFlight;
      _uploadInFlight = null;
      if (done != null && !done.isCompleted) done.complete();
    }
  }

  /// True while a batch upload is on the wire.
  bool get isUploading => _isUploading;

  /// Waits for an upload already in flight to finish, for at most [limit].
  /// True when no upload is running by then; false when the bound ran out
  /// with it still on the wire. A caller about to release the session uses
  /// this so a batch POSTed under that session is answered before the server
  /// closes it: the answer to a batch that lands after the close is
  /// `bad_session`, which ends the connection.
  Future<bool> waitForUploadToFinish({
    Duration limit = const Duration(seconds: 15),
  }) async {
    final inFlight = _uploadInFlight;
    if (inFlight == null) return true;
    try {
      await inFlight.future.timeout(limit);
      return true;
    } on TimeoutException {
      debugWarn('[API QUEUE] Upload still in flight after ${limit.inSeconds}s');
      return false;
    }
  }

  /// True while [pauseScheduledUploads] holds the timers.
  bool get scheduledUploadsPaused => _scheduledUploadsPaused;

  /// Holds the scheduled uploads (the periodic batch timer and the
  /// post-enqueue ping flush) without touching the queue, so no timer can
  /// start a batch under a session the caller is about to release. Explicit
  /// uploads ([forceUploadWithHoldWait], [flushQueue]) still run, which is
  /// how a group handoff drains the queue while holding this. Idempotent.
  void pauseScheduledUploads() {
    if (_scheduledUploadsPaused) return;
    _scheduledUploadsPaused = true;
    _batchTimerOwed = _batchTimer != null;
    _pingFlushOwed = _pingFlushTimer?.isActive ?? false;
    _batchTimer?.cancel();
    _batchTimer = null;
    _pingFlushTimer?.cancel();
    _pingFlushTimer = null;
    debugLog('[API QUEUE] Scheduled uploads paused');
  }

  /// Undoes [pauseScheduledUploads]: the batch timer comes back when it was
  /// running at the pause (or was asked for during it), and a ping flush is
  /// scheduled when one was pending or anything was enqueued meanwhile.
  /// Idempotent, and a no-op after [clearOnDisconnect] took the timers down.
  void resumeScheduledUploads() {
    if (!_scheduledUploadsPaused) return;
    _scheduledUploadsPaused = false;
    final restartBatch = _batchTimerOwed;
    final flush = _pingFlushOwed || queueSize > 0 || _rxBuffer.isNotEmpty;
    _batchTimerOwed = false;
    _pingFlushOwed = false;
    if (restartBatch) _startBatchTimer();
    if (flush) _schedulePingFlush();
    debugLog('[API QUEUE] Scheduled uploads resumed'
        '${restartBatch ? ', batch timer restarted' : ''}'
        '${flush ? ', ping flush scheduled' : ''}');
  }

  /// Force upload all queued items
  Future<void> forceUpload() async {
    await _flushRxBuffer();
    await _uploadBatch();
  }

  /// Force upload all queued items immediately
  /// Used during BLE disconnect to ensure all data is uploaded before session release
  Future<void> forceUploadWithHoldWait() async {
    _pingFlushTimer?.cancel();
    await _flushRxBuffer();
    final session = _apiService.sessionId;
    final generation = _generation;
    final before = queueSize;
    await _uploadBatch(prioritizePings: true);
    // A successful mixed flush now takes two requests. Only follow up
    // when there is still an advert and the same session owns the queue.
    if (_generation == generation &&
        _apiService.sessionId == session &&
        queueSize < before &&
        queueSize > 0 &&
        (_memoryQueue.any((item) => item.type == 'ADVERT') ||
            _safeRead((box) => box.values.any((item) => item.type == 'ADVERT'),
                false))) {
      await _uploadBatch(prioritizePings: true);
    }
  }

  /// Clear all queued items
  Future<void> clear() async {
    if (_owner != null) {
      if (_transferring ||
          _terminal ||
          _binds > 0 ||
          _transfers.holds(_owner)) {
        throw const OfflineSaveException();
      }
      _transferring = true;
      _uploadRevision++;
      _bumpGeneration();
      // Captures already waiting in the batching buffer belong to this
      // clear. They are taken out now and put back if the clear fails.
      final buffered = Map.of(_rxBuffer);
      _rxBuffer.clear();
      var cleared = false;
      final earlier = _writers.toList();
      final gate = Completer<void>();
      _clearing = gate.future;
      try {
        await Future.wait(earlier);
        // A transmitted tag still waiting for its queue row was captured
        // before this clear. Settle it without the row, as a discard does.
        final pending = _apiService.reservations.pending;
        if (pending != null) {
          await _apiService.reservations
              .finish(_session!, pending.pingCounter!, null);
        }
        _deferredTag = null;
        final memory = _memoryQueue.toList();
        final batch = _batch ?? LiveBatchJournal(_owner!, _session!, _box!);
        await batch.cancel(onBatchClear);
        cleared = true;
        _memoryQueue.removeWhere(memory.contains);
        // The driver's clear also drops what an earlier drive left
        // unanswered. Nothing else ever removes those rows unasked.
        await EndedBatches.discard(_owner!);
        await _loadEnded(_owner!);
        onQueueUpdated?.call(queueSize);
      } finally {
        if (!cleared) {
          for (final entry in buffered.entries) {
            (_rxBuffer[entry.key] ??= []).insertAll(0, entry.value);
          }
        }
        _clearing = null;
        _transferring = false;
        gate.complete();
      }
      return;
    }
    _bumpGeneration();
    await _safeWrite((box) => box.clear());
    _memoryQueue.clear();
    _rxBuffer.clear();
    onQueueUpdated?.call(0);
  }

  /// Clear queue on disconnect - ALWAYS START FRESH
  /// Called when device disconnects to ensure no stale pings remain
  /// Also stops the batch timer to prevent upload attempts without a session
  Future<void> clearOnDisconnect() async {
    _bumpGeneration();

    // Stop timers to prevent upload attempts without session. A pause still
    // held by a handoff this disconnect superseded is dropped with them, so
    // its resume restarts nothing.
    _batchTimer?.cancel();
    _batchTimer = null;
    _pingFlushTimer?.cancel();
    _pingFlushTimer = null;
    _scheduledUploadsPaused = false;
    _batchTimerOwed = false;
    _pingFlushOwed = false;
    debugLog('[API QUEUE] Timers stopped on disconnect');

    if (_owner != null) {
      await _flushRxBuffer();
      return;
    }
    final count = queueSize + _rxBuffer.length;
    if (count > 0) {
      debugLog(
          '[API QUEUE] Clearing $count items on disconnect (queue: $queueSize, rxBuffer: ${_rxBuffer.length})');
    }
    await _safeWrite((box) => box.clear());
    _memoryQueue.clear();
    _rxBuffer.clear();
    onQueueUpdated?.call(0);
  }

  /// Clear queue before connecting - ALWAYS START FRESH
  /// Called before establishing a new connection
  /// Also restarts the batch timer if it was stopped
  Future<void> clearBeforeConnect() async {
    if (_apiService.bindDrive != null) {
      if (_batchTimer == null) _startBatchTimer();
      return;
    }
    _bumpGeneration();
    final count = queueSize + _rxBuffer.length;
    if (count > 0) {
      debugLog('[API QUEUE] Clearing $count stale items before connect');
    }
    await _safeWrite((box) => box.clear());
    _memoryQueue.clear();
    _rxBuffer.clear();
    onQueueUpdated?.call(0);

    // Restart batch timer if it was stopped
    if (_batchTimer == null) {
      debugLog('[API QUEUE] Restarting batch timer on connect');
      _startBatchTimer();
    }
  }

  /// Put items the retry ladder has written off back in the running.
  ///
  /// Called after a successful upload, which is the only proof we have that the
  /// server is reachable and answering. Without it [_maxRetries] is a one-way
  /// door: nothing resets the counter, so a written-off ping sat in Hive
  /// forever, never uploaded and never surfaced (#437).
  ///
  /// Only items past the ladder are touched. Anything still climbing it is
  /// mid-backoff for a reason the server gave us, and is left alone.
  void _reviveFailedItems() {
    final stranded = failedItems;
    if (stranded.isEmpty) return;

    for (final item in stranded) {
      item.retryCount = 0;
      item.lastRetryAt = null;
      if (item.isInBox) {
        try {
          item.save();
        } catch (_) {}
      }
    }
    debugLog('[API QUEUE] Revived ${stranded.length} items the retry ladder '
        'had written off');
  }

  /// Every item currently held, Hive and memory alike.
  ///
  /// Exists so tests can set an item's retry state directly instead of spending
  /// 31 seconds of real time climbing the backoff ladder to reach it.
  @visibleForTesting
  List<ApiQueueItem> get heldItems => [
        ..._safeRead((box) => box.values.toList(), <ApiQueueItem>[]),
        ..._memoryQueue,
      ];

  /// Direct access to the underlying Hive box.
  ///
  /// Exists so a test can force the "box unavailable" path for exactly one
  /// write (set to null, enqueue, then restore) without going through the
  /// real recovery flow, which deletes the box from disk and would destroy
  /// items a test already committed to it. Production code never reads or
  /// writes this; it always goes through [_box].
  @visibleForTesting
  Box<ApiQueueItem>? get testBox => _box;
  @visibleForTesting
  set testBox(Box<ApiQueueItem>? box) => _box = box;

  /// Get failed items (exceeded max retries)
  List<ApiQueueItem> get failedItems {
    final hiveItems = _safeRead(
      (box) =>
          box.values.where((item) => item.retryCount >= _maxRetries).toList(),
      <ApiQueueItem>[],
    );
    final memoryItems =
        _memoryQueue.where((item) => item.retryCount >= _maxRetries).toList();
    return [...hiveItems, ...memoryItems];
  }

  /// Get a snapshot of accumulated offline pings without clearing.
  /// Used for periodic auto-saves to persist data without losing the in-memory accumulator.
  List<Map<String, dynamic>> getOfflinePingsSnapshot() {
    return List<Map<String, dynamic>>.from(_offlinePings);
  }

  /// A write may finish after a new row arrives or a different drive starts.
  void acknowledgeOfflinePings(List<Map<String, dynamic>> saved) {
    if (saved.isNotEmpty &&
        _offlinePings.length >= saved.length &&
        identical(_offlinePings.first, saved.first)) {
      _offlinePings.removeRange(0, saved.length);
    }
  }

  /// Get accumulated offline pings and clear the accumulator
  /// Returns the list of ping JSON objects collected during offline session
  List<Map<String, dynamic>> getAndClearOfflinePings() {
    final pings = List<Map<String, dynamic>>.from(_offlinePings);
    _offlinePings.clear();
    return pings;
  }

  /// Clear offline pings without returning them
  void clearOfflinePings() {
    _offlinePings.clear();
  }

  /// Drop every queued item whose wire tag can no longer be validated.
  ///
  /// A wire tag only re-derives under the session that minted it: the server
  /// recomputes it from the session_id the batch is POSTed under and skips the
  /// entry entirely on a mismatch, while still returning success, so the app
  /// prunes the item as uploaded and the TX ping is lost with no error
  /// anywhere (`wardrive-api.php`, action=wire_tag_mismatch).
  ///
  /// Call this whenever the session id changes underneath a preserved queue.
  /// Every item queued at that moment was necessarily minted under the old
  /// session (anything minted under the new one is enqueued afterwards), so
  /// dropping all tagged items is exact and needs no per-item bookkeeping.
  ///
  /// Auto-reconnect is the path that matters: it deliberately preserves the
  /// queue, and /auth only reuses a session while it is status=1 and
  /// unexpired. Otherwise a fresh session_id comes back and everything
  /// already queued is stale.
  ///
  /// Dropping rather than un-tagging is deliberate. Re-minting under the new
  /// session would claim a tag that never went out on the air. Stripping the
  /// tag sends the ping down the server coords path, where hours (or just a
  /// reconnect) later there is no status-4 WAIT row to join, so it inserts as
  /// DEAD(3) and renders a GREY "dead" cell for a ping that was actually
  /// heard. At roughly 0.2% of TX pings, an honest drop beats a misleading
  /// map.
  Future<void> dropStaleTaggedItems() async {
    final staleHive = _safeRead(
      (box) => box.values.where((i) => i.hasWireTag).toList(),
      <ApiQueueItem>[],
    );
    for (final item in staleHive) {
      try {
        await item.delete();
      } catch (e) {
        debugError('[API QUEUE] Failed to drop stale tagged item: $e');
      }
    }

    final beforeMemory = _memoryQueue.length;
    _memoryQueue.removeWhere((i) => i.hasWireTag);
    final dropped = staleHive.length + (beforeMemory - _memoryQueue.length);

    if (dropped > 0) {
      debugWarn(
          '[API QUEUE] Session changed: dropped $dropped queued TX ping(s) whose wire tag '
          'was minted under the old session (undeliverable)');
      onQueueUpdated?.call(queueSize);
    }
  }

  /// Extract all queued items as API JSON without clearing the queue.
  /// Used to preserve data before session-expiry disconnect.
  ///
  /// Tagged TX pings are left OUT of the snapshot. It is bound for offline
  /// storage and gets re-uploaded under a brand new `offline-YYYYMMDD-NNNN`
  /// session, where the tag cannot re-derive: the server would skip the row
  /// while still reporting success, so the ping is lost either way. Preserving
  /// it only buys a wire_tag_mismatch warn. RX/DISC/TRACE carry no tag and are
  /// preserved exactly as before.
  Future<List<Map<String, dynamic>>> extractAllAsJson() async =>
      (await disconnectSnapshot()).pending;

  /// Count excluded TX and collect replayable rows from the same queue snapshot.
  Future<({List<Map<String, dynamic>> pending, int tagged})>
      disconnectSnapshot() async {
    if (_batch != null) await _batch!.settle(_box!);
    await _retryTagTransfer();
    await _flushRxBuffer();
    final hiveItems = _owner == null
        ? _safeRead(
            (box) => box.values.toList(),
            <ApiQueueItem>[],
          )
        : _box!.values.toList();

    final allItems = [...hiveItems, ..._memoryQueue];

    final deliverable = allItems.where((i) => !i.hasWireTag).toList();
    final skipped = allItems.length - deliverable.length;
    if (skipped > 0) {
      debugWarn(
          '[API QUEUE] Preserving offline: skipped $skipped tagged TX ping(s) that no '
          'offline session could upload (kept ${deliverable.length} untagged item(s))');
    }

    // Hive-then-memory concatenation order says nothing about which item's
    // DISC counterpart went out first, so every SCOPES row is moved after
    // every other row here (a stable partition): the server records a
    // batch's DISC-heard keys before it checks any SCOPES in it, and this
    // snapshot becomes a fresh offline session that re-uploads in chunks.
    return (
      pending: _owner != null
          ? deliverable.map((item) => item.toApiJson()).toList()
          : orderDiscBeforeScopes(
              deliverable.map((item) => item.toApiJson()).toList()),
      tagged: skipped,
    );
  }

  /// Dispose of resources
  void dispose() {
    _batchTimer?.cancel();
    _pingFlushTimer?.cancel();
    _networkStateSubscription?.cancel();
    _box?.close();
  }
}
