import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/app_auth/enrollment_client.dart';
import 'package:mesh_mapper/services/app_auth/grant_coordinator.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/widgets/verification_dialog.dart';
import 'package:mesh_mapper/utils/store_links.dart';

void main() {
  testWidgets(
      'driver chooses offline explicitly, upload cannot start another recording',
      (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    final prompt = showVerificationDialog(
        key.currentState!.overlay!.context, unavailable,
        allowOffline: true);
    await tester.pumpAndSettle();
    expect(find.text('Retry verification'), findsOneWidget);
    await tester.tap(find.text('Record offline'));
    await tester.pumpAndSettle();
    expect(await prompt, StartChoice.offline);
    final upload = showVerificationDialog(
        key.currentState!.overlay!.context, unavailable,
        allowOffline: false);
    await tester.pumpAndSettle();
    expect(find.text('Record offline'), findsNothing);
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(await upload, isNull);
  });
  testWidgets('revocation and invalid proof never offer account fallback',
      (tester) async {
    for (final status in [AuthStatus.proofInvalid, AuthStatus.installRevoked]) {
      await tester.pumpWidget(MaterialApp(
          home: VerificationDialog(
              failure: GrantFailure(status), allowOffline: true)));
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Account settings'), findsNothing);
      expect(find.text('Retry verification'), findsNothing);
    }
  });

  testWidgets('retry delay disables early submission and retains Cancel',
      (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    final result = showVerificationDialog(
        key.currentState!.overlay!.context,
        const GrantFailure(AuthStatus.rateLimited,
            retryAfter: Duration(seconds: 10)),
        allowOffline: false);
    await tester.pumpAndSettle();
    expect(find.textContaining('Retry in'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull);
    expect(find.text('Record offline'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await result, isNull);
  });

  testWidgets('an update gives the installer action without personal fallback',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: VerificationDialog(
            failure: const GrantFailure(AuthStatus.updateRequired),
            allowOffline: false,
            update: StoreLinks.testFlight,
            account: () => fail('fallback'))));
    expect(find.text('Update in TestFlight'), findsOneWidget);
    expect(find.text('Record offline'), findsNothing);
    expect(find.text('Account settings'), findsNothing);
    expect(find.text('Retry verification'), findsNothing);
  });

  testWidgets(
      'driver can explicitly retry an outage without opening account settings',
      (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    final result = showVerificationDialog(
        key.currentState!.overlay!.context, unavailable,
        allowOffline: true, account: () => fail('automatic account fallback'));
    await tester.pumpAndSettle();
    expect(find.text('Account settings'), findsNothing);
    await tester.tap(find.text('Retry verification'));
    await tester.pumpAndSettle();
    expect(await result, StartChoice.retry);
  });
}
