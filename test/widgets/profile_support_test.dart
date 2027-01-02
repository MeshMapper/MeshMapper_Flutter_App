import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/remembered_device.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/profile_visibility_page.dart';
import 'package:mesh_mapper/services/debug_submit_service.dart';
import 'package:mesh_mapper/services/offline_session_service.dart';
import 'package:mesh_mapper/services/portal_account_service.dart';
import 'package:mesh_mapper/services/profile_visibility.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/widgets/bug_report_dialog.dart';
import 'package:provider/provider.dart';

class _State extends ChangeNotifier implements AppStateProvider {
  @override
  PortalAccount? portalAccount;
  void identify(int? id) {
    portalAccount = id == null
        ? null
        : PortalAccount(id: id, username: 'user$id', displayName: 'User $id');
    notifyListeners();
  }

  @override
  bool get isPortalLoggedIn => portalAccount != null;
  @override
  String devicePublicKey = 'AB' * 32;
  @override
  String get displayDeviceName => 'Sample radio';
  @override
  ProfileTarget get profileTarget =>
      (account: portalAccount?.id, radio: devicePublicKey);
  @override
  OwnerProfile? ownerProfile;
  @override
  VisibilityIntent profilePending = VisibilityIntent.migrate;
  @override
  bool profileBusy = false;
  @override
  bool profileMigrationHeld = true;
  @override
  bool profileUnavailable = true;
  @override
  bool get profileHeld => profileMigrationHeld;
  @override
  String? get previousRadioName => 'Former name';
  @override
  List<OfflineSession> get offlineSessions => [];
  @override
  Future<void> declineProfileMigration(String key) async {
    expect(key, devicePublicKey);
    profileMigrationHeld = false;
    profilePending = VisibilityIntent.read;
    notifyListeners();
  }

  @override
  Future<void> refreshProfile({VisibilityIntent? choice}) async {}
  @override
  RememberedDevice get rememberedDevice => RememberedDevice(
      id: 'x',
      name: 'MeshCore-Radio-MeshCore-B',
      lastConnected: DateTime(2025));
  @override
  Future<List<File>> listDebugLogFiles() async => [];
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  late _State app;
  setUp(() => app = _State());
  tearDown(() => app.dispose());
  Future<void> show(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(390, 1700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app, child: MaterialApp(home: Scaffold(body: child))));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  testWidgets(
      'a held radio stays local on dismissal and requires a named confirmation',
      (tester) async {
    await show(tester, const ProfileVisibilityPage());
    expect(find.text('Pending'), findsOneWidget);
    expect(find.textContaining('Former name'), findsOneWidget);
    expect(find.text('Keep Recording Locally'), findsOneWidget);
    expect(find.text('Retry Verification'), findsOneWidget);
    await tap(tester, 'Continue Publicly');
    expect(
        find.textContaining('Resume uploads for Sample radio'), findsOneWidget);
    await tap(tester, 'Cancel');
    expect(app.profileHeld, isTrue);
    await tap(tester, 'Continue Publicly');
    await tap(tester, 'Continue Publicly');
    expect(app.profileHeld, isFalse);
    expect(find.text('Continue Publicly'), findsNothing);
  });
  testWidgets(
      'pending Public keeps the last Private state and personal rankings',
      (tester) async {
    app.identify(7);
    app.profileMigrationHeld = false;
    app.profilePending = VisibilityIntent.publish;
    app.ownerProfile = OwnerProfile(app.profileTarget, true, null, const [
      OwnerRanking('Global', 'All time', 110, 2, 123),
      OwnerRanking('YOW', 'Weekly', 0, null, 123),
    ]);
    await show(tester, const ProfileVisibilityPage());
    expect(find.text('Private · Pending'), findsOneWidget);
    expect(find.text('Would be #2'), findsOneWidget);
    expect(find.text('Unranked'), findsOneWidget);
    expect(find.textContaining('all radios linked'), findsOneWidget);
  });
  testWidgets('restored Alpha routes cannot open a support draft',
      (tester) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await show(tester, BugReportSheet(appState: app, scrollController: scroll));
    expect(find.text('Contact Support'),
        ServerConfig.isAlpha ? findsNothing : findsOneWidget);
  });
  if (!ServerConfig.isAlpha) {
    testWidgets('Support follows the server email and Unicode limits',
        (tester) async {
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await show(tester, BugReportSheet(appState: app, scrollController: scroll));
      Future<void> enter(String key, String value) async {
        await tester.enterText(find.byKey(ValueKey(key)), value);
        await tester.pumpAndSettle();
      }
      bool enabled() => tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Submit')).onPressed != null;

      await enter('title', '🚗' * 3);
      await enter('message', 'Please help with this map.');
      expect(enabled(), isFalse);
      await enter('title', 'Map issue');
      await enter('message', '🚗' * 10);
      expect(enabled(), isFalse);
      await enter('message', '🚗' * 20);
      expect(enabled(), isTrue);
      await enter('companion', '🏳️‍🌈' * 14);
      expect(enabled(), isFalse);
      expect(find.text('Shorten this entry.'), findsOneWidget);
      await enter('companion', '');
      await enter('email', 'reply..to@example.org');
      expect(enabled(), isFalse);
      await enter('email', 'reply@example..org');
      expect(enabled(), isFalse);
      await enter('email', 'reply+qa@example.org');
      expect(enabled(), isTrue);
    });

    for (final signed in [false, true]) {
      testWidgets(
          'contact choices and question validation survive category changes, signed=$signed',
          (tester) async {
        if (signed) app.identify(7);
        final scroll = ScrollController();
        addTearDown(scroll.dispose);
        await show(
            tester, BugReportSheet(appState: app, scrollController: scroll));
        Finder field(String key) => find.byKey(ValueKey(key));
        String value(String key) =>
            tester.widget<TextFormField>(field(key)).controller!.text;
        bool enabled() =>
            tester
                .widget<FilledButton>(
                    find.widgetWithText(FilledButton, 'Submit'))
                .onPressed !=
            null;
        expect(value('companion'), 'Radio-MeshCore-B');
        await tester.enterText(field('companion'), '');
        await tester.enterText(field('title'), 'A valid title');
        await tap(tester, 'MyMeshMapper');
        await tap(tester, 'Question');
        expect(field('title'), findsNothing);
        expect(find.text('Support needs an email to reply.'), findsOneWidget);
        await tester.enterText(field('message'), 'Why?');
        await tester.enterText(field('email'), 'invalid');
        await tester.pumpAndSettle();
        expect(enabled(), isFalse);
        await tester.enterText(field('email'), 'reply@example.org');
        await tester.pumpAndSettle();
        expect(enabled(), isTrue);
        expect(find.text('Use my account email'),
            signed ? findsOneWidget : findsNothing);
        if (signed) {
          await tap(tester, 'Use my account email');
          await tap(tester, 'Attach MyMeshMapper account');
          expect(field('email'), findsNothing);
        }
        await tap(tester, 'Feature');
        expect(value('companion'), '');
        expect(value('title'), 'A valid title');
        expect(value('message'), 'Why?');
        expect(enabled(), isFalse);
        if (signed) {
          expect(field('email'), findsNothing);
          app.identify(8);
          await tester.pumpAndSettle();
          expect(
              tester
                  .widget<CheckboxListTile>(find.widgetWithText(
                      CheckboxListTile, 'Attach MyMeshMapper account'))
                  .value,
              isFalse);
        }
        expect(value('email'), 'reply@example.org');
        await tester.enterText(field('email'), '');
        await tester.enterText(
            field('message'), 'Please add my feature to the map');
        await tester.pumpAndSettle();
        expect(enabled(), isTrue);
      });
    }
    testWidgets(
        'confirmation copies the ticket only and ignores duplicate retries',
        (tester) async {
      final retry = Completer<BugReportResult>();
      var calls = 0;
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
        return null;
      });
      addTearDown(() =>
          messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await show(
          tester,
          TicketSubmitted(BugReportResult(
              success: true,
              issueNumber: 27,
              willReply: true,
              uploadedFileCount: 1,
              failedFileCount: 1,
              retry: () {
                calls++;
                return retry.future;
              })));
      await tap(tester, 'Copy');
      expect(copied, 'MM-27');
      expect(find.text('Copied'), findsOneWidget);
      await tester.tap(find.text('Retry Upload'));
      await tester.tap(find.text('Retry Upload'));
      expect(calls, 1);
      retry.complete(const BugReportResult(
          success: true,
          issueNumber: 27,
          willReply: true,
          uploadedFileCount: 2));
      await tester.pumpAndSettle();
      expect(find.text('Retry Upload'), findsNothing);
      expect(find.textContaining('2 uploaded'), findsOneWidget);
      expect(find.textContaining('We’ll reply'), findsOneWidget);
    });
  }
}
