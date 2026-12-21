import 'dart:convert';

import 'package:hive/hive.dart';

import '../../models/api_queue_item.dart';
import '../offline_session_service.dart';
import '../server_config.dart';
import 'models.dart';

/// One batch that may have reached the server and was never answered before
/// its drive ended.
class EndedBatch {
  EndedBatch._(this._entry);
  final Map<String, dynamic> _entry;

  String get owner => _entry['owner'] as String;
  String get session => _entry['session'] as String;
  String get operation => _entry['op'] as String;

  /// The exact logical bytes that were sent.
  String get text => _entry['body'] as String;

  /// Wall clock milliseconds when the first request was about to leave. The
  /// session cannot have ended before that.
  int get sentAt => _entry['sent'] as int? ?? 0;

  /// The key generation the first request was signed under.
  int? get generation => _entry['generation'] as int?;

  /// How many observations the batch carried.
  int get rows => _entry['rows'] as int;

  List<Map<String, dynamic>> data() => [
        for (final row in authJsonObject(text)['data'] as List)
          Map<String, dynamic>.from(row as Map)
      ];
}

/// Batches that were sent and never answered before their drive ended. Each
/// keeps its exact bytes, operation ID and rows apart from the live queue,
/// so nothing uploads, stages or clears them by accident. Only the server's
/// record for the original session and operation settles one: a recorded
/// result removes it, a verdict that nothing was committed returns its
/// untagged rows to the queue. Until then the rows stay here, unless the
/// record can never be read again: then the batch is dropped.
abstract final class EndedBatches {
  /// The server keeps a batch result for 90 days after its session ended.
  static const recordLifetime = Duration(days: 90);

  static Future<Box<String>> _entries() =>
      Hive.openBox<String>('drive_ended_v1', crashRecovery: false);

  /// Whether the store was read since the app started.
  static bool get opened => Hive.isBoxOpen('drive_ended_v1');

  static Future<Box<ApiQueueItem>> _rows(String owner) =>
      Hive.openBox<ApiQueueItem>('ended_$owner', crashRecovery: false);

  static String _key(String owner, String operation) => '$owner|$operation';
  static String _row(String operation, int index) => '$operation|$index';

  static bool _matches(ApiQueueItem? item, Object? row) =>
      item != null && jsonEncode(item.toApiJson()) == jsonEncode(row);

  /// Moves the rows of a journal [entry] out of [source]. Every step can be
  /// repeated after an interruption: the copy is durable before the entry,
  /// and the entry before the live rows are removed.
  static Future<void> park(
      Map<String, dynamic> entry, Box<ApiQueueItem> source) async {
    final owner = entry['owner'] as String;
    final operation = entry['op'] as String;
    final keys = entry['keys'] as List;
    final data = authJsonObject(entry['body'] as String)['data'] as List;
    if (keys.length != data.length) throw const OfflineSaveException();
    final entries = await _entries();
    if (!entries.containsKey(_key(owner, operation))) {
      final rows = await _rows(owner);
      for (var i = 0; i < keys.length; i++) {
        final item = source.get(keys[i]);
        if (_matches(item, data[i])) {
          await rows.put(_row(operation, i), item!.copy());
        }
      }
      await rows.flush();
      await entries.put(
          _key(owner, operation),
          jsonEncode({
            'owner': owner,
            'audience': entry['audience'],
            'session': entry['session'],
            'body': entry['body'],
            'op': operation,
            'rows': data.length,
            'sent': entry['sent'],
            'generation': entry['generation'],
            'identity': entry['identity'],
          }));
      await entries.flush();
    }
    await source.deleteAll([
      for (var i = 0; i < keys.length; i++)
        if (_matches(source.get(keys[i]), data[i])) keys[i]
    ]);
    await source.flush();
  }

  /// Whether [operation] of [owner] was already moved here.
  static Future<bool> holds(String owner, String operation) async =>
      (await _entries()).containsKey(_key(owner, operation));

  static Iterable<Map<String, dynamic>> _all(Box<String> entries) sync* {
    for (final text in entries.values) {
      final entry = authJsonObject(text).cast<String, dynamic>();
      if (entry['audience'] == ServerConfig.siteUrl) yield entry;
    }
  }

  /// A decision was already written for [entry]: its rows go back to the
  /// queue or are dropped, and no answer of the server is awaited for it.
  static bool _decided(Map<String, dynamic> entry) =>
      entry['released'] == true || entry['dropped'] == true;

  /// The unanswered batches of [owner] on the selected server.
  static Future<List<EndedBatch>> of(String owner) async => [
        for (final entry in _all(await _entries()))
          if (entry['owner'] == owner && !_decided(entry)) EndedBatch._(entry)
      ];

  /// How many observations still wait here for the server's record, on the
  /// selected server and for any owner.
  static Future<int> count() async {
    var total = 0;
    for (final entry in _all(await _entries())) {
      if (!_decided(entry)) total += entry['rows'] as int;
    }
    return total;
  }

  /// Whether the server's record for [entry] can never be read again: the
  /// batch was sent [recordLifetime] ago or more, under another key
  /// generation, or for another installation, method or approval than
  /// [enrolled]. The server answers for a result only to the same account,
  /// approval and key generation, and forgets it after that time. A mark
  /// that was never written cannot be matched either. With [enrolled]
  /// unknown only the age counts, and a clock that reads earlier than the
  /// send proves no age at all.
  static bool _unknowable(Map<String, dynamic> entry, int now,
      ({String identity, int generation})? enrolled) {
    final sent = entry['sent'];
    if (sent is! int || now - sent >= recordLifetime.inMilliseconds) {
      return true;
    }
    if (enrolled == null) return false;
    return entry['generation'] != enrolled.generation ||
        entry['identity'] != enrolled.identity;
  }

  /// Drops every batch on the selected server whose record can never be
  /// read again, and finishes a drop that was interrupted. The decision is
  /// written first, then the rows of that operation are removed, then the
  /// entry, so every step can be repeated. Nothing else is touched: not
  /// the live queue, not another operation and not a saved recording.
  /// Returns how many batches and observations were dropped.
  static Future<({int batches, int rows})> dropUnknowable(
      int now, ({String identity, int generation})? enrolled) async {
    final entries = await _entries();
    var batches = 0;
    var total = 0;
    for (final entry in _all(entries).toList()) {
      if (entry['released'] == true) continue;
      if (entry['dropped'] != true && !_unknowable(entry, now, enrolled)) {
        continue;
      }
      final owner = entry['owner'] as String;
      final operation = entry['op'] as String;
      final count = entry['rows'] as int;
      if (entry['dropped'] != true) {
        await entries.put(
            _key(owner, operation), jsonEncode({...entry, 'dropped': true}));
        await entries.flush();
      }
      final rows = await _rows(owner);
      await rows
          .deleteAll([for (var i = 0; i < count; i++) _row(operation, i)]);
      await rows.flush();
      await entries.delete(_key(owner, operation));
      await entries.flush();
      batches++;
      total += count;
    }
    return (batches: batches, rows: total);
  }

  /// The server holds a result for [batch]. It is forgotten before its rows
  /// are handed back, so an interruption can never credit it twice.
  static Future<List<ApiQueueItem>> settle(EndedBatch batch) async {
    final entries = await _entries();
    final rows = await _rows(batch.owner);
    final keys = [
      for (var i = 0; i < batch.rows; i++) _row(batch.operation, i)
    ];
    final items = [
      for (final key in keys)
        if (rows.get(key) case final item?) item.copy()
    ];
    await entries.delete(_key(batch.owner, batch.operation));
    await entries.flush();
    await rows.deleteAll(keys);
    await rows.flush();
    return items;
  }

  /// The server holds nothing for [batch]. Its untagged rows return to
  /// [live] for a new operation. A transmission tagged under the ended
  /// session can never be sent under another one and is dropped. Returns
  /// how many rows went back.
  static Future<int> release(EndedBatch batch, Box<ApiQueueItem> live) async {
    final entries = await _entries();
    final decided = {...batch._entry, 'released': true};
    await entries.put(_key(batch.owner, batch.operation), jsonEncode(decided));
    await entries.flush();
    return _restore(decided, live);
  }

  static Future<int> _restore(
      Map<String, dynamic> entry, Box<ApiQueueItem> live) async {
    final owner = entry['owner'] as String;
    final operation = entry['op'] as String;
    final rows = await _rows(owner);
    final keys = <String>[];
    var restored = 0;
    for (var i = 0; i < (entry['rows'] as int); i++) {
      final key = _row(operation, i);
      keys.add(key);
      final item = rows.get(key);
      if (item == null || item.hasWireTag) continue;
      // The same address every time, so a repeat adds nothing twice.
      final target = 'ended|$key';
      if (!live.containsKey(target)) await live.put(target, item.copy());
      restored++;
    }
    await live.flush();
    final entries = await _entries();
    await entries.delete(_key(owner, operation));
    await entries.flush();
    await rows.deleteAll(keys);
    await rows.flush();
    return restored;
  }

  /// Completes a release that was decided and then interrupted. Call this
  /// before anything reads or stages the rows of [live].
  static Future<void> finishReleases(
      String owner, Box<ApiQueueItem> live) async {
    final entries = await _entries();
    for (final entry in _all(entries).toList()) {
      if (entry['owner'] == owner && entry['released'] == true) {
        await _restore(entry, live);
      }
    }
  }

  /// Drops what is held for [owner]: all of it when the driver clears the
  /// queue, or one [session] that the server ended for standing still.
  static Future<void> discard(String owner, [String? session]) async {
    final entries = await _entries();
    final rows = await _rows(owner);
    for (final entry in _all(entries).toList()) {
      if (entry['owner'] != owner ||
          session != null && entry['session'] != session) {
        continue;
      }
      final operation = entry['op'] as String;
      await entries.delete(_key(owner, operation));
      await rows.deleteAll([
        for (var i = 0; i < (entry['rows'] as int); i++) _row(operation, i)
      ]);
    }
    await entries.flush();
    await rows.flush();
  }
}
