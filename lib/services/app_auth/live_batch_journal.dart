import 'dart:convert';

import 'package:hive/hive.dart';

import '../../models/api_queue_item.dart';
import '../offline_session_service.dart';
import '../server_config.dart';
import 'ended_batches.dart';
import 'models.dart';

/// Only one batch at a time owns rows in an authenticated queue. Flush the
/// exact logical bytes before dispatch and the success before source deletion.
class LiveBatchJournal {
  LiveBatchJournal(this.owner, this.session, this.source);
  final String owner;
  final String session;
  final Box<ApiQueueItem> source;

  static Future<Box<String>> _open() =>
      Hive.openBox<String>('drive_batches_v1', crashRecovery: false);

  static Future<void> clear(String owner) async {
    final box = await _open();
    await box.delete(owner);
    await box.flush();
  }

  Map<String, dynamic>? _entry;
  List<ApiQueueItem>? items;

  Future<void> _tail = Future.value();
  bool get conflicted => _entry?['conflict'] == true;

  /// The exact logical bytes of the frozen batch, as first written.
  String? get text => _entry?['body'] as String?;

  /// A frozen batch with no decision yet. It is written before anything is
  /// sent, so on its own it says nothing about the server.
  bool get unsettled =>
      text != null && _entry?.containsKey('remove') != true;

  /// A request for this batch may have left the phone.
  bool get sent => _entry?['sent'] != null;

  /// How many observations the frozen batch carries.
  int get size => (_entry?['keys'] as List?)?.length ?? 0;

  /// The batch may be on the server: it left the phone and was never
  /// answered, or it was answered with a conflict. Its rows belong to that
  /// operation until the server's own record says otherwise.
  bool get held => unsettled && (sent || conflicted);

  /// Call before a request for the frozen batch is handed to the network,
  /// never after. Records the time, the key [generation] it is signed under
  /// and the installation [identity] it is sent for. True when this is the
  /// first request that may leave.
  Future<bool> leaving(int generation, String identity, int now) =>
      _serial(() async {
        final entry = _entry;
        if (entry == null || !unsettled) throw const OfflineSaveException();
        if (entry['sent'] != null) return false;
        await _decide({
          ...entry,
          'sent': now,
          'generation': generation,
          'identity': identity
        });
        return true;
      });

  /// The one request recorded by [leaving] could not open a connection, so
  /// nothing was written to the network and the batch never left.
  Future<void> stayed() => _serial(() async {
        final entry = _entry;
        if (entry == null || !unsettled || !sent || conflicted) return;
        await _decide({...entry}
          ..remove('sent')
          ..remove('generation')
          ..remove('identity'));
      });

  /// The drive is over and the batch may be on the server. Its rows leave
  /// the live queue and wait for the server's record of this operation.
  Future<void> park() => _serial(() async {
        final entry = _entry;
        if (entry == null || !held) throw const OfflineSaveException();
        await EndedBatches.park(entry, source);
        await clear(owner);
        _entry = null;
        items = null;
      });

  /// The saved request, decoded, for an exact replay under its original
  /// operation ID.
  Map<String, dynamic> saved() =>
      authJsonObject(text!).cast<String, dynamic>();

  /// The batch never left the phone, or the server answered that it holds
  /// no result for these bytes under this operation and wrote nothing for
  /// them. Their rows stay in place for a new operation.
  Future<void> release() => _serial(() async {
        if (!unsettled) throw const OfflineSaveException();
        await clear(owner);
        _entry = null;
        items = null;
      });

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  // Keep a decision in memory as well as in the journal. A failed source
  // deletion must never put an acknowledged operation back on the wire.
  Future<void> _decide(Map<String, dynamic> entry) async {
    _entry = entry;
    // A held conflict keeps its rows in view for the eventual credit.
    if (entry.containsKey('remove')) items = null;
    final box = await _open();
    await box.put(owner, jsonEncode(entry));
    await box.flush();
  }

  static String _digest(ApiQueueItem row) =>
      authDigest(utf8.encode(jsonEncode(row.toApiJson())));

  Future<void> _finish(Box<ApiQueueItem> rows, Map<String, dynamic> entry,
      [Future<void> Function(bool)? interrupt]) async {
    final keys = <dynamic>{};
    for (final pair in entry['remove'] as List) {
      final item = rows.get(pair[0]);
      if (item != null) {
        if (_digest(item) != pair[1]) throw const OfflineSaveException();
        keys.add(pair[0]);
      }
    }
    await interrupt?.call(false);
    await rows.deleteAll(keys);
    await rows.flush();
    await interrupt?.call(true);
    await clear(owner);
    _entry = null;
    items = null;
  }

  Future<void> settle(Box<ApiQueueItem> rows) => _serial(() async {
        final entry = _entry;
        if (entry == null || !entry.containsKey('remove') && !conflicted) {
          return;
        }
        await _decide(entry);
        if (!conflicted) await _finish(rows, entry);
      });

  Future<void> cancel(Future<void> Function(bool)? interrupt) {
    // Snapshot synchronously. A later enqueue belongs to the next batch.
    final remove = [
      for (final item in source.values) [item.key, _digest(item)]
    ];
    return _serial(() async {
      final decision = <String, dynamic>{
        'owner': owner,
        'session': session,
        'audience': ServerConfig.siteUrl,
        'cancelled': true,
        'remove': remove,
      };
      await source.flush();
      await _decide(decision);
      await _finish(source, decision, interrupt);
    });
  }

  Future<void> quarantine() => _serial(() async {
        await _decide({..._entry!, 'conflict': true});
      });

  Future<void> recover() async {
    final box = await _open();
    final text = box.get(owner);
    if (text == null) return;
    final entry = authJsonObject(text).cast<String, dynamic>();
    if (entry['owner'] != owner || entry['audience'] != ServerConfig.siteUrl) {
      throw const OfflineSaveException();
    }
    if (entry['cancelled'] == true) {
      await _finish(source, entry);
      return;
    }
    final body = entry['body'] as String;
    final request = authJsonObject(body);
    final keys = entry['keys'] as List;
    final data = request['data'] as List;
    if (authDigest(utf8.encode(body)) != entry['digest'] ||
        request['action'] != 'batch' ||
        data.length != keys.length ||
        keys.isEmpty ||
        keys.toSet().length != keys.length ||
        request['session_id'] != entry['session'] ||
        request['batch_id'] != entry['op']) {
      throw const OfflineSaveException();
    }
    authDecodeBase64Url(entry['op'], length: 16);
    final possible = entry['sent'] != null || entry['conflict'] == true;
    if (await EndedBatches.holds(owner, entry['op']) ||
        possible &&
            entry['accepted'] != true &&
            entry['session'] != session) {
      // That drive is over and the batch may be on the server. A new drive
      // never sends these rows again on its own: they wait, apart from the
      // queue, for the server's record of the original operation.
      await EndedBatches.park(entry, source);
      await clear(owner);
      return;
    }
    if (entry['conflict'] == true) {
      _entry = entry;
      final held = [
        for (final key in keys)
          if (source.get(key) case final item?) item
      ];
      if (held.length == keys.length) items = held;
      return;
    }
    final found = <ApiQueueItem>[];
    for (var i = 0; i < keys.length; i++) {
      final item = source.get(keys[i]);
      if (item == null && entry['accepted'] == true) continue;
      if (item == null || jsonEncode(item.toApiJson()) != jsonEncode(data[i])) {
        throw const OfflineSaveException();
      }
      found.add(item);
    }
    if (entry['accepted'] == true) {
      await source.deleteAll(keys);
      await source.flush();
      await clear(owner);
    } else if (entry['session'] != session) {
      // The batch never left the phone. A new drive means a new operation.
      // The caller excludes stale tags.
      await clear(owner);
    } else {
      _entry = entry;
      items = found;
    }
  }

  Future<Map<String, dynamic>> freeze(
          Map<String, dynamic> payload, List<ApiQueueItem> selected) =>
      _serial(() async {
        if (conflicted ||
            _entry?.containsKey('remove') == true ||
            payload['session_id'] != session ||
            selected.any((row) => !row.isInBox)) {
          throw const OfflineSaveException();
        }
        if (_entry == null) {
          final body = jsonEncode(payload);
          final entry = <String, dynamic>{
            'owner': owner,
            'audience': ServerConfig.siteUrl,
            'session': session,
            'body': body,
            'digest': authDigest(utf8.encode(body)),
            'op': payload['batch_id'],
            'keys': [for (final row in selected) row.key],
          };
          final box = await _open();
          if (box.containsKey(owner)) throw const OfflineSaveException();
          await source.flush();
          await box.put(owner, jsonEncode(entry));
          await box.flush();
          _entry = entry;
          items = selected;
        }
        final saved = authJsonObject(_entry!['body']).cast<String, dynamic>();
        if (jsonEncode(payload['data']) != jsonEncode(saved['data'])) {
          throw const OfflineSaveException();
        }
        return saved;
      });

  Future<void> acknowledge() => _serial(() async {
        final entry = {..._entry!};
        final box = await _open();
        if (box.get(owner) != jsonEncode(entry)) {
          throw const OfflineSaveException();
        }
        final data = authJsonObject(entry['body'])['data'] as List;
        final keys = entry['keys'] as List;
        final accepted = {
          ...entry..remove('conflict'),
          'accepted': true,
          'remove': [
            for (var i = 0; i < keys.length; i++)
              [keys[i], authDigest(utf8.encode(jsonEncode(data[i])))]
          ]
        };
        await _decide(accepted);
        await _finish(source, accepted);
      });
}
