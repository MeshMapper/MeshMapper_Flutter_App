import 'dart:convert';

import 'package:hive/hive.dart';

import '../../models/api_queue_item.dart';
import '../offline_session_service.dart';
import '../server_config.dart';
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

  Future<void> recover() async {
    final box = await _open();
    final text = box.get(owner);
    if (text == null) return;
    final entry = authJsonObject(text).cast<String, dynamic>();
    final body = entry['body'] as String;
    final request = authJsonObject(body);
    final keys = entry['keys'] as List;
    final data = request['data'] as List;
    if (entry['owner'] != owner ||
        entry['audience'] != ServerConfig.siteUrl ||
        authDigest(utf8.encode(body)) != entry['digest'] ||
        request['action'] != 'batch' ||
        data.length != keys.length ||
        keys.isEmpty ||
        keys.toSet().length != keys.length ||
        request['session_id'] != entry['session'] ||
        request['batch_id'] != entry['op']) {
      throw const OfflineSaveException();
    }
    authDecodeBase64Url(entry['op'], length: 16);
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
      // A new drive means a new operation. The caller excludes stale tags.
      await clear(owner);
    } else {
      _entry = entry;
      items = found;
    }
  }

  Future<Map<String, dynamic>> freeze(
      Map<String, dynamic> payload, List<ApiQueueItem> selected) async {
    if (payload['session_id'] != session ||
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
  }

  Future<void> acknowledge() async {
    final entry = _entry!;
    final box = await _open();
    if (box.get(owner) != jsonEncode(entry)) throw const OfflineSaveException();
    await box.put(owner, jsonEncode({...entry, 'accepted': true}));
    await box.flush();
    await source.deleteAll(entry['keys']);
    await source.flush();
    await clear(owner);
    items = null;
    _entry = null;
  }
}
