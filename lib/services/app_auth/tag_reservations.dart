import 'dart:async';
import 'dart:math';
import 'package:hive/hive.dart';

import '../../models/api_queue_item.dart';
import 'models.dart';

String mappingOperationId() {
  final rng = Random.secure();
  return authBase64Url(List.generate(16, (_) => rng.nextInt(256)));
}

class IssuedTag {
  const IssuedTag(this.counter, this.bare);
  final int counter;
  final String bare;
}

typedef CaptureTx = ApiQueueItem Function(IssuedTag);
typedef StoreTx = Future<void> Function(String key, ApiQueueItem item);

/// One durable record per installation, approval, environment and full radio.
/// A tag is consumed in the same flushed frame as the pending observation.
/// Transfer to the ordinary queue uses an idempotent key after listening.
class TagReservations {
  TagReservations(
      {required Future<Map?> Function(String) load,
      required Future<void> Function(String, Map) save})
      : _load = load,
        _save = save;

  factory TagReservations.hive() {
    Future<Box> open() =>
        Hive.openBox('drive_reservations_v1', crashRecovery: false);
    return TagReservations(
      load: (key) async => (await open()).get(key) as Map?,
      save: (key, value) async {
        final box = await open();
        await box.put(key, value);
        await box.flush();
      },
    );
  }

  final Future<Map?> Function(String) _load;
  final Future<void> Function(String, Map) _save;
  Future<void> _tail = Future.value();
  Future<T> _serial<T>(Future<T> Function() body) {
    final next = _tail.then((_) => body());
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  String? _owner;
  Map _state = const {};
  String? get session => _state['session'] as String?;
  int get consumed => _state['used'] ?? 0;
  int get issued => _state['issued'] ?? 0;
  ApiQueueItem? get pending => _state['pending'] as ApiQueueItem?;
  String? get pendingHeard => _state['heard'] as String?;
  List<String> get _tags => (_state['tags'] as List? ?? []).cast<String>();
  Map<String, dynamic>? get _operation =>
      (_state['refill'] as Map?)?.cast<String, dynamic>();
  bool get available => _tags.isNotEmpty && pending == null;
  bool get low => _tags.length <= 8 && issued < 2047 && session != null;

  Future<void> _commit(Map value) async {
    try {
      await _save(_owner!, value);
      _state = value;
    } catch (_) {
      // Even a failed flush may have committed. Never roll back in memory.
      _state = const {};
      rethrow;
    }
  }

  List<String> _range(int previous, Map data) {
    final tags = data['tags'];
    final end = min(2047, previous + 64);
    if (previous >= 2047 ||
        data['first_counter'] is! int ||
        data['first_counter'] != previous + 1 ||
        data['issued_through'] is! int ||
        data['issued_through'] != end ||
        tags is! List ||
        tags.length != end - previous) {
      throw const FormatException('Invalid radio tag block');
    }
    return compactIssuedTags(tags);
  }

  Future<void> admit(String owner, String id, Map data,
          {bool Function()? current}) =>
      _serial(() async {
        // A failed or superseded upgrade must not leave a prior pool usable.
        _state = const {};
        _owner = null;
        final saved = await _load(owner);
        if (current?.call() == false) throw StateError('Superseded');
        final same = saved?['session'] == id;
        final prior = same ? saved! : const {};
        final validated = data['resume_counter'] ?? 0;
        final reported = data['issued_through'];
        final int previous = prior['issued'] ?? 0;
        var used = prior['used'] as int? ?? 0;
        var tags = compactIssuedTags(prior['tags'] as List? ?? []);
        var op = prior['refill'] as Map?;
        if (validated is! int ||
            validated < 0 ||
            validated > 2047 ||
            reported != null &&
                (reported is! int ||
                    reported < validated ||
                    reported > 2047 ||
                    reported != 2047 && reported % 64 != 0) ||
            previous < 0 ||
            previous > 2047 ||
            used < 0 ||
            used > 2047 ||
            tags.length != max(0, previous - used) ||
            (previous != 2047 && previous % 64 != 0) ||
            op != null &&
                (op['previous'] != previous ||
                    op.containsKey('tag_format') &&
                        op['tag_format'] != 'compact')) {
          throw const FormatException('Invalid radio counter');
        }
        var limit = previous;
        if (data.containsKey('tags') || data.containsKey('first_counter')) {
          final start = _range(0, data);
          if (previous == 0) {
            limit = start.length;
            tags = start;
          }
        } else if (reported != null) {
          if (reported < previous) throw const FormatException('Tag rollback');
          // A lost response can put the server exactly one range ahead. The
          // outstanding ID can still retrieve it, including after a restart.
          if (reported > previous &&
              !(op != null &&
                  reported == min(2047, previous + 64) &&
                  validated <= previous)) {
            limit = reported;
            tags = [];
            used = limit;
            op = null;
          }
        }
        used = max(used, validated);
        tags = tags.skip(max(0, used - (limit - tags.length))).toList();
        _owner = owner;
        await _commit({
          'session': id,
          'issued': limit,
          'used': used,
          'tags': tags,
          'refill': op,
          'heard': prior['heard'],
          'pending': prior['pending']
        });
        if (current?.call() == false) {
          _state = const {};
          _owner = null;
          throw StateError('Superseded');
        }
      });

  Future<IssuedTag?> consume(String sessionId, {CaptureTx? ping}) =>
      _serial(() async {
        if (session != sessionId ||
            !available ||
            consumed >= 2047 ||
            ping == null) {
          return null;
        }
        final issued = IssuedTag(consumed + 1, _tags.first);
        final item = ping(issued);
        if (item.type != 'TX' ||
            item.pingCounter != issued.counter ||
            item.wireTag != issued.bare) {
          throw StateError('Tag does not match capture');
        }
        await _commit({
          ..._state,
          'used': issued.counter,
          'tags': _tags.skip(1).toList(),
          'heard': null,
          'pending': item
        });
        return issued;
      });

  Future<void> finish(String id, int counter, StoreTx? transfer,
          {String? heard}) =>
      _serial(() async {
        final item = pending;
        if (session != id || item == null || item.pingCounter != counter) {
          return;
        }
        if (transfer != null) {
          // Preserve actual echoes across a failed queue write and rebind.
          if (heard != null &&
              heard != pendingHeard &&
              heard != item.heardRepeats) {
            await _commit({..._state, 'heard': heard});
          }
          await transfer('$id#$counter', item);
        }
        await _commit({..._state, 'pending': null, 'heard': null});
      });

  Future<Map<String, dynamic>?> refill(String id) => _serial(() async {
        if (session != id || !low) return null;
        if (_operation == null) {
          await _commit({
            ..._state,
            'refill': {
              'op_id': mappingOperationId(),
              'previous': issued,
              'tag_format': 'compact'
            }
          });
        }
        return Map<String, dynamic>.unmodifiable(_operation!);
      });

  Future<void> accept(String id, Map op, Map data) => _serial(() async {
        if (session != id ||
            _operation == null ||
            _operation!['op_id'] != op['op_id'] ||
            _operation!['tag_format'] != op['tag_format'] ||
            op['previous'] != issued) {
          return;
        }
        final tags = _range(issued, data);
        if (_tags.any(tags.contains)) {
          throw const FormatException('Repeated tag');
        }
        await _commit({
          ..._state,
          'issued': issued + tags.length,
          'tags': [..._tags, ...tags],
          'refill': null
        });
      });
}
