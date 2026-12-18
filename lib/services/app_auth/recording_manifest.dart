import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../../utils/reporting_watts.dart';
import '../offline_session_service.dart';
import '../server_config.dart';
import 'grant_coordinator.dart';
import 'models.dart';
import 'native_keys.dart';
import 'tag_reservations.dart';

typedef RecordingFields = Map<String, dynamic>;

/// Keep the exact array text. Parsing below is only for validation and display.
/// Neither a later JSON encoder nor a server capability can change the bytes.
class RecordingManifest {
  RecordingManifest._(this.file, this.opening, this.bytes, this.chunks,
      this.finalRecord, this.digest);

  final RecordingFields file;
  final RecordingFields opening;
  final List<String> bytes;
  final List<RecordingFields> chunks;
  final RecordingFields finalRecord;
  final String digest;
  String get id => opening['recording_id'];
  String get kind => opening['kind'];
  int get positions =>
      (chunks.last['first_position'] as int) +
      (chunks.last['positions'] as int);

  static const _maxBytes = 262144;
  static const _maxRows = 50;
  static const _maxChunks = 8192;

  static void _check(bool valid) {
    if (!valid) throw const FormatException('Incomplete recording');
  }

  static ServerEnvironment _server(OfflineSession session) =>
      ServerEnvironment.values.firstWhere((s) => s.recordTag == session.server,
          orElse: () => throw const FormatException('Unknown destination'));

  static RecordingFields _opening(
      OfflineSession session, String kind, String id, String? thumbprint) {
    final server = _server(session);
    final radio = session.devicePublicKey?.toUpperCase();
    _check(radio != null && RegExp(r'^[0-9A-F]{64}$').hasMatch(radio));
    final power = session.powerLevel;
    final dbm = power == null ? null : outputDbm(power);
    final version = session.appVersion ?? 'UNKNOWN';
    final started = session.createdAt.millisecondsSinceEpoch ~/ 1000;
    _check(started > 0 &&
        version.trim().isNotEmpty &&
        utf8.encode(version).length <= 40);
    authDecodeBase64Url(id, length: 16);
    return {
      'protocol': appAuthProtocol,
      'action': 'open',
      'kind': kind,
      'environment': server.name,
      'audience': server.audience,
      'recording_id': id,
      'started_at': started,
      'public_key': radio,
      'ver': version,
      if (thumbprint != null) 'thumbprint': thumbprint,
      if (session.deviceName != null) 'who': session.deviceName,
      if (session.deviceModel != null) 'model': session.deviceModel,
      if (power != null) 'power': wirePower(power),
      if (dbm != null) 'power_dbm': dbm < 0 ? '$dbm' : dbm,
      if (session.radioConfig != null) 'radio_freq': session.radioConfig,
    };
  }

  static List rows(String text) {
    final decoded = authJsonObject('{"rows":$text}');
    _check(decoded.length == 1 && decoded['rows'] is List);
    final rows = decoded['rows'] as List;
    _check(rows.isNotEmpty &&
        rows.length <= _maxRows &&
        utf8.encode(text).length <= _maxBytes &&
        rows.every((row) =>
            row is Map &&
            row['wire_tag'] == null &&
            row['ping_counter'] == null));
    return rows;
  }

  static RecordingFields _descriptor(
          int index, int first, int count, String raw) =>
      {
        'chunk': index,
        'first_position': first,
        'positions': count,
        'chunk_hash': authDigest(utf8.encode(raw))
      };

  static RecordingFields finalControl(
      RecordingFields opening, List<RecordingFields> descriptors) {
    _check(descriptors.isNotEmpty && descriptors.length <= _maxChunks);
    final joined = BytesBuilder();
    for (final chunk in descriptors) {
      if (joined.isNotEmpty) joined.addByte(10);
      joined.add(authControlBytes(chunk));
    }
    return {
      'protocol': appAuthProtocol,
      'action': 'final',
      'recording_id': opening['recording_id'],
      'opening_hash': authDigest(authControlBytes(opening)),
      'chunk_count': descriptors.length,
      'chunks_hash': authDigest(joined.takeBytes()),
    };
  }

  static RecordingFields reserve(GrantCoordinator? auth) {
    final state = auth?.current == true ? auth!.store.state : null;
    final registered = state?.installId != null;
    return {
      'stage': 'reserved',
      'id': mappingOperationId(),
      // A timed-out first enrollment can still be pending. The native
      // opening check reads the enrolled state at signing time. Reserving
      // this separate alias never changes the installation operation.
      if (auth != null && auth.current)
        'alias': registered
            ? state!.requestKeyAlias
            : NativeKeyAlias.reserve(
                auth.store.audience, NativeKeyKind.recording),
    };
  }

  static RecordingFields migrate(OfflineSession session) {
    final opening = _opening(session, 'legacy', mappingOperationId(), null);
    final draft = _append({'opening': opening}, session);
    return {..._finish(draft), 'stage': 'sealed'};
  }

  // Complete chunks are never reserialized. The partial tail grows by
  // appending new rows just before its closing bracket.
  static RecordingFields _append(
      RecordingFields draft, OfflineSession session) {
    final saved = session.data['pings'] as List;
    _check(saved.length == session.pingCount && saved.isNotEmpty);
    final raw = List<String>.from(draft['bytes'] ?? []);
    final descriptors = List<RecordingFields>.from(draft['chunks'] ?? []);
    var index = 0;
    for (final part in raw) {
      final prior = rows(part);
      _check(index + prior.length <= saved.length &&
          jsonEncode(prior) ==
              jsonEncode(saved.sublist(index, index + prior.length)));
      index += prior.length;
    }
    var length = raw.isEmpty ? 0 : utf8.encode(raw.last).length;
    for (; index < saved.length; index++) {
      final row = saved[index];
      _check(
          row is Map && row['wire_tag'] == null && row['ping_counter'] == null);
      final encoded = jsonEncode(row);
      final size = utf8.encode(encoded).length;
      _check(size + 2 <= _maxBytes);
      if (raw.isEmpty ||
          descriptors.last['positions'] == _maxRows ||
          length + size + 1 > _maxBytes) {
        _check(raw.length < _maxChunks);
        raw.add('[$encoded]');
        length = size + 2;
        descriptors.add(_descriptor(raw.length - 1, index, 1, raw.last));
      } else {
        length += size + 1;
        raw.last = '${raw.last.substring(0, raw.last.length - 1)},$encoded]';
        final first = descriptors.last['first_position'] as int;
        descriptors.last =
            _descriptor(raw.length - 1, first, index - first + 1, raw.last);
      }
    }
    return {...draft, 'bytes': raw, 'chunks': descriptors};
  }

  static RecordingFields _finish(RecordingFields draft) {
    final control = finalControl(
        draft['opening'], List<RecordingFields>.from(draft['chunks']));
    return {
      ...draft,
      'stage': 'final',
      'final': control,
      'manifest_hash': authDigest(authControlBytes(control))
    };
  }

  /// Persist both signature inputs before native dispatch. Replaying an
  /// interrupted final uses the original alias, even after a rotation.
  static Future<void> checkpoint(OfflineSession session, NativeKeys keys,
      Future<void> Function(RecordingFields) save,
      {required bool finalize}) async {
    var draft = session.source!;
    if (draft['stage'] == 'sealed') {
      await seal(session);
      return;
    }
    final alias = draft['alias'] as String;
    final scoped = NativeKeyAlias.parse(alias);
    _check(scoped.server == _server(session) &&
        scoped.server == ServerConfig.environment);
    final local = scoped.kind == NativeKeyKind.recording;
    if (draft['stage'] == 'reserved') {
      final key = local
          ? await keys.createRecordingKey(scoped.server.audience, alias: alias)
          : await keys.readRequestKey(scoped.server.audience, alias);
      draft = {
        ...draft,
        'stage': 'opening',
        'opening': _opening(session, local ? 'local' : 'registered',
            draft['id'], key.jwk.thumbprint),
        if (local) 'jwk': key.jwk.toJson()
      };
      await save(draft);
    }
    if (draft['stage'] == 'opening') {
      final signature = await keys.sign(
          alias, authControlBytes(draft['opening']),
          purpose: SignaturePurpose.recordingOpen);
      draft = {
        ...draft,
        'stage': 'capturing',
        'opening_signature': authBase64Url(signature)
      };
      await save(draft);
    }
    if (draft['stage'] == 'capturing') {
      if (!finalize && session.pingCount == 0) return;
      draft = _append(draft, session);
      if (finalize) draft = _finish(draft);
      await save(draft);
      if (!finalize) return;
    }
    _check(draft['stage'] == 'final' && finalize);
    final signature = await keys.sign(alias, authControlBytes(draft['final']),
        purpose: SignaturePurpose.recordingFinal);
    await save(
        {...draft, 'stage': 'sealed', 'signature': authBase64Url(signature)});
  }

  /// Only a complete, internally consistent source may reach admission.
  /// Signature verification and historical eligibility belong to the server.
  static Future<RecordingManifest> seal(OfflineSession session) async {
    final file = session.source!;
    _check(file['stage'] == 'sealed');
    final opening = file['opening'] as RecordingFields;
    final kind = opening['kind'] as String;
    final legacy = kind == 'legacy';
    _check(const {'local', 'registered', 'legacy'}.contains(kind));
    _check(legacy == session.migrated);
    if (!legacy) {
      authDecodeBase64Url(opening['thumbprint'], length: 32);
      authDecodeBase64Url(file['opening_signature'], length: 64);
      authDecodeBase64Url(file['signature'], length: 64);
      if (kind == 'local') {
        _check(PublicJwk.fromJson(file['jwk']).thumbprint ==
            opening['thumbprint']);
      }
    }
    final expected = _opening(session, kind, opening['recording_id'],
        legacy ? null : opening['thumbprint']);
    _check(mapEquals(expected, opening));
    final raw = List<String>.unmodifiable(file['bytes']);
    final chunks = List<RecordingFields>.unmodifiable(file['chunks']);
    _check(raw.length == chunks.length);
    final saved = session.data['pings'] as List;
    var first = 0;
    for (var i = 0; i < raw.length; i++) {
      final part = rows(raw[i]);
      _check(mapEquals(chunks[i], _descriptor(i, first, part.length, raw[i])) &&
          jsonEncode(part) ==
              jsonEncode(saved.sublist(first, first + part.length)));
      first += part.length;
    }
    _check(first == saved.length && first == session.pingCount);
    final control = finalControl(opening, chunks);
    final digest = authDigest(authControlBytes(control));
    _check(mapEquals(control, file['final'] as RecordingFields) &&
        digest == file['manifest_hash']);
    return RecordingManifest._(file, opening, raw, chunks, control, digest);
  }

  RecordingFields evidence(RecordingFields? binding) {
    if (kind == 'local') {
      _check(binding != null && binding.length == 4);
      final challenge = AuthChallenge.fromJson(binding!['challenge']);
      final operation = AuthOperation.fromJson(binding['operation']);
      challenge.challengeBytes(operation);
      _check(challenge.purpose == AuthPurpose.firstBinding &&
          challenge.audience == opening['audience'] &&
          operation.environment == opening['environment'] &&
          operation.toJson()['recording_id'] == id &&
          operation.toJson()['manifest_hash'] == digest &&
          operation.toJson()['recording_key_thumbprint'] ==
              opening['thumbprint']);
      authDecodeBase64Url(binding['request_key_thumbprint'], length: 32);
      authDecodeBase64Url(binding['signature'], length: 64);
    } else {
      _check(binding == null);
    }
    return {
      'opening': opening,
      'chunks': chunks,
      if (kind != 'legacy') ...{
        'opening_signature': file['opening_signature'],
        'signature': file['signature']
      },
      if (kind == 'local') ...{'jwk': file['jwk'], 'binding': binding},
    };
  }
}
