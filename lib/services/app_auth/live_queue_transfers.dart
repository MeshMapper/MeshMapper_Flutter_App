import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:hive/hive.dart';

import '../../models/api_queue_item.dart';
import '../offline_session_service.dart';
import '../server_config.dart';
import 'tag_reservations.dart';
import 'ended_batches.dart';
import 'live_batch_journal.dart';
import 'models.dart';

/// One immutable handoff per signed live queue. A manual copy stays hidden
/// until the corresponding rows have been acknowledged in the source box.
/// Replaying a marker after either write is safe, including across restart.
class LiveQueueTransfers {
  final _pending = <String>{};
  final _unflushed = <String, String>{};
  // A terminal decision has its own key. A transfer already deleting its
  // normal marker can never erase this decision with that deletion.
  static const _discardPrefix = 'discard:';
  final _discard = <String, String>{};
  final _copies = <(String, String), Set<String>>{};
  OfflineSessionService? _destination;
  bool get pending => _pending.isNotEmpty;
  bool holds(String? owner) => _pending.contains(owner);
  Future<void> _tail = Future.value();

  Future<void> Function()? beforeAck;

  Future<Box<String>> _journal() =>
      Hive.openBox<String>('drive_transfers_v1', crashRecovery: false);

  Future<T> _serial<T>(Future<T> Function() run) {
    final next = _tail.then((_) => run());
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<Box<String>> _openings() =>
      Hive.openBox<String>('drive_openings_v1', crashRecovery: false);

  // A disconnect can arrive after rotation or a change of account. Sign
  // the opening at admission, while this owner still has the original K.
  Future<void> bind(
      String owner,
      String id,
      Map<String, dynamic> metadata,
      Box<ApiQueueItem> box,
      OfflineSessionService destination,
      bool Function() current) async {
    final openings = await _openings();
    final radio = metadata['devicePublicKey'];
    for (final prior in openings.keys.cast<String>().toList()) {
      final saved =
          authJsonObject(openings.get(prior)!).cast<String, dynamic>();
      if (prior == owner ||
          !ServerConfig.ownsRecord(saved['server']) ||
          saved['metadata']['devicePublicKey'] != radio) {
        continue;
      }
      // A different owner cannot inherit the old radio's live queue.
      if (!current()) throw const OfflineSaveException();
      await checkAvailable(prior);
      final source =
          await Hive.openBox<ApiQueueItem>('live_$prior', crashRecovery: false);
      if (source.isEmpty) continue;
      final session = saved['session'] as String;
      final batch = LiveBatchJournal(prior, session, source);
      await batch.recover();
      await EndedBatches.finishReleases(prior, source);
      // A batch that may be on the server stays with the owner who sent
      // it. Only that owner can read its record, so these rows are neither
      // offered for a manual upload nor sent by anyone else.
      if (batch.held) await batch.park();
      if (source.isEmpty) continue;
      if (!current()) throw const OfflineSaveException();
      await stage(
          prior,
          session,
          source,
          [
            for (final item in source.values)
              if (item.recordingRow() case final row?) row
          ],
          saved['metadata'],
          destination);
    }
    if (!current()) throw const OfflineSaveException();
    final old = openings.get(owner);
    final entry = old != null && box.isNotEmpty
        ? authJsonObject(old).cast<String, dynamic>()
        : <String, dynamic>{
            'metadata': metadata,
            'server': ServerConfig.recordTag,
            'created': DateTime.now().toUtc().toIso8601String(),
            'owner': owner
          };
    if (entry['owner'] != owner ||
        !ServerConfig.ownsRecord(entry['server']) ||
        entry['metadata']['devicePublicKey'] != radio) {
      throw const OfflineSaveException();
    }
    entry['session'] = id;
    Future<void> persist(Map<String, dynamic> draft) async {
      if (!current()) throw const OfflineSaveException();
      entry['reservation'] = draft;
      await openings.put(owner, jsonEncode(entry));
      await openings.flush();
    }

    if (entry['reservation']?['stage'] == 'capturing') {
      await persist(entry['reservation']);
    } else {
      await destination.prepareLive(entry['metadata'],
          DateTime.parse(entry['created']), entry['reservation'], persist);
    }
  }

  Future<void> checkAvailable(String owner) async {
    if (holds(owner)) throw const OfflineSaveException();
    await _tail;
    final journal = await _journal();
    if (holds(owner) ||
        journal.containsKey(owner) ||
        journal.containsKey('$_discardPrefix$owner')) {
      _pending.add(owner);
      throw const OfflineSaveException();
    }
  }

  String _digest(ApiQueueItem row) =>
      sha256.convert(utf8.encode(jsonEncode(row.toApiJson()))).toString();

  Future<void> stage(
      String owner,
      String session,
      Box<ApiQueueItem> box,
      List<Map<String, dynamic>> rows,
      Map<String, dynamic> metadata,
      OfflineSessionService destination) {
    if (holds(owner)) throw const OfflineSaveException();
    final id = mappingOperationId();
    _destination = destination;
    (_copies[(owner, session)] ??= <String>{}).add(id);
    final openings = destination.signed && Hive.isBoxOpen('drive_openings_v1')
        ? Hive.box<String>('drive_openings_v1')
        : null;
    final saved = openings?.get(owner);
    final capture =
        saved == null ? null : authJsonObject(saved).cast<String, dynamic>();
    if (destination.signed && capture == null) {
      throw const OfflineSaveException();
    }
    if (capture != null &&
        (capture['owner'] != owner ||
            capture['session'] != session ||
            !ServerConfig.ownsRecord(capture['server']))) {
      throw const OfflineSaveException();
    }
    final contents = jsonEncode({
      'id': id,
      'server': ServerConfig.recordTag,
      'session': session,
      'created':
          capture?['created'] ?? DateTime.now().toUtc().toIso8601String(),
      'source': [
        for (final item in box.values) [item.key, _digest(item)]
      ],
      'rows': rows,
      'metadata': capture?['metadata'] ?? metadata,
      if (capture != null) 'reservation': capture['reservation'],
    });
    _pending.add(owner);
    _unflushed[owner] = contents;
    return _serial(() async {
      final journal = await _journal();
      await _store(owner, contents, journal);
      await _finish(owner, contents, journal, destination);
    });
  }

  Future<void> _store(
      String owner, String contents, Box<String> journal) async {
    final prior = journal.get(owner);
    if (prior != null && prior != contents) throw const OfflineSaveException();
    await journal.put(owner, contents);
    await journal.flush();
    _unflushed.remove(owner);
  }

  /// Fence publication synchronously, then persist the refusal independently
  /// of a save that may still be blocked in the serialized transfer lane.
  Future<void> discard(
      String owner, String session, Future<void> Function() drain) async {
    final ids = _copies[(owner, session)] ?? <String>{};
    for (final id in ids) {
      _destination?.holdTransfer(id);
    }
    final contents = jsonEncode({
      'server': ServerConfig.recordTag,
      'session': session,
      'ids': ids.toList(),
    });
    _discard[owner] = contents;
    _pending.add(owner);
    try {
      final journal = await _journal();
      await journal.put('$_discardPrefix$owner', contents);
      await journal.flush();
    } finally {
      await drain();
    }
    await _serial(
        () async => _finishDiscard(owner, await _journal(), _destination));
  }

  Future<void> _finishDiscard(String owner, Box<String> journal,
      OfflineSessionService? destination) async {
    final marker = jsonDecode(_discard[owner]!) as Map;
    if (!ServerConfig.ownsRecord(marker['server'])) {
      throw const OfflineSaveException();
    }
    final session = marker['session'] as String;
    final ids = (marker['ids'] as List).cast<String>().toSet();
    final contents = journal.get(owner) ?? _unflushed[owner];
    if (contents != null) {
      final transfer = jsonDecode(contents) as Map;
      if (transfer['session'] != session ||
          transfer['server'] != marker['server']) {
        throw const OfflineSaveException();
      }
      ids.add(transfer['id']);
    }
    _pending.add(owner);
    for (final id in ids) {
      destination?.holdTransfer(id);
    }
    final source =
        await Hive.openBox<ApiQueueItem>('live_$owner', crashRecovery: false);
    await source.clear();
    await source.flush();
    await LiveBatchJournal.clear(owner);
    // A batch of this session that was kept back is part of the discard.
    await EndedBatches.discard(owner, session);
    final openings = await _openings();
    await openings.delete(owner);
    await openings.flush();
    if (ids.isNotEmpty) {
      if (destination == null) throw const OfflineSaveException();
      await destination.discardTransfers(ids);
    }
    // Keep the terminal marker until both stores are durable.
    await journal.delete(owner);
    await journal.flush();
    _unflushed.remove(owner);
    await journal.delete('$_discardPrefix$owner');
    await journal.flush();
    _discard.remove(owner);
    _copies.remove((owner, session));
    _pending.remove(owner);
    for (final id in ids) {
      destination?.releaseTransfer(id);
    }
  }

  Future<void> recover(OfflineSessionService destination) => _serial(() async {
        _destination = destination;
        final journal = await _journal();
        for (final entry in _discard.entries.toList()) {
          await journal.put('$_discardPrefix${entry.key}', entry.value);
          await journal.flush();
        }
        final keys = journal.keys
            .cast<String>()
            .where((key) => key.startsWith(_discardPrefix))
            .toList();
        for (final key in keys) {
          final contents = journal.get(key)!;
          final marker = jsonDecode(contents) as Map;
          if (!ServerConfig.ownsRecord(marker['server'])) continue;
          final owner = key.substring(_discardPrefix.length);
          _discard[owner] = contents;
          _pending.add(owner);
          for (final id in marker['ids'] as List) {
            destination.holdTransfer(id);
          }
        }
        for (final owner in _discard.keys.toList()) {
          await _finishDiscard(owner, journal, destination);
        }
        for (final entry in _unflushed.entries.toList()) {
          await _store(entry.key, entry.value, journal);
        }
        final ready = <String, String>{};
        for (final key in journal.keys.cast<String>().toList()) {
          if (key.startsWith(_discardPrefix)) continue;
          final contents = journal.get(key)!;
          final marker = jsonDecode(contents) as Map;
          if (!ServerConfig.ownsRecord(marker['server'])) continue;
          _pending.add(key);
          destination.holdTransfer(marker['id']);
          ready[key] = contents;
        }
        for (final entry in ready.entries) {
          await _finish(entry.key, entry.value, journal, destination);
        }
      });

  Future<void> _finish(String owner, String contents, Box<String> journal,
      OfflineSessionService destination) async {
    final marker = jsonDecode(contents) as Map;
    if (!ServerConfig.ownsRecord(marker['server'])) {
      throw const OfflineSaveException();
    }
    void checkCurrent() {
      if (_discard.containsKey(owner)) throw const OfflineSaveException();
    }

    checkCurrent();
    final id = marker['id'] as String;
    (_copies[(owner, marker['session'] as String)] ??= <String>{}).add(id);
    final rows = (marker['rows'] as List).cast<Map<String, dynamic>>();
    final meta = marker['metadata'] as Map;
    destination.holdTransfer(id);
    final source =
        await Hive.openBox<ApiQueueItem>('live_$owner', crashRecovery: false);
    final keys = <dynamic>{};
    final untagged = <Map<String, dynamic>>[];
    for (final pair in marker['source'] as List) {
      final item = source.get(pair[0]);
      if (item == null) continue;
      if (_digest(item) != pair[1]) throw const OfflineSaveException();
      keys.add(pair[0]);
      if (item.recordingRow() case final row?) untagged.add(row);
    }
    if (keys.length == (marker['source'] as List).length) {
      // A marker from a released queue may have grouped DISC and SCOPES.
      // Verify the full multiset as well as the individual source digests.
      final actual = untagged.map(jsonEncode).toList()..sort();
      final saved = rows.map(jsonEncode).toList()..sort();
      if (jsonEncode(actual) != jsonEncode(saved)) {
        throw const OfflineSaveException();
      }
    }
    if (rows.isNotEmpty) {
      await destination.saveSession(rows,
          transferId: id,
          transferOwner: owner,
          verifiedMarker: keys.length == (marker['source'] as List).length
              ? authDigest(utf8.encode('$owner\n$contents'))
              : null,
          reservation: marker['reservation'],
          transferTime: DateTime.parse(marker['created']),
          devicePublicKey: meta['devicePublicKey'],
          deviceName: meta['deviceName'],
          contactUri: meta['contactUri'],
          radioConfig: meta['radioConfig'],
          deviceModel: meta['deviceModel'],
          powerLevel: meta['powerLevel'],
          appVersion: meta['appVersion']);
    }
    checkCurrent();
    await beforeAck?.call();
    checkCurrent();
    for (final pair in marker['source'] as List) {
      final item = source.get(pair[0]);
      if (keys.contains(pair[0]) &&
          (item == null || _digest(item) != pair[1])) {
        throw const OfflineSaveException();
      }
    }
    checkCurrent();
    await source.deleteAll(keys);
    await source.flush();
    await LiveBatchJournal.clear(owner);
    final openings = await _openings();
    await openings.delete(owner);
    await openings.flush();
    // A failed final flush can leave the deletion visible only in
    // memory. Replay the same idempotent marker on the next retry.
    _unflushed[owner] = contents;
    await journal.delete(owner);
    await journal.flush();
    checkCurrent();
    _unflushed.remove(owner);
    _pending.remove(owner);
    destination.releaseTransfer(id);
  }
}
