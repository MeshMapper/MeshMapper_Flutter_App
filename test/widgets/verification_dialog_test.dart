import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/app_auth/enrollment_client.dart';
import 'package:mesh_mapper/services/app_auth/grant_coordinator.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/store_links.dart';
import 'package:mesh_mapper/widgets/verification_dialog.dart';

void main() {
  const mail = MethodChannel('plugins.flutter.io/url_launcher');
  const blocked =
      GrantFailure(AuthStatus.installRevoked, requestId: 'private-request-id');

  test('pending uploads describe review without implying approval', () {
    expect(verificationTitle(AuthStatus.approvalPending), 'Awaiting approval');
    expect(verificationMessage(AuthStatus.approvalPending),
        'Your request is waiting for review.');
  });

  testWidgets('first key failure prioritizes retry and opens help in place',
      (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    final urls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(mail,
        (call) async {
      urls.add(call.arguments['url'] as String);
      return true;
    });
    final choice = showVerificationDialog(
        key.currentState!.overlay!.context,
        const GrantFailure(AuthStatus.verificationUnavailable,
            androidKeyRetry: AndroidKeyRetry.firstFailure),
        action: VerificationAction.connect);
    await tester.pumpAndSettle();
    expect(find.text('Unable to verify installation'), findsOneWidget);
    expect(find.text('Sign in with MeshMapper'), findsNothing);
    final retry = find.widgetWithText(FilledButton, 'Retry verification');
    expect(tester.getCenter(retry).dy,
        lessThan(tester.getCenter(find.text('Go Offline')).dy));
    await tester.tap(find.text('Learn more'));
    await tester.pumpAndSettle();
    expect(urls, ['https://wiki.meshmapper.net/app_verification/']);
    await tester.tap(retry);
    expect(await choice, StartChoice.retry);
  });

  testWidgets('missing browser leaves the guide address and offline action',
      (tester) async {
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(mail, (_) async => false);
    final key = GlobalKey<NavigatorState>();
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    final choice = showVerificationDialog(key.currentState!.overlay!.context,
        const GrantFailure(AuthStatus.androidKeyFailed),
        action: VerificationAction.connect,
        personalStep: PersonalUploadStep.signIn,
        openInstallation: () => fail('help cannot start sign-in'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Learn more'));
    await tester.pumpAndSettle();
    expect(find.text(ServerConfig.verificationHelpUrl), findsOneWidget);
    await tester.tap(find.text('Go Offline'));
    expect(await choice, StartChoice.offline);
  });

  testWidgets('review opens a private draft and leaves the drive choice open',
      (tester) async {
    final key = GlobalKey<NavigatorState>();
    ServerConfig.useDev();
    addTearDown(ServerConfig.resetForTest);
    final drafts = <Uri>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(mail,
        (call) async {
      expect(call.method, 'launch');
      drafts.add(Uri.parse(call.arguments['url'] as String));
      return true;
    });
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    final result = showVerificationDialog(
        key.currentState!.overlay!.context, blocked,
        action: VerificationAction.connect,
        openInstallation: () => fail('no account fallback'));
    await tester.pumpAndSettle();
    expect(drafts, isEmpty);
    expect(find.textContaining('copy of MeshMapper'), findsOneWidget);
    expect(find.textContaining('Offline Sessions'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Go Offline'), findsOneWidget);
    expect(
        find.widgetWithIcon(FilledButton,
            ServerConfig.isAlpha ? Icons.cloud_off : Icons.cloud_queue),
        findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Try again'), findsNothing);
    await tester.tap(find.text('Request review by email'));
    await tester.pumpAndSettle();
    final draft = drafts.single;
    expect(draft.scheme, 'mailto');
    expect(draft.path, 'support@meshmapper.net');
    expect(draft.queryParameters, {
      'subject': 'MeshMapper upload access review',
      'body': 'Please review the upload block on my copy of MeshMapper.',
    });
    expect(find.byType(VerificationDialog), findsOneWidget);
    await tester.tap(find.text('Go Offline'));
    await tester.pumpAndSettle();
    expect(await result, StartChoice.offline);
  });

  testWidgets('a missing mail app gives a usable address without retrying',
      (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    String? copied;
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = call.arguments['text'] as String;
      }
      return null;
    });
    for (final throws in [false, true]) {
      copied = null;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(mail,
          (_) async {
        if (throws) throw PlatformException(code: 'no_mail');
        return false;
      });
      final result = showVerificationDialog(
          key.currentState!.overlay!.context, blocked,
          action: VerificationAction.upload);
      await tester.pumpAndSettle();
      expect(find.text('Go Offline'), findsNothing);
      await tester.tap(find.text('Request review by email'));
      await tester.pumpAndSettle();
      expect(find.textContaining('support@meshmapper.net'), findsOneWidget);
      expect(copied, isNull);
      await tester.tap(find.byTooltip('Copy email address'));
      await tester.pumpAndSettle();
      expect(copied, 'support@meshmapper.net');
      expect(find.byTooltip('Copied'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(await result, StartChoice.retry);
    }
  });

  testWidgets('review stays readable on a small phone with enlarged text',
      (tester) async {
    tester.view.physicalSize = const Size(320, 520);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
        navigatorKey: key,
        home: const Scaffold(),
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.6)),
            child: child!)));
    for (final status in [
      AuthStatus.installRevoked,
      AuthStatus.radioRevoked,
      AuthStatus.accountSuspended,
      AuthStatus.approvalDeclined
    ]) {
      final result = showVerificationDialog(
          key.currentState!.overlay!.context, GrantFailure(status),
          action: VerificationAction.connect);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Request review by email'), findsOneWidget);
      expect(find.text('Try again'),
          status == AuthStatus.installRevoked ? findsOneWidget : findsNothing);
      await tester.ensureVisible(find.text('Go Offline'));
      await tester.pumpAndSettle();
      expect(find.text('Go Offline').hitTestable(), findsOneWidget);
      await tester.ensureVisible(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(await result, isNull);
    }
  });

  testWidgets(
      'driver chooses offline explicitly, upload cannot start another recording',
      (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    final prompt = showVerificationDialog(
        key.currentState!.overlay!.context, unavailable,
        action: VerificationAction.connect);
    await tester.pumpAndSettle();
    expect(find.text('Retry verification'), findsOneWidget);
    expect(find.text('Connection interrupted'), findsOneWidget);
    expect(find.textContaining('Check your connection'), findsOneWidget);
    expect(find.textContaining('Offline Sessions'), findsOneWidget);
    expect(find.text('Request review by email'), findsNothing);
    expect(find.text('Access restored?'), findsNothing);
    expect(find.byTooltip('Close'), findsOneWidget);
    expect(
        find.widgetWithIcon(FilledButton,
            ServerConfig.isAlpha ? Icons.cloud_off : Icons.cloud_queue),
        findsOneWidget);
    expect(
        find.widgetWithText(TextButton, 'Retry verification'), findsOneWidget);
    await tester.tap(find.text('Go Offline'));
    await tester.pumpAndSettle();
    expect(await prompt, StartChoice.offline);
    final upload = showVerificationDialog(
        key.currentState!.overlay!.context, unavailable,
        action: VerificationAction.upload);
    await tester.pumpAndSettle();
    expect(find.text('Go Offline'), findsNothing);
    expect(find.textContaining('Offline Sessions'), findsNothing);
    expect(find.text('Connection interrupted'), findsOneWidget);
    expect(find.textContaining('confirm your upload'), findsOneWidget);
    expect(find.textContaining('Retrying won’t create duplicates'),
        findsOneWidget);
    expect(find.text('Request review by email'), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, 'Retry upload'));
    await tester.pumpAndSettle();
    expect(await upload, StartChoice.retry);
  });
  testWidgets('only reviewable restrictions look like a block', (tester) async {
    const restrictions = {
      AuthStatus.installRevoked,
      AuthStatus.radioRevoked,
      AuthStatus.accountSuspended,
      AuthStatus.approvalDeclined,
    };
    for (final status in AuthStatus.values) {
      await tester.pumpWidget(MaterialApp(
          home: VerificationDialog(
              key: UniqueKey(),
              failure: GrantFailure(status),
              action: VerificationAction.connect)));
      final expected =
          restrictions.contains(status) ? findsOneWidget : findsNothing;
      expect(find.text('Uploads paused'), expected, reason: status.name);
      expect(find.text('Request review by email'), expected,
          reason: status.name);
      expect(
          find.text('Connection interrupted'),
          status == AuthStatus.verificationUnavailable
              ? findsOneWidget
              : findsNothing,
          reason: status.name);
    }
  });

  testWidgets('zone timeout offers a zone retry without an access warning',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
        home: VerificationDialog(
            failure: unavailable, action: VerificationAction.checkZone)));
    expect(find.text('Connection interrupted'), findsOneWidget);
    expect(find.textContaining('reach MeshMapper'), findsOneWidget);
    expect(find.text('Offline mode stays on.'), findsOneWidget);
    expect(find.text('Retry zone check'), findsOneWidget);
    expect(find.text('Uploads paused'), findsNothing);
  });

  testWidgets('going online never promises a saved upload or another recording',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
        home: VerificationDialog(
            failure: unavailable, action: VerificationAction.goOnline)));
    expect(find.text('Connection interrupted'), findsOneWidget);
    expect(find.text('Offline mode stays on.'), findsOneWidget);
    expect(find.text('Go Offline'), findsNothing);
    expect(find.text('Retry upload'), findsNothing);
    expect(find.text('Retry verification'), findsOneWidget);
  });

  testWidgets('restored personal uploads go to sign-in instead of a retry loop',
      (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    var opened = 0;
    for (final offline in [true, false]) {
      final choice = showVerificationDialog(
          key.currentState!.overlay!.context, blocked,
          action:
              offline ? VerificationAction.connect : VerificationAction.upload,
          requiresReauthentication: true,
          openInstallation: () => opened++);
      await tester.pumpAndSettle();
      expect(find.textContaining('same account'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
      expect(find.text('Request review by email'), findsOneWidget);
      expect(find.text('Go Offline'), offline ? findsOneWidget : findsNothing);
      await tester
          .tap(find.widgetWithText(FilledButton, 'Installation Status'));
      await tester.pumpAndSettle();
      expect(await choice, isNull);
    }
    expect(opened, 2);
  });

  testWidgets('revocation and invalid proof never offer account fallback',
      (tester) async {
    for (final status in [AuthStatus.proofInvalid, AuthStatus.installRevoked]) {
      await tester.pumpWidget(MaterialApp(
          home: VerificationDialog(
              failure: GrantFailure(status),
              action: VerificationAction.connect)));
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Installation Status'), findsNothing);
      expect(find.text('Retry verification'), findsNothing);
    }
  });

  testWidgets(
      'a device that cannot attest is told why and sent to Installation Status',
      (tester) async {
    var opened = 0;
    await tester.pumpWidget(MaterialApp(
        home: VerificationDialog(
            failure: const GrantFailure(AuthStatus.deviceUnsupported),
            action: VerificationAction.connect,
            openInstallation: () => opened++)));
    expect(find.text('Personal uploads'), findsOneWidget);
    expect(find.textContaining('cannot be verified automatically'),
        findsOneWidget);
    expect(find.text('Installation Status'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    expect(find.text('Retry verification'), findsNothing);
    expect(find.text('Go Offline'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Installation Status'));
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
            failure: invalidProof,
            action: VerificationAction.connect,
            clockOff: true)));
    expect(find.textContaining(clock), findsOneWidget);
    expect(find.textContaining('Verification failed'), findsNothing);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Installation Status'), findsNothing);
    await tester.pumpWidget(MaterialApp(
        home: VerificationDialog(
            key: UniqueKey(),
            failure: invalidProof,
            action: VerificationAction.connect)));
    expect(find.textContaining('Verification failed'), findsOneWidget);
    expect(find.textContaining(clock), findsNothing);
    // The clock is no explanation for any other refusal.
    await tester.pumpWidget(MaterialApp(
        home: VerificationDialog(
            key: UniqueKey(),
            failure: const GrantFailure(AuthStatus.installRevoked),
            action: VerificationAction.connect,
            clockOff: true)));
    expect(find.textContaining(clock), findsNothing);
  });

  testWidgets('retry delay disables early submission and retains Close',
      (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    final result = showVerificationDialog(
        key.currentState!.overlay!.context,
        const GrantFailure(AuthStatus.rateLimited,
            retryAfter: Duration(seconds: 10)),
        action: VerificationAction.upload);
    await tester.pumpAndSettle();
    expect(find.textContaining('Retry in'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull);
    expect(find.text('Go Offline'), findsNothing);
    expect(find.textContaining('Too many'), findsOneWidget);
    expect(find.text('Request review by email'), findsNothing);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(await result, isNull);
  });

  testWidgets('a delayed retry leaves offline available on a narrow phone',
      (tester) async {
    tester.view.physicalSize = const Size(320, 520);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
        theme: ThemeData.dark(),
        navigatorKey: key,
        home: const Scaffold(),
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.6)),
            child: child!)));
    final result = showVerificationDialog(
        key.currentState!.overlay!.context,
        const GrantFailure(AuthStatus.verificationUnavailable,
            retryAfter: Duration(seconds: 3)),
        action: VerificationAction.connect);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final offline = find.widgetWithText(FilledButton, 'Go Offline');
    await tester.ensureVisible(offline);
    expect(tester.widget<FilledButton>(offline).onPressed, isNotNull);
    expect(
        tester
            .widget<TextButton>(
                find.widgetWithText(TextButton, 'Retry in 3 seconds'))
            .onPressed,
        isNull);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Retry in 1 second'), findsOneWidget);
    expect(
        tester
            .widget<TextButton>(
                find.widgetWithText(TextButton, 'Retry in 1 second'))
            .onPressed,
        isNull);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    final retry = find.text('Retry verification');
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(await result, StartChoice.retry);
  });

  testWidgets('an update gives the installer action without personal fallback',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: VerificationDialog(
            failure: const GrantFailure(AuthStatus.updateRequired),
            action: VerificationAction.upload,
            update: StoreLinks.testFlight,
            openInstallation: () => fail('fallback'))));
    expect(find.text('Update in TestFlight'), findsOneWidget);
    expect(find.text('Go Offline'), findsNothing);
    expect(find.text('Installation Status'), findsNothing);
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
          action: VerificationAction.connect,
          update: StoreLinks.testFlight,
          openInstallation: () => fail('fallback'));
      await tester.pumpAndSettle();
      expect(find.text('Update in TestFlight'), findsOneWidget);
      expect(find.text('Installation Status'), findsNothing);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(await result, StartChoice.retry, reason: status.name);
    }
  });

  testWidgets(
      'driver can explicitly retry an outage without opening Installation Status',
      (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester
        .pumpWidget(MaterialApp(navigatorKey: key, home: const Scaffold()));
    final result = showVerificationDialog(
        key.currentState!.overlay!.context, unavailable,
        action: VerificationAction.connect,
        openInstallation: () => fail('automatic account fallback'));
    await tester.pumpAndSettle();
    expect(find.text('Installation Status'), findsNothing);
    await tester.tap(find.text('Retry verification'));
    await tester.pumpAndSettle();
    expect(await result, StartChoice.retry);
  });
}
