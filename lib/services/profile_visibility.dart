/// Only local intent is persisted. Neither a successful owner response nor a
/// previous radio's name is proof of ownership on a later connection.
enum VisibilityIntent {
  read,
  migrate,
  hide,
  publish;

  String get wire => switch (this) {
        hide => 'private',
        publish => 'public',
        _ => name,
      };
}

String? visibilityKey(String? key) =>
    key != null && RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(key)
        ? key.toUpperCase()
        : null;

typedef ProfileTarget = ({int? account, String? radio});

/// Per-environment requests. Keep explicit Private independent from the old
/// automatic migration. An account request also protects known radios after
/// sign-out, even if a saved drive is uploaded without connecting one.
class ProfileRequests {
  ProfileRequests(
      {required this.migrate, required this.persist, Object? saved}) {
    if (saved != null) _values.addAll(Map<String, String>.from(saved as Map));
  }

  final bool migrate;
  final Future<void> Function(Map<String, String>) persist;
  final _values = <String, String>{};
  bool get explained => !migrate || _values['notice'] == 'seen';

  bool needsMigration(String? key) =>
      migrate && _values['done:${visibilityKey(key)}'] != 'yes';

  String _id(ProfileTarget target) => target.account == null
      ? 'radio:${target.radio!}'
      : 'account:${target.account}';

  VisibilityIntent pending(ProfileTarget target) {
    switch (_values[_id(target)]) {
      case 'private':
        return VisibilityIntent.hide;
      case 'public':
        return VisibilityIntent.publish;
    }
    if (target.radio != null && needsMigration(target.radio)) {
      return VisibilityIntent.migrate;
    }
    return VisibilityIntent.read;
  }

  bool held(String? key, {int? linkedAccount}) {
    final radio = visibilityKey(key);
    if (radio == null) return migrate || _values.containsValue('private');
    if (needsMigration(radio) ||
        _values['radio:$radio'] == 'private' ||
        _values['account:$linkedAccount'] == 'private') {
      return true;
    }
    return _values.keys.any((k) => k.startsWith('hold:$radio:'));
  }

  Future<void> rememberNotice() {
    _values['notice'] = 'seen';
    return persist({..._values});
  }

  Future<void> request(ProfileTarget target, VisibilityIntent intent,
      Iterable<String> linked) async {
    if (intent != VisibilityIntent.hide && intent != VisibilityIntent.publish) {
      return;
    }
    final id = _id(target);
    // A pending Private must reach the server before Public is considered.
    if (intent == VisibilityIntent.publish &&
        (pending(target) == VisibilityIntent.hide ||
            (target.radio != null && needsMigration(target.radio)))) {
      throw StateError('Private request pending');
    }
    _values[id] = intent.wire;
    if (target.account != null && intent == VisibilityIntent.hide) {
      for (final key in linked.map(visibilityKey).whereType<String>()) {
        _values['hold:$key:$id'] = 'private';
      }
    }
    await persist({..._values});
  }

  Future<void> _release(Map<String, String> next) async {
    await persist({...next});
    _values
      ..clear()
      ..addAll(next);
  }

  Future<void> declineMigration(String key) async {
    final radio = visibilityKey(key);
    if (radio == null || !needsMigration(radio)) return;
    await _release({..._values, 'done:$radio': 'yes'});
  }

  Future<void> confirmed(ProfileTarget target, VisibilityIntent intent,
      {bool private = false}) async {
    // A guest can request Private, then link to an already private account.
    // A verified response for that exact radio completes the guest request.
    // A read must never clear another account's hold or a pending Public.
    final guest = 'radio:${target.radio}';
    final guestConfirmed = private &&
        target.radio != null &&
        _values[guest] == 'private';
    if (intent == VisibilityIntent.read) {
      if (guestConfirmed) await _release({..._values}..remove(guest));
      return;
    }
    final id = _id(target);
    final next = {..._values};
    if (intent != VisibilityIntent.migrate) {
      next.remove(id);
      next.removeWhere(
          (key, _) => key.startsWith('hold:') && key.endsWith(':$id'));
    }
    if (guestConfirmed || (target.radio != null && intent == VisibilityIntent.hide)) {
      // The server confirmed this same radio after a link change.
      next.remove('radio:${target.radio}');
    }
    if (migrate && target.radio != null) next['done:${target.radio}'] = 'yes';
    await _release(next);
  }
}
