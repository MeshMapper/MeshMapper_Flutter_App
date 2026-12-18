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

  testWidgets('a device that cannot attest is told why and sent to its account',
      (tester) async {
    var opened = 0;
    await tester.pumpWidget(MaterialApp(
        home: VerificationDialog(
            failure: const GrantFailure(AuthStatus.deviceUnsupported),
            allowOffline: true,
            account: () => opened++)));
    expect(find.text('Uploads paused'), findsOneWidget);
    expect(
        find.textContaining(
            'This phone or this build of the app cannot prove that it runs the official MeshMapper app'),
        findsOneWidget);
    expect(find.textContaining('Account settings'), findsWidgets);
    expect(find.text('Try again'), findsNothing);
    expect(find.text('Retry verification'), findsNothing);
    expect(find.text('Record offline'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Account settings'));
    expect(opened, 1);
    expect(verificationMessage(AuthStatus.deviceUnsupported),
        isNot(verificationMessage(AuthStatus.verificationUnavailable)));
    expect(verificationMessage(AuthStatus.deviceUnsupported),
        isNot(verificationMessage(AuthStatus.proofInvalid)));
  });

  testWidgets('a refusal explained by the phone clock says so', (tester) async {
    const clock = "Check the phone's date and time";
    await tester.pumpWidget(const MaterialApp(
        home: VerificationDialog(
            failure: invalidProof, allowOffline: true, clockOff: true)));
    expect(find.textContaining(clock), findsOneWidget);
    expect(find.textContaining('Verification failed'), findsNothing);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Account settings'), findsNothing);
    await tester.pumpWidget(MaterialApp(
        home: VerificationDialog(
            key: UniqueKey(), failure: invalidProof, allowOffline: true)));
    expect(find.textContaining('Verification failed'), findsOneWidget);
    expect(find.textContaining(clock), findsNothing);
    // The clock is no explanation for any other refusal.
    await tester.pumpWidget(MaterialApp(
        home: VerificationDialog(
            key: UniqueKey(),
            failure: const GrantFailure(AuthStatus.installRevoked),
            allowOffline: true,
            clockOff: true)));
    expect(find.textContaining(clock), findsNothing);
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

  testWidgets('an update or blocked build can be checked again after updating',
      (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    for (final status in [AuthStatus.updateRequired, AuthStatus.buildBlocked]) {
      final result = showVerificationDialog(
          key.currentState!.overlay!.context, GrantFailure(status),
          allowOffline: true,
          update: StoreLinks.testFlight,
          account: () => fail('fallback'));
      await tester.pumpAndSettle();
      expect(find.text('Update in TestFlight'), findsOneWidget);
      expect(find.text('Account settings'), findsNothing);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(await result, StartChoice.retry, reason: status.name);
    }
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
