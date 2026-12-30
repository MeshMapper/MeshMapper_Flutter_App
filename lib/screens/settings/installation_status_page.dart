import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/app_state_provider.dart';
import '../../services/app_auth/enrollment_client.dart';
import '../../services/app_auth/grant_coordinator.dart';
import '../../services/app_auth/models.dart';
import '../../services/server_config.dart';
import '../../utils/store_links.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/verification_dialog.dart';
import 'portal_actions.dart';
import 'settings_section_card.dart';

/// Read the selected server's local state without starting an enrollment.
String installationStatus(GrantCoordinator? access) {
  if (access == null) return 'Status unavailable';
  if (access.keyMissing) return 'Installation key missing';
  if (access.awaitingConsent) return 'Waiting for browser confirmation';
  if (access.personalCheckUnsupported) return 'Personal uploads approved';
  if (access.status case final status?) {
    if (status == AuthStatus.deviceUnsupported ||
        status == AuthStatus.verificationUnsupported) {
      return 'Personal approval needed';
    }
    return verificationTitle(status,
        clockOff: access.clockOff, androidKeyRetry: access.androidKeyRetry);
  }
  if (access.busy) return 'Checking upload access…';
  if (access.needsRecovery) return 'Verification incomplete';
  if (access.enrolled && !access.hasMappingGrant) return 'Access not checked';
  if (access.personal && access.hasApplication) {
    return access.enrolled ? 'Personal uploads approved' : 'Awaiting approval';
  }
  if (access.enrolled) return 'Last check passed';
  if (access.personalBuild) return 'Personal approval needed';
  return 'Not yet verified';
}

/// A portal handoff ends the original attempt. A browser callback can
/// update access, but cannot connect a radio or upload a saved recording.
Future<StartChoice?> showInstallationVerification(
    BuildContext context, GrantFailure failure,
    {required VerificationAction action, StoreLink? update}) {
  final app = context.read<AppStateProvider>();
  final access = app.grants;
  final navigator = Navigator.of(context);
  final offer = access != null &&
      access.status == failure.status &&
      access.canConsent &&
      !access.keyMissing &&
      !app.isConnected &&
      !app.isAutoReconnecting &&
      !app.isSwitchingServer &&
      const {
        AuthStatus.androidKeyFailed,
        AuthStatus.deviceUnsupported,
        AuthStatus.verificationUnsupported,
      }.contains(failure.status);
  final step = !offer
      ? null
      : app.isPortalLoggedIn
          ? PersonalUploadStep.request
          : PersonalUploadStep.signIn;
  return showVerificationDialog(
    context,
    failure,
    action: action,
    update: update,
    requiresReauthentication: access?.requiresReauthentication ?? false,
    clockOff: access?.clockOff ?? false,
    personalStep: step,
    openInstallation: () {
      if (!navigator.mounted || app.grants != access) return;
      navigator.push(MaterialPageRoute<void>(
          builder: (_) => InstallationStatusPage(
              setup: offer ? access : null,
              fromConnect: action == VerificationAction.connect)));
    },
  );
}

class InstallationStatusPage extends StatefulWidget {
  const InstallationStatusPage(
      {super.key, this.setup, this.fromConnect = false, this.restored = false});

  static const title = 'Installation Status';
  final GrantCoordinator? setup;
  final bool fromConnect;
  final bool restored;

  @override
  State<InstallationStatusPage> createState() => _InstallationStatusPageState();
}

class _InstallationStatusPageState extends State<InstallationStatusPage> {
  bool _offeredConsent = false;

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        title: Text(
            widget.setup == null
                ? InstallationStatusPage.title
                : 'Personal uploads',
            style: const TextStyle(fontSize: 18)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
        children: [
          if (appState.grants case final access?)
            _uploadAccess(context, appState, access)
          else
            const SettingsSectionCard(children: [
              ListTile(
                leading: Icon(Icons.info_outline),
                title: Text('Status unavailable'),
                subtitle: Text(
                    'MeshMapper couldn’t read the installation status. Try connecting again.'),
              ),
            ]),
          const VerificationHelpButton(),
        ],
      ),
    );
  }

  Widget _uploadAccess(BuildContext context, AppStateProvider appState,
      GrantCoordinator access) {
    final status = access.status;
    final detail = access.verificationDetail;
    final name = access.accountName;
    final user = access.portal.uploadAccount?.username;
    final userId = access.portal.uploadAccount?.id;
    final login = access.portal.uploadSession;
    final enabled = !access.busy &&
        !appState.isSwitchingServer &&
        !appState.verifying &&
        !appState.isConnecting;
    final active = access.hasApplication;
    final personal = access.personal;
    final paused = access.needsRecovery ||
        (status != null && !access.personalCheckUnsupported);
    final showConsent = access.canConsent;
    final canReturn = access.requiresReauthentication &&
        access.sameAccount != false &&
        !showConsent;
    final mayChange = enabled &&
        !appState.isConnected &&
        !appState.isAutoReconnecting &&
        !appState.isUploadingOfflineSession;
    final verified = access.hasMappingGrant &&
        !paused &&
        !access.keyMissing &&
        !access.busy &&
        !access.awaitingConsent;
    final guided = widget.setup == access;
    final summary = switch (status) {
      _ when access.keyMissing =>
        'A new installation needs fresh verification or a new personal approval. '
            'Your saved drives stay on this phone.',
      _ when access.busy && access.needsRecovery && access.personal =>
        'Confirming upload access for this installation…',
      _ when access.awaitingConsent =>
        'Finish authorizing uploads in your browser or cancel this request.',
      _ when guided && showConsent && appState.isPortalLoggedIn =>
        'Request permission to upload your drives with this account. '
            'You’ll confirm the request in the MeshMapper Portal.',
      AuthStatus.androidKeyFailed => personalUploadMessage(
          AuthStatus.androidKeyFailed,
          appState.isPortalLoggedIn
              ? PersonalUploadStep.request
              : PersonalUploadStep.signIn),
      AuthStatus.verificationUnsupported when access.personalCheckUnsupported =>
        '${detail == null ? "Automatic verification is unavailable." : automaticCheckReason(detail)} '
            'Your personal upload approval still applies.',
      AuthStatus.verificationUnsupported when detail != null =>
        '${automaticCheckReason(detail)} '
            'You can request personal uploads through My MeshMapper.',
      AuthStatus.deviceUnsupported when access.platform != AuthPlatform.other =>
        'This phone or app version cannot be verified automatically. '
            '${access.platform == AuthPlatform.android ? "Android key attestation" : "Apple App Attest"} '
            'is unavailable. You can request personal uploads through My MeshMapper.',
      final reason? => verificationMessage(reason,
          clockOff: access.clockOff, androidKeyRetry: access.androidKeyRetry),
      _ when access.busy => 'Checking this installation with the server.',
      _ when access.needsRecovery => 'Try again to finish verification.',
      _ when access.enrolled && !access.hasMappingGrant =>
        'This installation is registered. Check upload access now or when you next connect online.',
      _ when personal && active => name == null
          ? 'You can upload your own drives from this phone.'
          : 'You can upload drives as @$name.',
      _ when access.enrolled =>
        'The server allowed uploads at the last check. You can check again without connecting your radio.',
      _ when access.personalBuild =>
        'Personal builds use My MeshMapper for upload access. Sign in to request personal uploads.',
      _ =>
        'MeshMapper checks this installation when you connect online. You can record offline at any time.',
    };

    Future<void> run(Future<void> Function() action) async {
      try {
        await action();
      } on GrantFailure catch (failure) {
        if (!context.mounted || appState.grants != access) return;
        final delay = failure.retryAfter;
        // Only suppress a duplicate of the explanation on this visible page.
        // Keep retry timings and failures that did not update the card.
        if (ModalRoute.isCurrentOf(context) == true &&
            delay == null &&
            !access.keyMissing &&
            !access.awaitingConsent &&
            access.status == failure.status) {
          return;
        }
        AppToast.error(
            context,
            delay == null
                ? verificationMessage(failure.status,
                    clockOff: access.clockOff,
                    androidKeyRetry: failure.androidKeyRetry)
                : 'Try again in ${formatPortalBackoff(delay)}.');
      }
    }

    Future<void> confirm(AuthPurpose purpose) async {
      final replace = purpose == AuthPurpose.portalReplace;
      final returning = purpose == AuthPurpose.portalReauth;
      final rotating = purpose == AuthPurpose.rotate;
      final title = replace
          ? 'Change upload account?'
          : returning
              ? 'Resume personal uploads?'
              : rotating
                  ? 'Replace this installation key?'
                  : 'Request personal uploads?';
      final account = user == null ? 'your signed-in account' : '@$user';
      final signedIn = user == null ? '' : 'Signed in as @$user\n\n';
      final explanation = replace
          ? '$account will replace ${name == null ? "the previous upload account" : "@$name"}. '
              'Returning to the previous account will require a new approval. '
              'Saved drives stay local until you choose Upload.'
          : returning
              ? 'Sign in to the same account in your browser to keep the existing approval or pending request.'
              : rotating
                  ? 'This phone will stop using its current key. '
                      'Confirm the same account in your browser to keep your upload approval.'
                  : '$signedIn'
                      'Allow this phone to upload your drives using your MeshMapper account.\n\n'
                      'Your account will be privately linked to this installation. '
                      'You can remove access at any time in the MeshMapper Portal.';
      final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
                scrollable: true,
                title: Text(title),
                content: Text(explanation),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(dialog),
                      child: const Text('Cancel')),
                  FilledButton(
                      onPressed: () => Navigator.pop(dialog, true),
                      child: Text(replace
                          ? 'Replace and continue'
                          : 'Continue in browser')),
                ],
              ));
      if (confirmed != true ||
          !context.mounted ||
          appState.grants != access ||
          access.portal.uploadSession != login ||
          access.portal.uploadAccount?.id != userId ||
          access.portal.uploadAccount?.username != user ||
          appState.isSwitchingServer ||
          appState.isConnected ||
          appState.isConnecting ||
          appState.verifying ||
          appState.isUploadingOfflineSession) {
        return;
      }
      await run(
          () => access.beginConsent(purpose, confirmedReplacement: replace));
    }

    void startUploads() {
      if (appState.isPortalLoggedIn) {
        run(() => access.beginConsent(AuthPurpose.portalConsent,
            fromConnect: widget.fromConnect));
      } else if (access.canCombineSignIn) {
        run(() => access.beginUploadSignIn(fromConnect: widget.fromConnect));
      } else {
        startPortalSignIn(context, appState);
      }
    }

    // The explicit setup choice opens one browser visit. Never launch a
    // second one when the account changes or the user cancels.
    if (guided &&
        !widget.restored &&
        mayChange &&
        showConsent &&
        !_offeredConsent &&
        !access.keyMissing &&
        !access.awaitingConsent) {
      final signedIn = appState.isPortalLoggedIn;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted ||
            ModalRoute.isCurrentOf(context) != true ||
            appState.grants != access ||
            !access.canConsent ||
            appState.isPortalLoggedIn != signedIn ||
            _offeredConsent ||
            appState.isConnected ||
            appState.isConnecting ||
            appState.verifying ||
            appState.isSwitchingServer ||
            appState.isAutoReconnecting ||
            appState.isUploadingOfflineSession) {
          return;
        }
        _offeredConsent = true;
        startUploads();
      });
    }

    Future<void> checkAccess() => run(() async {
          await access.verifyAgain(fresh: true);
        });

    final approved = personal && active && verified && status == null;
    final showOptions = !guided &&
        personal &&
        active &&
        access.enrolled &&
        !paused &&
        !access.keyMissing &&
        !access.awaitingConsent;
    final options = showOptions
        ? _UploadOptions(
            onCheck: approved ? checkAccess : null,
            onVerify: () => run(() async {
              await access.verifyAgain(rotate: true);
            }),
            onReplace: () => confirm(AuthPurpose.rotate),
            enabled: mayChange)
        : null;
    final theme = Theme.of(context);
    final body = theme.textTheme.bodyMedium!
        .copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.45);
    final accent = verificationAccent(context);
    final back = guided && verified && widget.fromConnect
        ? FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Back to Connect'))
        : null;

    if (approved) {
      return SettingsSectionCard(children: [
        Stack(alignment: Alignment.topCenter, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                CircleAvatar(
                    radius: 28,
                    backgroundColor: accent.withValues(alpha: 0.12),
                    child: Icon(Icons.verified_rounded, size: 32, color: accent)),
                const SizedBox(height: 14),
                Text('Personal uploads approved',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge?.copyWith(
                        fontSize: 20, fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                Text(summary, textAlign: TextAlign.center, style: body),
                if (back != null) ...[const SizedBox(height: 18), back],
              ],
            ),
          ),
          if (options != null)
            PositionedDirectional(top: 0, end: 4, child: options),
        ]),
      ]);
    }

    final request = access.keyMissing || access.awaitingConsent
        ? null
        : reviewRequest(status);
    final actions = <Widget>[
      if (access.keyMissing)
        TextButton(
            onPressed:
                mayChange ? () => run(access.startFreshInstallation) : null,
            child: const Text('Start fresh'))
      else if (access.awaitingConsent)
        TextButton(
            onPressed: enabled ? () => run(access.cancelConsent) : null,
            child: const Text('Cancel request'))
      else ...[
        if (!access.requiresReauthentication &&
            (access.enrolled && !paused ||
                access.needsRecovery ||
                status == AuthStatus.approvalPending ||
                status == AuthStatus.verificationUnavailable ||
                status == AuthStatus.rateLimited ||
                status == AuthStatus.proofInvalid ||
                status == AuthStatus.installRevoked && !personal ||
                status == AuthStatus.updateRequired ||
                status == AuthStatus.buildBlocked ||
                status == AuthStatus.androidKeyFailed ||
                status == AuthStatus.deviceUnsupported))
          TextButton(
              style: ServerConfig.isAlpha
                  ? TextButton.styleFrom(foregroundColor: theme.colorScheme.secondary)
                  : null,
              onPressed: (!paused ? mayChange : enabled) ? checkAccess : null,
              child: Text(switch (status) {
                _ when !paused => 'Check now',
                AuthStatus.approvalPending => 'Check approval',
                AuthStatus.androidKeyFailed ||
                AuthStatus.verificationUnavailable ||
                AuthStatus.rateLimited =>
                  'Retry verification',
                _ => 'Try again',
              })),
        if ((showConsent || canReturn) && !appState.isPortalLoggedIn)
          TextButton(
              onPressed: mayChange ? startUploads : null,
              child: Text(ServerConfig.isDev
                  ? 'Sign in with MeshMapper Development'
                  : guided ? 'Sign in with MeshMapper' : 'Sign in for uploads')),
        if (showConsent && appState.isPortalLoggedIn)
          TextButton(
              onPressed: mayChange
                  ? (guided
                      ? startUploads
                      : () => confirm(AuthPurpose.portalConsent))
                  : null,
              child: const Text('Request personal uploads')),
        if (canReturn && appState.isPortalLoggedIn)
          TextButton(
              onPressed:
                  mayChange ? () => confirm(AuthPurpose.portalReauth) : null,
              child: Text(ServerConfig.isDev
                  ? 'Sign back in with MeshMapper Development'
                  : 'Sign back in for uploads')),
        if (access.canManageApplication &&
            appState.isPortalLoggedIn &&
            access.sameAccount != true)
          TextButton(
              onPressed:
                  mayChange ? () => confirm(AuthPurpose.portalReplace) : null,
              child: Text(user == null
                  ? 'Change upload account'
                  : 'Change upload account to @$user')),
      ],
    ];
    return SettingsSectionCard(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(verified ? Icons.verified_outlined : Icons.info_outline,
                size: 22, color: verified ? accent : null),
            const SizedBox(width: 10),
            Expanded(
                child: Text(installationStatus(access),
                    style: theme.textTheme.titleMedium)),
            if (options != null) options,
          ]),
          const SizedBox(height: 8),
          Text(summary, style: body),
          if (request != null) UploadReviewLink(request: request, body: body),
          if (back != null) back,
          if (actions.isNotEmpty && !(guided && verified)) ...[
            Divider(height: 20, color: theme.dividerColor),
            TextButtonTheme(
                data: TextButtonThemeData(
                    style: TextButton.styleFrom(
                        foregroundColor: accent, padding: EdgeInsets.zero)),
                child: Wrap(spacing: 16, children: actions)),
          ],
        ]),
      ),
    ]);
  }
}

class _UploadOptions extends StatelessWidget {
  const _UploadOptions({
    required this.enabled,
    required this.onCheck,
    required this.onVerify,
    required this.onReplace,
  });

  final bool enabled;
  final VoidCallback? onCheck;
  final VoidCallback onVerify;
  final VoidCallback onReplace;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return MenuAnchor(
      reservedPadding: const EdgeInsets.all(16),
      consumeOutsideTap: true,
      style: MenuStyle(
        alignment: AlignmentDirectional.bottomEnd,
        backgroundColor: WidgetStatePropertyAll(theme.colorScheme.surface),
        side: WidgetStatePropertyAll(BorderSide(color: theme.dividerColor)),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12))),
      ),
      builder: (context, controller, child) => IconButton(
          tooltip: 'Upload options',
          icon: const Icon(Icons.more_vert),
          onPressed: enabled
              ? () => controller.isOpen ? controller.close() : controller.open()
              : null),
      menuChildren: [
        if (onCheck != null)
          MenuItemButton(
            leadingIcon: const Icon(Icons.refresh),
            onPressed: enabled ? onCheck : null,
            child: const Text('Check upload access'),
          ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.verified_user_outlined),
          onPressed: enabled ? onVerify : null,
          child: const Text('Try automatic verification'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.key_outlined),
          onPressed: enabled ? onReplace : null,
          child: const Text('Replace installation key'),
        ),
      ],
    );
  }
}
