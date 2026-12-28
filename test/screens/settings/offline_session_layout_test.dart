import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/data_settings_page.dart';
import 'package:mesh_mapper/services/offline_session_service.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/store_links.dart';
import 'package:provider/provider.dart';

class _Sessions extends ChangeNotifier implements AppStateProvider {
  _Sessions(this.recording);
  final bool recording;
  @override
  UserPreferences get preferences => const UserPreferences();
  @override
  int get queueSize => 0;
  @override
  int get heldUploadCount => 0;
  @override
  bool get hasUnsavedSessions => false;
  @override
  bool get isExportingOfflineSessions => false;
  @override
  bool get isUploadingOfflineSession => false;
  @override
  bool get isSwitchingServer => false;
  @override
  bool isRecordingSession(String filename) => recording;
  @override
  final offlineSessions = [
    OfflineSession(
        filename: '2026-12-20.json',
        createdAt: DateTime(2026, 12, 20),
        pingCount: 2,
        data: const {}),
  ];
  @override
  Future<OfflineUploadResult> uploadOfflineSessionWithAuth(
    String filename, {
    void Function(String status)? onProgress,
    ValueChanged<AppUpdateRequirement>? onUpdateRequired,
  }) async =>
      OfflineUploadResult.verificationRefused;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _openSessions(WidgetTester tester) async {
  if (!ServerConfig.isAlpha) return;
  await tester.tap(find.text('Offline Sessions'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('closing verification does not add a misleading account warning',
      (tester) async {
    final state = _Sessions(false);
    addTearDown(state.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: state, child: const MaterialApp(home: DataSettingsPage())));
    await _openSessions(tester);
    await tester.tap(find.widgetWithIcon(IconButton, Icons.cloud_upload).last);
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('2026-12-20.json'), findsOneWidget);
  });

  for (final width in [320, 390, 800]) {
    testWidgets('Offline session actions fit at $width logical pixels',
        (tester) async {
      await tester.binding.setSurfaceSize(Size(width.toDouble(), 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final state = _Sessions(width == 320);
      addTearDown(state.dispose);
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: state,
          child: MaterialApp(
              theme: ThemeData(
                  platform: TargetPlatform.iOS,
                  visualDensity: VisualDensity.standard),
              home: const DataSettingsPage())));
      await _openSessions(tester);
      expect(tester.takeException(), isNull);
      final title = find.text('2026-12-20.json');
      final button = find.widgetWithIcon(IconButton, Icons.cloud_upload).last;
      final rect = tester.getRect(button);
      expect(rect.width, greaterThanOrEqualTo(48));
      expect(tester.widget<IconButton>(button).onPressed,
          width == 320 ? isNull : isNotNull);
      expect(find.byTooltip('Download JSON'), findsOneWidget);
      expect(find.byTooltip('Delete session'), findsOneWidget);
      if (width == 390) {
        expect(tester.getSize(title).height, lessThan(32));
      }
      if (width == 800) {
        expect(rect.left, greaterThan(tester.getRect(title).right));
      }
    });
  }
}
