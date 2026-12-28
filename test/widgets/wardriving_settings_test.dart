import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/wardriving_settings_page.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:provider/provider.dart';

class _Drive extends ChangeNotifier implements AppStateProvider {
  @override
  UserPreferences preferences = const UserPreferences();
  @override
  String? floodUnavailableReason;
  @override
  bool get floodRetryAvailable => true;
  @override
  String? regionalFloodScope;
  @override
  Future<bool> setScopedFloods(bool enabled, {String? scope}) async {
    preferences = preferences.copyWith(includeScopedFloods: enabled);
    floodUnavailableReason = 'Radio busy. Try again.';
    notifyListeners();
    return false;
  }

  @override
  String get floodMember => 'YOW';

  @override
  String? get currentFloodScope => null;

  @override
  bool get canChooseFloodScope => true;
  @override
  bool get isConnected => true;
  @override
  int get minimumFloodInterval => 30;
  @override
  int get regionalCarpeaterCount => 2;
  @override
  int get hopBytes => 3;
  @override
  int get traceHopBytes => 4;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.isGetter ? false : super.noSuchMethod(invocation);
}

void main() {
  if (ServerConfig.isAlpha) {
    testWidgets('failed enable shows one persistent reason with a retry',
        (tester) async {
      final drive = _Drive()..regionalFloodScope = 'yow';
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: drive,
          child:
              const MaterialApp(home: Scaffold(body: ScopedFloodSettings()))));
      await tester.tap(find.text('Include Scoped Floods'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Radio busy'), findsOneWidget);
      expect(find.text('Resume floods'), findsOneWidget);
    });
  }

  testWidgets(
      'drivers can reach scope and radio controls without changing their preferences',
      (tester) async {
    tester.view.physicalSize = const Size(360, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: _Drive(),
        child: const MaterialApp(home: WardrivingSettingsPage())));
    if (!ServerConfig.isAlpha) {
      expect(find.text('Advanced'), findsNothing);
      expect(find.text('Anonymous Mode'), findsOneWidget);
      return;
    }
    expect(find.text('How mapping works'), findsOneWidget);
    expect(find.text('Include Scoped Floods'), findsNothing);
    await tester.tap(find.text('How mapping works'));
    await tester.pumpAndSettle();
    expect(find.text('Check nearby repeaters'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Advanced'));
    await tester.pumpAndSettle();
    expect(find.text('Include Scoped Floods'), findsOneWidget);
    expect(find.text('Set Scope'), findsOneWidget);
    expect(find.text('Min Ping Distance'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('CARpeaters'));
    await tester.pumpAndSettle();
    expect(find.text('CARpeater Filter'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Auto Skip'));
    await tester.pumpAndSettle();
    expect(find.text('Smart Pinging'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
