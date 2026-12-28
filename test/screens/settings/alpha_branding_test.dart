import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/about_settings_page.dart';
import 'package:mesh_mapper/screens/settings/account_settings_page.dart';
import 'package:mesh_mapper/screens/settings/developer_settings_page.dart';
import 'package:mesh_mapper/screens/settings/server_settings_card.dart';
import 'package:mesh_mapper/services/portal_account_service.dart';
import 'package:mesh_mapper/services/repeater_admin/repeater_admin_models.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/server_settings_store.dart';
import 'package:mesh_mapper/widgets/bug_report_dialog.dart';
import 'package:mesh_mapper/widgets/log_upload_consent.dart';
import 'package:provider/provider.dart';

class _Log implements File {
  _Log([this.path = 'meshmapper-debug-1700000000.txt']);
  @override
  final String path;
  @override
  Uri get uri => Uri.file(path);
  @override
  int lengthSync() => 256;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _State extends ChangeNotifier implements AppStateProvider {
  @override
  bool developerModeEnabled = false;
  @override
  bool isPortalLoggedIn = false;
  @override
  UserPreferences get preferences => const UserPreferences();
  @override
  bool get devServerActive => ServerConfig.isDev;
  @override
  ServerSettings get serverSettings => ServerSettings.live;
  @override
  String? get serverChangeBlockedReason => null;
  @override
  bool get debugLogsEnabled => false;
  @override
  List<File> debugLogFiles = [_Log()];
  @override
  bool get isGpsSimulatorEnabled => false;
  @override
  bool get autoPingEnabled => false;
  @override
  bool get isConnected => false;
  @override
  PortalAccount? get portalAccount => null;
  @override
  List<RepeaterClaim> get portalRepeaterClaims => const [];
  @override
  PortalOverview? get portalOverview => null;
  @override
  bool get portalSignInInterrupted => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const build =
      String.fromEnvironment('MESH_MAPPER_BUILD', defaultValue: 'dev');
  const alpha = build == 'alpha';

  Future<void> pump(WidgetTester tester, Widget page, _State state) async {
    tester.view.physicalSize = const Size(600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(state.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
      value: state,
      child: MaterialApp(home: page),
    ));
  }

  testWidgets('only developer builds offer a server choice in Developer Mode',
      (tester) async {
    await pump(tester, const DeveloperSettingsPage(),
        _State()..developerModeEnabled = true);
    expect(
        find.widgetWithText(SwitchListTile, 'Developer Mode'), findsOneWidget);
    expect(find.byType(ServerSettingsCard),
        build == 'dev' ? findsOneWidget : findsNothing);
    expect(find.textContaining('return to Live'), findsNothing);
  });

  testWidgets('sign-in explains separate Development accounts on Alpha',
      (tester) async {
    await pump(tester, const AccountSettingsPage(), _State());
    expect(find.text('Sign in or create a Development account'),
        alpha ? findsOneWidget : findsNothing);
    expect(find.textContaining('You can map without signing in'),
        alpha ? findsOneWidget : findsNothing);
    expect(find.text('Sign in to MyMeshMapper'),
        alpha ? findsNothing : findsOneWidget);
  });

  for (final signedIn in [false, true]) {
    testWidgets('Discord and log uploads stay available, signedIn=$signedIn',
        (tester) async {
      final state = _State()..isPortalLoggedIn = signedIn;
      await pump(tester, const AboutSettingsPage(), state);
      expect(
          tester
              .widget<ListTile>(find.widgetWithText(ListTile, 'Discord'))
              .onTap,
          isNotNull);
      expect(find.text('Quick Guide'), findsOneWidget);
      if (alpha) {
        expect(find.text('1 saved file'), findsOneWidget);
        expect(find.text('Upload'), findsNothing);
        await tester.tap(find.text('Debug Logs'));
        await tester.pumpAndSettle();
      }
      expect(find.text('Upload'), findsOneWidget);
      expect(
          find.text('Submit Feedback'), alpha ? findsNothing : findsOneWidget);
      if (alpha) {
        final context = tester.element(find.byType(AboutSettingsPage));
        expect(await showBugReportDialog(context, state), isNull);
        await tester.pumpAndSettle();
        expect(find.byType(BugReportSheet), findsNothing);
      }
    });
  }

  testWidgets('debug log rows distinguish the selected server from older files',
      (tester) async {
    const server = alpha ? 'dev' : 'live';
    final state = _State()
      ..debugLogFiles = [_Log('$server-meshmapper-debug-1700000001.txt'), _Log()];
    await pump(tester, const AboutSettingsPage(), state);
    if (alpha) {
      expect(find.text('2 saved files'), findsOneWidget);
      await tester.tap(find.text('Debug Logs'));
      await tester.pumpAndSettle();
    }
    expect(find.textContaining(alpha ? 'Dev · ' : 'Live · '), findsOneWidget);
    expect(find.textContaining('Older log · '), findsOneWidget);
  });

  testWidgets('log sharing confirms the recipient before sending',
      (tester) async {
    await pump(tester, const AboutSettingsPage(), _State());
    final result =
        confirmLogUpload(tester.element(find.byType(AboutSettingsPage)));
    await tester.pumpAndSettle();
    expect(
        find.textContaining(alpha
            ? 'MeshMapper Development will receive'
            : 'MeshMapper will receive'),
        findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
  });
}
