import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/flood_permission.dart';

void main() {
  const direct = UserPreferences();
  final intent = direct.copyWith(includeScopedFloods: true,
    personalFloodScopes: direct.personalFloodScopes.withScope('YOW', '#yow'));
  Map<String, dynamic> member(String code, {String? name, bool disabled = false}) =>
      {'code': code, 'wardriving_scope': name, 'flood_disabled': disabled};
  final ottawa = member('YOW');

  test('explicit member policy, opt in and enabled preset are required', () {
    final gate = FloodPermission();
    expect(gate.request(direct, ottawa), isNull);
    expect(gate.request(intent, member('YOW', disabled: true)), isNull);
    expect(gate.request(intent, {'code':'YOW','flood_disabled':false}), isNull);
    expect(gate.request(intent, member('YOW', name:'#*')), isNull);
    expect(gate.request(intent, member('YGK')), isNull);
    expect(gate.request(intent, ottawa)?.choice, 'yow');
    expect(gate.request(intent, member('YOW', name:'east'))?.choice, isNull);
    expect(gate.request(intent, member('YOW', name:'east'))?.name, 'east');
  });

  test('a late radio OK cannot resume after a transfer, return or pause', () async {
    final gate = FloodPermission();
    final radio = Completer<bool>();
    final applying = gate.apply('YOW', 'yow', () => radio.future, () => true);
    gate.invalidate();
    expect(gate.active('YOW','yow'), isFalse);
    expect(await gate.apply('YGK','kingston',() async => true,() => true),isTrue);
    gate.invalidate();
    radio.complete(true);
    expect(await applying,isFalse);
    expect(gate.active('YOW','yow'),isFalse);
    gate.pause();
    expect(gate.request(intent, ottawa),isNull);
    gate.resume();
    expect(gate.request(intent, ottawa)?.name,'yow');
  });

  test('radio failure and changed authorization block subsequent sends', () async {
    final gate = FloodPermission();
    expect(await gate.apply('YOW','yow',() async=>false,() => true),isFalse);
    expect(gate.active('YOW','yow'),isFalse);
    gate.resume();
    expect(await gate.apply('YOW','yow',() async=>true,() => false),isFalse);
    expect(gate.active('YOW','yow'),isFalse);
    gate.resume();
    expect(await gate.apply('YOW','yow',() async=>true,() => true),isTrue);
    expect(gate.active('YGK','yow'),isFalse);
    expect(gate.active('YOW','other'),isFalse);
    expect(gate.active('YOW','yow'),isTrue);
    gate.pause();
    expect(gate.active('YOW','yow'),isFalse);
  });
}
