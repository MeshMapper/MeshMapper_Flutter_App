import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:mesh_mapper/models/flood_scope.dart';
import 'package:mesh_mapper/models/user_preferences.dart';

void main() {
  test('flood interval is independent of Trace and defaults to 60s', () {
    for (final old in [null, 0, 15, 90, '120']) {
      final prefs = UserPreferences.fromJson({
        'autoPingInterval': 15,
        'scopedFloodInterval': old,
      });
      expect(prefs.scopedFloodInterval, 60);
      expect(prefs.autoPingInterval, 15);
    }
    for (final value in [30, 60, 120]) {
      final prefs = const UserPreferences(autoPingInterval: 15)
          .copyWith(scopedFloodInterval: value);
      expect(prefs.toJson()['scopedFloodInterval'], value);
      expect(UserPreferences.fromJson(prefs.toJson()), prefs);
      expect(prefs.autoPingInterval, 15);
    }
  });

  test('fresh installs start direct, with no personal scope', () {
    const prefs = UserPreferences();
    expect(prefs.includeScopedFloods, isFalse);
    expect(prefs.personalFloodScopes['YOW'], isNull);
    expect(UserPreferences.fromJson({}), prefs);
  });

  test('a legacy automatic flood setting is never an opt-in on upgrade', () {
    final old = UserPreferences.fromJson({
      'floodTrafficEnabled': true,
      'hybridModeEnabled': false,
      'autoPingInterval': 60,
      'scopes': ['#regional'],
      'iataCode': 'YOW',
    });
    expect(old.includeScopedFloods, isFalse);
    expect(old.personalFloodScopes['YOW'], isNull);
    expect(old.autoPingInterval, 60);
    expect(old.floodTrafficEnabled, isTrue);
    expect(old.hybridModeEnabled, isFalse);
    expect(old.toJson()['includeScopedFloods'], isFalse);

    final enabled = old.copyWith(includeScopedFloods: true);
    expect(enabled, isNot(old));
    expect(UserPreferences.fromJson(enabled.toJson()), enabled);
    final off = enabled.copyWith(includeScopedFloods: false);
    expect(UserPreferences.fromJson(off.toJson()).includeScopedFloods, isFalse);
  });

  test('a saved opt-in and member name survive a Hive restart', () async {
    final dir = await Directory.systemTemp.createTemp('mapping-method-');
    Hive.init(dir.path);
    try {
      var box = await Hive.openBox('user_preferences');
      final prefs = UserPreferences(
        includeScopedFloods: true,
        personalFloodScopes: const PersonalFloodScopes().withScope('YOW', 'east'),
      );
      await box.put('preferences', prefs.toJson());
      await box.close();
      box = await Hive.openBox('user_preferences');
      final stored = Map<String, dynamic>.from(box.get('preferences') as Map);
      expect(UserPreferences.fromJson(stored), prefs);
    } finally {
      await Hive.close();
      await dir.delete(recursive: true);
    }
  });

  test('only a stored boolean true opts in', () {
    for (final raw in [null, 1, 'true', ['true'], {}]) {
      final prefs = UserPreferences.fromJson({
        'includeScopedFloods': raw,
        'floodTrafficEnabled': true,
      });
      expect(prefs.includeScopedFloods, isFalse);
    }
  });

  test('personal names round trip by member, independently of opt-in', () {
    const prefs = UserPreferences();
    final names = prefs.personalFloodScopes
        .withScope('yow', '#East')
        .withScope('YGK', 'west');
    final saved = prefs.copyWith(personalFloodScopes: names);
    expect(saved, isNot(prefs));
    expect(saved.includeScopedFloods, isFalse);
    expect(prefs.personalFloodScopes['YOW'], isNull);
    final restored = UserPreferences.fromJson(jsonDecode(jsonEncode(saved)));
    expect(restored, saved);
    expect(restored.personalFloodScopes['YOW'], 'east');
    expect(restored.personalFloodScopes['ygk'], 'west');
    expect(restored.personalFloodScopes['ONQC'], isNull);
    final removed = restored.personalFloodScopes.withScope('yow', null);
    expect(removed['YOW'], isNull);
    expect(removed['YGK'], 'west');
    expect(restored.personalFloodScopes['YOW'], 'east');
    expect(restored.personalFloodScopes.toString(), isNot(contains('east')));
  });

  test('malformed saved choices cannot affect other members or defaults', () {
    final prefs = UserPreferences.fromJson({
      'personalFloodScopes': <dynamic, dynamic>{
        'yow': '#East',
        'YGK': '#*',
        'YUL': ['invalid'],
        'SFO': r'$hidden',
        '': 'global',
        123: 'invalid',
      },
    });
    expect(prefs.personalFloodScopes.toJson(), {'YOW': 'east'});
    expect(UserPreferences.fromJson({'personalFloodScopes': 'bad'}),
        const UserPreferences());
    final other = UserPreferences.fromJson({
      'personalFloodScopes': {'YOW': 'east', 'YGK': 'west'},
    });
    final reversed = UserPreferences.fromJson({
      'personalFloodScopes': {'YGK': 'west', 'YOW': 'east'},
    });
    expect(other, reversed);
    expect(other.hashCode, reversed.hashCode);
  });

  test('validate one named scope before accepting a personal edit', () {
    const names = PersonalFloodScopes();
    expect(normalizeFloodScope(' #East-2 '), 'east-2');
    expect(normalizeFloodScope('é' * 15), 'é' * 15);
    for (final raw in [
      '', ' ', '#', '*', '#*', '##east', 'a,b', 'bad name', 'a\n', r'$secret',
      r'#$secret', 'a' * 31, 'é' * 16,
    ]) {
      expect(normalizeFloodScope(raw), isNull);
      expect(() => names.withScope('YOW', raw), throwsFormatException);
    }
    expect(() => names.withScope('', 'east'), throwsFormatException);
  });
}
