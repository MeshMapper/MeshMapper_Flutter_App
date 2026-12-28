import '../models/flood_scope.dart';
import '../models/user_preferences.dart';

/// A preference requests permission. Only a confirmed radio write for the
/// same admission permits transmission. A pause survives region changes.
class FloodPermission {
  int _generation = 0;
  bool _paused = false;
  ({String member, String name})? _applied;

  bool get paused => _paused;
  void invalidate() {
    _generation++;
    _applied = null;
  }

  void pause() {
    invalidate();
    _paused = true;
  }

  void resume() {
    invalidate();
    _paused = false;
  }

  ({String name, String? choice})? request(
      UserPreferences prefs, Map<String, dynamic>? zone) {
    if (!prefs.includeScopedFloods || _paused || zone == null ||
        zone['flood_disabled'] != false ||
        !zone.containsKey('wardriving_scope')) {
      return null;
    }
    final member = zone['code'];
    if (member is! String || member.isEmpty) return null;
    final raw = zone['wardriving_scope'];
    final choice = raw == null ? prefs.personalFloodScopes[member] : null;
    final name = raw is String ? normalizeFloodScope(raw) : choice;
    return name == null ? null : (name: name, choice: choice);
  }

  bool active(String? member, String? name) =>
      !_paused && _applied != null &&
      _applied!.member == member && _applied!.name == name;

  Future<bool> apply(String member, String name, Future<bool> Function() write,
      bool Function() current) async {
    if (_paused || !current() || normalizeFloodScope(name) != name) return false;
    invalidate();
    final generation = _generation;
    bool ok;
    try {
      ok = await write();
    } catch (_) {
      ok = false;
    }
    if (generation != _generation || !current()) return false;
    if (!ok) {
      pause();
      return false;
    }
    _applied = (member: member, name: name);
    return true;
  }
}
