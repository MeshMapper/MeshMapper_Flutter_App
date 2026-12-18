import 'dart:convert';

import '../api_service.dart' show UploadResult;
import '../offline_session_service.dart';
import 'enrollment_client.dart';
import 'grant_coordinator.dart';
import 'mapping_authorization.dart';
import 'models.dart';
import 'recording_manifest.dart';
import 'tag_reservations.dart';

/// One explicit Upload. This object never borrows a companion, live session
/// or portal token. Only the saved source and current authorization can admit it.
class RecordingUpload {
  RecordingUpload(
      {required this.session,
      required this.store,
      required this.auth,
      required this.mapping,
      required this.current,
      required this.coords,
      required this.iata,
      required this.version,
      required this.forward,
      this.maintenance,
      this.progress});

  OfflineSession session;
  final OfflineSessionService store;
  final GrantCoordinator auth;
  final MappingAuthorization mapping;
  final bool Function() current;
  final RecordingFields coords;
  final String? iata;
  final String version;
  final void Function(List<RecordingFields>, int, String, RecordingFields)
      forward;
  final void Function(String)? progress;

  /// The server's maintenance notice, which it can add to any accepted reply.
  final void Function(String? message, String? url)? maintenance;
  bool advertsDeferred = false;

  static const _notice = [
    'maintenance',
    'maintenance_message',
    'maintenance_url'
  ];

  bool get unchanged =>
      current() && identical(session, store.getSession(session.filename));

  Future<void> _save(RecordingFields delivery,
      {bool complete = false,
      Map<String, int>? placements,
      int? tooFar}) async {
    if (!unchanged) throw const OfflineSessionChanged();
    session = await store.checkpointDelivery(session, delivery,
        complete: complete, placements: placements, tooFar: tooFar);
    if (!unchanged) throw const OfflineSessionChanged();
  }

  Future<RecordingFields> _send(
      String route, RecordingFields body, String op, Grant grant) async {
    if (!unchanged || !auth.sameOwner(grant)) {
      throw const OfflineSessionChanged();
    }
    final text = jsonEncode(body);
    if (utf8.encode(text).length > 2097152) throw const FormatException();
    // The serialized text is what goes on the wire. Every attempt signs it
    // anew, so an exact replay differs only in its request proof.
    final response = await mapping.post(
        route, authJsonObject(text).cast<String, dynamic>(),
        operationId: op,
        text: text,
        acceptSession: _passive,
        stillCurrent: () => unchanged && auth.sameOwner(grant));
    if (!unchanged || !auth.sameOwner(grant)) {
      throw const OfflineSessionChanged();
    }
    final reply =
        authJsonObject(utf8.decode(response.bodyBytes)).cast<String, dynamic>();
    if (response.statusCode != 200) {
      return {'success': false, 'reason': reply['reason']};
    }
    // The notice is about the service, not this operation. Report it and
    // keep it out of the receipt, whose counts stand on their own.
    final message = reply['maintenance_message'];
    final url = reply['maintenance_url'];
    if (reply.containsKey('maintenance') && reply['maintenance'] is! bool ||
        message is! String? ||
        url is! String?) {
      throw const FormatException();
    }
    if (reply['maintenance'] == true) maintenance?.call(message, url);
    return reply..removeWhere((key, _) => _notice.contains(key));
  }

  static String _owner(Grant grant) => authDigest(utf8.encode(jsonEncode([
        grant.audience,
        grant.installId,
        grant.provider.wire,
        grant.credentials.approvalId
      ])));

  /// The server refuses an admission whose coordinates are more than a
  /// minute behind its clock, before it looks at the proof. Leave room for
  /// the request itself.
  static const _clockBudget = 45;

  /// A lost reply can be retried on the same installation. A new manual
  /// admission can carry the historic binding, including an expired nonce.
  Future<RecordingFields> _admission(
      RecordingManifest file, Grant grant, RecordingFields state,
      {bool register = false}) async {
    var binding = state['binding'] as RecordingFields?;
    var op = mappingOperationId();
    final old = state['admission'];
    // Registration changes the logical request. If connect declined this
    // first operation, sign a new binding for registration. A committed
    // statement always remains attached to its original operation.
    final rejected = binding != null &&
        state['confirmed'] != true &&
        (state['expiredRefusal'] == true ||
            register && old?['op'] == binding['operation']['op_id']);
    if (file.kind == 'local' && (binding == null || rejected)) {
      if (!rejected &&
          (state.containsKey('confirmed') ||
              old != null ||
              session.bindingSaved)) {
        throw const FormatException();
      }
      if (rejected) {
        state['previousBinding'] = binding;
        state.remove('expiredRefusal');
      }
      binding = await auth.bindRecording(grant, file.file['alias'], file.id,
          file.digest, file.opening['thumbprint']);
      state['binding'] = binding;
      op = binding['operation']['op_id'];
    }
    // The server consumes a new statement only with its own operation.
    // A saved request can have stopped either side of the network write.
    // While its challenge is live, replay this exact first admission for
    // this owner with a new request proof. Once its coordinates are too old
    // for the server's clock check, the same operation carries current ones
    // instead: that is the first arrival if the original was lost, and a
    // conflict if it committed. A later admission presents the historic
    // proof with fresh coordinates to look up the committed receipt.
    String? retry;
    var refreshed = false;
    Map<String, Object?>? frozen;
    if (!register &&
        !rejected &&
        binding != null &&
        state['confirmed'] != true &&
        old?['owner'] == _owner(grant) &&
        old['op'] == binding['operation']['op_id'] &&
        binding['challenge']['expires_at'] > auth.nowSeconds) {
      final saved = old['body'] as String?;
      if (saved == null || authDigest(utf8.encode(saved)) != old['digest']) {
        throw const FormatException();
      }
      frozen = authJsonObject(saved);
      register = frozen['reason'] == 'register';
      final sent = frozen['coords'];
      final at = sent is Map ? sent['timestamp'] : null;
      if (at is int && auth.nowSeconds - at <= _clockBudget) {
        retry = saved;
      } else {
        refreshed = true;
        op = binding['operation']['op_id'];
      }
    }
    final opening = file.opening;
    final body = <String, dynamic>{
      'reason': register ? 'register' : 'connect',
      if (register) ...{
        'contact_uri': session.contactUri,
        'iata': frozen?['iata'] ?? iata
      } else
        'public_key': opening['public_key'],
      for (final key in ['who', 'ver', 'model', 'power', 'radio_freq'])
        if (opening.containsKey(key)) key: opening[key],
      if (opening.containsKey('power_dbm'))
        'power_dbm': int.parse("${opening['power_dbm']}"),
      'offline_mode': true,
      'coords': retry == null ? coords : frozen!['coords'],
      'uploader_ver': frozen?['uploader_ver'] ?? version,
      'recording_id': file.id,
      'manifest_hash': file.digest,
      'recording': file.evidence(binding)
    };
    final text = jsonEncode(body);
    if (retry != null && text != retry) throw const FormatException();
    final hash = authDigest(utf8.encode(text));
    if (!refreshed &&
        old != null &&
        old['owner'] == _owner(grant) &&
        old['digest'] == hash) {
      op = old['op'];
      authDecodeBase64Url(op, length: 16);
    }
    state['admission'] = {
      'op': op,
      'owner': _owner(grant),
      'digest': hash,
      if (binding != null &&
          state['confirmed'] != true &&
          op == binding['operation']['op_id'])
        'body': text,
    };
    await _save(state);
    final RecordingFields result;
    try {
      result = await _send('auth', body, op, grant);
    } on GrantFailure catch (failure) {
      // A proof denial invalidates the grant. Preserve the statement, and
      // allow the original phone to try a fresh local proof only on a later
      // manual attempt after successful reauthorization. A conflict restores
      // the previous statement if the earlier request had in fact committed.
      if (binding != null &&
          state['confirmed'] != true &&
          auth.sameOwner(grant) &&
          identical(session, store.getSession(session.filename))) {
        if (failure.status == AuthStatus.proofInvalid &&
            binding['challenge']['expires_at'] <= auth.nowSeconds) {
          state['expiredRefusal'] = true;
          session = await store.checkpointDelivery(session, state);
        } else if (failure.status == AuthStatus.operationConflict &&
            state.containsKey('previousBinding')) {
          state['binding'] = state.remove('previousBinding');
          session = await store.checkpointDelivery(session, state);
        } else if (failure.status == AuthStatus.operationConflict &&
            refreshed) {
          // The original first admission did commit. Its statement is now
          // historic: look the receipt up under a new operation.
          state['admission'] = {
            'op': mappingOperationId(),
            'owner': _owner(grant),
            'digest': ''
          };
          await _save(state);
          return _admission(file, grant, state);
        }
      }
      rethrow;
    }
    if (result['success'] == false &&
        result['reason'] == 'unknown_device' &&
        !register &&
        iata != null &&
        session.contactUri != null) {
      return _admission(file, grant, state, register: true);
    }
    return result;
  }

  static bool _advert(dynamic row) =>
      row['type'] is String && row['type'].toUpperCase() == 'ADVERT';

  static bool _counts(RecordingFields reply, List rows) {
    final bound = rows.length;
    final adverts = rows.where(_advert).length;
    bool count(dynamic n) => n is int && n >= 0 && n <= bound;
    final placed = reply['placement_counts'];
    const allowed = {
      'success',
      'placement_counts',
      'too_far_region',
      'rejected',
      'rejected_reason',
      'folder_missing',
      'stationary_dropped',
      'advert_summary',
      'expires_at',
      'offline_mode',
      'complete'
    };
    if (!allowed.containsAll(reply.keys) ||
        reply['success'] != true ||
        placed is! Map ||
        !placed.values.every(count) ||
        !placed.keys.every((key) =>
            key is String && RegExp(r'^[A-Z0-9_-]{1,32}$').hasMatch(key)) ||
        !count(reply['too_far_region']) ||
        !count(reply['rejected']) ||
        (reply['rejected'] == 0
            ? reply.containsKey('rejected_reason')
            : reply['rejected_reason'] != 'wire_tag_mismatch')) {
      return false;
    }
    var total = placed.values.fold<int>(0, (n, value) => n + (value as int));
    for (final field in [
      'too_far_region',
      'rejected',
      'stationary_dropped',
      'folder_missing'
    ]) {
      if (!reply.containsKey(field)) continue;
      if (!count(reply[field])) return false;
      total += reply[field] as int;
    }
    final ads = reply['advert_summary'];
    if (adverts == 0 && reply.containsKey('advert_summary')) return false;
    if (adverts != 0 &&
        (ads is! Map ||
            ads['received'] != adverts ||
            ads.length != 5 ||
            !['received', 'accepted', 'duplicates', 'rejected', 'errors']
                .every((k) => count(ads[k])) ||
            ads['errors'] != 0 ||
            ads['received'] !=
                ads['accepted'] + ads['duplicates'] + ads['rejected'])) {
      return false;
    }
    return total + adverts <= bound;
  }

  bool _fresh(RecordingFields reply) =>
      reply['expires_at'] is int && reply['expires_at'] > auth.nowSeconds;

  bool _passive(RecordingFields admission) {
    final sid = admission['session_id'];
    return admission['success'] == true &&
        admission['offline_mode'] == true &&
        sid is String &&
        RegExp(r'^offline-[0-9]{8}-[0-9]{4,}$').hasMatch(sid) &&
        _fresh(admission) &&
        admission['tx_allowed'] == false &&
        admission['rx_allowed'] == true &&
        !admission.containsKey('complete') &&
        !admission.containsKey('tags');
  }

  Future<void> _complete(
      RecordingFields state, List<RecordingFields> summaries) async {
    final totals = <String, int>{...?session.placementCounts};
    var far = session.tooFarRegion ?? 0;
    for (final summary in summaries) {
      far += summary['too_far_region'] as int;
      (summary['placement_counts'] as Map).forEach((key, n) {
        totals[key] = (totals[key] ?? 0) + (n as int);
      });
    }
    await _save(state, complete: true, placements: totals, tooFar: far);
  }

  Future<UploadResult> resumeRecording(
      RecordingManifest file, Grant grant) async {
    if (!auth.usable(grant) ||
        grant.audience != file.opening['audience'] ||
        !identical(file.file, session.source) ||
        !unchanged) {
      throw const OfflineSessionChanged();
    }
    final state = {...session.delivery};
    if (state.isNotEmpty && state['manifest_hash'] != file.digest) {
      throw const FormatException();
    }
    state['manifest_hash'] = file.digest;
    final receipts = <String, dynamic>{
      ...?state['receipts'] as RecordingFields?
    };
    state['receipts'] = receipts;
    for (final entry in receipts.entries) {
      final index = int.parse(entry.key);
      if ('$index' != entry.key ||
          entry.value['hash'] != file.chunks[index]['chunk_hash'] ||
          !_counts(entry.value['reply'],
              RecordingManifest.rows(file.bytes[index]))) {
        throw const FormatException();
      }
    }
    progress?.call('Authenticating...');
    final admission = await _admission(file, grant, state);
    if (admission['success'] != true || admission['offline_mode'] != true) {
      return UploadResult.sessionError;
    }
    state.remove('admission');
    state.remove('previousBinding');
    state['confirmed'] = true;
    if (admission['complete'] == true) {
      if (admission.containsKey('session_id') ||
          admission.containsKey('expires_at') ||
          !_counts(admission, session.data['pings'] as List)) {
        return UploadResult.retryable;
      }
      state['summary'] = admission;
      state.remove('pending');
      await _complete(state, [admission]);
      return UploadResult.success;
    }
    if (!_passive(admission)) return UploadResult.sessionError;
    final sid = admission['session_id'] as String;
    await _save(state);
    try {
      for (var i = 0; i < file.bytes.length; i++) {
        if (receipts.containsKey('$i')) continue;
        final rows =
            RecordingManifest.rows(file.bytes[i]).cast<RecordingFields>();
        if (rows.any(_advert) && admission['advert_collection'] != true) {
          advertsDeferred = true;
          continue;
        }
        final pending = state['pending'];
        final op = pending != null &&
                pending['session'] == sid &&
                pending['owner'] == _owner(grant) &&
                pending['chunk'] == i
            ? pending['op'] as String
            : mappingOperationId();
        authDecodeBase64Url(op, length: 16);
        final payload = <String, dynamic>{
          'action': 'offline_chunk',
          'session_id': sid,
          'batch_id': op,
          'recording_id': file.id,
          'manifest_hash': file.digest,
          'chunk': i,
          'data': file.bytes[i],
        };
        final digest = authDigest(utf8.encode(jsonEncode(payload)));
        if (pending != null &&
            pending['op'] == op &&
            pending['digest'] != digest) {
          throw const FormatException();
        }
        state['pending'] = {
          'owner': _owner(grant),
          'session': sid,
          'op': op,
          'chunk': i,
          'digest': digest
        };
        await _save(state);
        progress?.call('Uploading chunk ${i + 1} of ${file.bytes.length}');
        final reply = await _send('wardrive', payload, op, grant);
        if (!_fresh(reply) ||
            !_counts(reply, rows) ||
            reply.containsKey('complete') && reply['complete'] != true ||
            reply.containsKey('session_id') ||
            reply.containsKey('offline_mode')) {
          return UploadResult.retryable;
        }
        if (reply['complete'] != true &&
            receipts.length + 1 == file.bytes.length) {
          // The last chunk must carry terminal acknowledgement. An
          // inconsistent reply cannot consume the last pending operation.
          return UploadResult.retryable;
        }
        receipts['$i'] = {'hash': file.chunks[i]['chunk_hash'], 'reply': reply};
        state.remove('pending');
        final complete = reply['complete'] == true;
        if (complete && receipts.length == file.bytes.length) {
          await _complete(
              state, [for (final receipt in receipts.values) receipt['reply']]);
        } else {
          await _save(state);
        }
        if (reply['rejected'] == 0) {
          final data = rows
              .where((row) =>
                  !_advert(row) &&
                  (row['type'] != 'SCOPES' ||
                      admission['scope_discovery'] == true))
              .toList();
          if (data.isNotEmpty) {
            forward(data, i + 1, file.opening['public_key'], admission);
          }
        }
        if (complete) {
          // A concurrent uploader may have finished other chunks. Only a
          // whole-file summary can tell us their totals on the next attempt.
          return session.uploaded
              ? UploadResult.success
              : UploadResult.retryable;
        }
      }
      return UploadResult.retryable;
    } finally {
      if (unchanged && auth.sameOwner(grant)) {
        try {
          await _send(
              'auth',
              {
                'reason': 'disconnect',
                'session_id': sid,
                'public_key': file.opening['public_key']
              },
              mappingOperationId(),
              grant);
        } catch (_) {
          // Cleanup is best effort. Never release another drive.
        }
      }
    }
  }
}
