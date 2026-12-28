import 'package:flutter/foundation.dart' show mapEquals;

import '../services/scope_discovery/scope_regions_codec.dart';

/// Match the server's named flood scope rule. Discovery also accepts wildcards
/// and private tokens, which cannot authorize a mapping flood.
String? normalizeFloodScope(String raw) {
  if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(raw)) return null;
  var name = raw.trim();
  if (name.startsWith('#')) name = name.substring(1).trim();
  if (name == '*' || name.startsWith(r'$') || !isValidScopeToken(name)) {
    return null;
  }
  final lower = name.toLowerCase();
  return isValidScopeToken(lower) ? lower : null;
}

/// Only names the mapper explicitly saved for a member belong here. A regional
/// requirement or radio default must never be copied into these choices.
class PersonalFloodScopes {
  const PersonalFloodScopes() : _names = const {};
  const PersonalFloodScopes._(this._names);

  final Map<String, String> _names;
  static final _member = RegExp(r'^[A-Za-z0-9]{2,8}$');

  factory PersonalFloodScopes.fromJson(Object? raw) {
    final names = <String, String>{};
    if (raw is Map) {
      for (final entry in raw.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key is! String || !_member.hasMatch(key) || value is! String) {
          continue;
        }
        final name = normalizeFloodScope(value);
        if (name != null) names[key.toUpperCase()] = name;
      }
    }
    return PersonalFloodScopes._(names);
  }

  String? operator [](String member) => _names[member.toUpperCase()];

  /// Pass null to forget a choice. Invalid edits leave the old choice intact.
  PersonalFloodScopes withScope(String member, String? raw) {
    if (!_member.hasMatch(member)) {
      throw const FormatException('Invalid member region');
    }
    final key = member.toUpperCase();
    final names = {..._names};
    if (raw == null) {
      names.remove(key);
    } else {
      names[key] = normalizeFloodScope(raw) ??
          (throw const FormatException('Invalid flood scope'));
    }
    return PersonalFloodScopes._(names);
  }

  Map<String, String> toJson() => {..._names};

  @override
  bool operator ==(Object other) =>
      other is PersonalFloodScopes && mapEquals(_names, other._names);

  @override
  int get hashCode => Object.hashAllUnordered(
      _names.entries.map((entry) => Object.hash(entry.key, entry.value)));
}
