import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_auth/enrollment_client.dart';
import '../services/app_auth/grant_coordinator.dart';
import '../services/app_auth/models.dart';
import '../services/server_config.dart';
import '../utils/connection_messages.dart';
import '../utils/store_links.dart';
import 'offline_mode_toggle.dart';

String verificationTitle(AuthStatus status,
        {bool clockOff = false, AndroidKeyRetry? androidKeyRetry}) =>
    switch (status) {
      AuthStatus.verificationUnavailable when androidKeyRetry != null =>
        'Android verification unavailable',
      AuthStatus.verificationUnavailable => connectionInterrupted,
      AuthStatus.rateLimited => 'Too many attempts',
      AuthStatus.proofInvalid =>
        clockOff ? 'Check your clock' : 'Verification failed',
      AuthStatus.installRevoked ||
      AuthStatus.radioRevoked ||
      AuthStatus.accountSuspended ||
      AuthStatus.approvalDeclined =>
        'Uploads paused',
      AuthStatus.approvalPending => 'Awaiting approval',
      AuthStatus.signInRequired => 'Sign in required',
      AuthStatus.consentWithdrawn => 'Upload permission needed',
      AuthStatus.verificationUnsupported ||
      AuthStatus.deviceUnsupported ||
      AuthStatus.androidKeyFailed =>
        'Personal uploads',
      AuthStatus.buildBlocked || AuthStatus.updateRequired => 'Update required',
      AuthStatus.operationConflict => 'Upload conflict',
      AuthStatus.grantExpired => 'Verification expired',
      AuthStatus.sessionExpired => 'Session expired',
      AuthStatus.sessionRevoked => 'Session ended',
      AuthStatus.unknown => 'Couldn’t verify access',
    };

String verificationMessage(AuthStatus status,
        {bool clockOff = false, AndroidKeyRetry? androidKeyRetry}) =>
    switch (status) {
      AuthStatus.approvalPending =>
        'Your upload request is waiting for review.',
      AuthStatus.signInRequired =>
        'Sign in again with the same account to keep your approval.',
      AuthStatus.consentWithdrawn =>
        'Upload permission was withdrawn. Sign in and request a new approval.',
      AuthStatus.accountSuspended =>
        'Uploads for this account are suspended. A MeshMapper admin can review your access.',
      AuthStatus.approvalDeclined =>
        'Your request to upload was declined. You can ask a MeshMapper admin to review the decision.',
      AuthStatus.installRevoked =>
        'This copy of MeshMapper can’t upload drives until an admin restores access. You don’t need to reinstall the app.',
      AuthStatus.radioRevoked =>
        'Uploads from this radio are blocked. A MeshMapper admin can review the block.',
      AuthStatus.verificationUnsupported =>
        'This installation could not be verified. You can request personal uploads.',
      AuthStatus.androidKeyFailed =>
        'Android couldn’t create the installation key after two attempts. '
            'Try verification again or request personal uploads through My MeshMapper.',
      AuthStatus.deviceUnsupported =>
        'This phone or app version cannot be verified automatically. '
            'Sign in to request personal uploads for this installation.',
      AuthStatus.buildBlocked ||
      AuthStatus.updateRequired =>
        'Update MeshMapper through your original app source to continue.',
      AuthStatus.proofInvalid => clockOff
          ? "Check the phone's date and time. They differ from the server by more than a minute, "
              'so uploads cannot be verified. Turn on automatic date and time in your phone settings, then try again.'
          : 'MeshMapper couldn’t verify this installation. Try again. If this continues, contact support.',
      AuthStatus.operationConflict =>
        'The server has a different record of this upload. Keep the recording and contact support.',
      AuthStatus.verificationUnavailable when androidKeyRetry != null =>
        'Android couldn’t prepare the installation key. ${_keyAdvice(androidKeyRetry)}',
      AuthStatus.verificationUnavailable => verificationUnavailable,
      AuthStatus.rateLimited =>
        'Wait a moment before trying to verify upload access again.',
      AuthStatus.grantExpired => 'Verify upload access again to continue.',
      AuthStatus.sessionExpired => 'Start a new session to continue.',
      AuthStatus.sessionRevoked =>
        'This session was revoked. Reconnect to check upload access.',
      AuthStatus.unknown => 'MeshMapper couldn’t verify upload access.',
    };

String _keyAdvice(AndroidKeyRetry retry) => switch (retry) {
      AndroidKeyRetry.firstFailure =>
        'Tap Retry verification. If Android can’t create the key again, you can request personal uploads.',
      AndroidKeyRetry.connectivity =>
        'Check your internet connection so Android can get verification keys, then try again.',
      AndroidKeyRetry.update =>
        'Install the latest Android update, restart your phone and try again.',
      AndroidKeyRetry.support =>
        'Contact MeshMapper support and include your debug log.',
      AndroidKeyRetry.later =>
        'Try again later. If this continues, send your debug log to MeshMapper support.',
    };

Future<StartChoice?> showVerificationDialog(
        BuildContext context, GrantFailure failure,
        {required VerificationAction action,
        StoreLink? update,
        VoidCallback? openInstallation,
        bool requiresReauthentication = false,
        bool clockOff = false}) =>
    showDialog<StartChoice>(
        context: context,
        builder: (_) => VerificationDialog(
            failure: failure,
            action: action,
            update: update,
            openInstallation: openInstallation,
            requiresReauthentication: requiresReauthentication,
            clockOff: clockOff));

class VerificationDialog extends StatefulWidget {
  const VerificationDialog(
      {super.key,
      required this.failure,
      required this.action,
      this.update,
      this.openInstallation,
      this.requiresReauthentication = false,
      this.clockOff = false});
  final GrantFailure failure;
  final VerificationAction action;
  final StoreLink? update;
  final VoidCallback? openInstallation;

  /// An existing personal approval needs a fresh browser decision.
  final bool requiresReauthentication;

  /// The refusal came with evidence that the phone's clock is wrong.
  final bool clockOff;

  @override
  State<VerificationDialog> createState() => _VerificationDialogState();
}

class _VerificationDialogState extends State<VerificationDialog> {
  Timer? _timer;
  late final _until =
      clock.now().add(widget.failure.retryAfter ?? Duration.zero);
  @override
  void initState() {
    super.initState();
    if (widget.failure.retryAfter != null) {
      _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!clock.now().isBefore(_until)) timer.cancel();
        setState(() {});
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final status = widget.failure.status;
    final allowOffline = widget.action == VerificationAction.connect;
    final uploading = widget.action == VerificationAction.upload;
    final outage = status == AuthStatus.rateLimited ||
        status == AuthStatus.verificationUnavailable;
    final resumePersonal =
        status == AuthStatus.installRevoked && widget.requiresReauthentication;
    final needsSetup = resumePersonal ||
        {
          AuthStatus.verificationUnsupported,
          AuthStatus.deviceUnsupported,
          AuthStatus.androidKeyFailed,
          AuthStatus.approvalPending,
          AuthStatus.signInRequired,
          AuthStatus.consentWithdrawn
        }.contains(status);
    final wait = _until.difference(clock.now());
    final request = reviewRequest(status);
    final keyRetry = widget.failure.androidKeyRetry;
    final message = switch (status) {
      AuthStatus.verificationUnavailable when keyRetry != null =>
        verificationMessage(status, androidKeyRetry: keyRetry),
      AuthStatus.installRevoked when resumePersonal =>
        'Once an admin restores access, sign back in for uploads with the same account.',
      AuthStatus.verificationUnavailable when uploading => uploadUnconfirmed,
      AuthStatus.verificationUnavailable
          when widget.action == VerificationAction.checkZone =>
        serverUnreachable,
      _ => verificationMessage(status, clockOff: widget.clockOff),
    };
    final retry = widget.action != VerificationAction.recheck &&
        (outage ||
            status == AuthStatus.androidKeyFailed ||
            (status == AuthStatus.installRevoked && !resumePersonal) ||
            status == AuthStatus.proofInvalid ||
            status == AuthStatus.updateRequired ||
            status == AuthStatus.buildBlocked);
    final openSetup = needsSetup ? widget.openInstallation : null;
    final update = widget.update;
    final hasAction = openSetup != null || update != null;

    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final accent = verificationAccent(context);
    final body = theme.textTheme.bodyMedium!.copyWith(
        color: colors.onSurfaceVariant,
        fontSize: 15,
        height: 1.45,
        letterSpacing: 0);
    final waiting = wait > Duration.zero;
    final primaryStyle = FilledButton.styleFrom(
      minimumSize: const Size.fromHeight(50),
      disabledForegroundColor: colors.onSurfaceVariant,
      backgroundColor: dark ? const Color(0xFF34D399) : accent,
      foregroundColor: dark ? const Color(0xFF022C22) : Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      textStyle: theme.textTheme.titleSmall!
          .copyWith(fontSize: 16, fontWeight: FontWeight.w600),
    );
    void goOffline() => Navigator.pop(context, StartChoice.offline);
    void tryAgain() => Navigator.pop(context, StartChoice.retry);
    final seconds =
        (wait.inMicroseconds / Duration.microsecondsPerSecond).ceil();
    final retryLabel = switch (widget.action) {
      _ when waiting =>
        'Retry in $seconds ${seconds == 1 ? 'second' : 'seconds'}',
      VerificationAction.upload when outage => 'Retry upload',
      VerificationAction.checkZone => 'Retry zone check',
      _ when outage => 'Retry verification',
      _ => 'Try again',
    };
    final guidance = switch (widget.action) {
      VerificationAction.connect =>
        'Offline mode saves this drive on your phone. To upload it later, go to Settings › Data › Offline Sessions.',
      VerificationAction.upload
          when status == AuthStatus.verificationUnavailable =>
        'Your recording is safe on this phone. Retrying won’t create duplicates.',
      VerificationAction.upload =>
        'Your recordings stay on this phone. You decide when to retry the upload.',
      VerificationAction.checkZone ||
      VerificationAction.goOnline =>
        'Offline mode stays on.',
      VerificationAction.recheck => null,
    };
    final compact = MediaQuery.sizeOf(context).width < 355;
    return Dialog(
      backgroundColor: colors.surface,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      constraints: const BoxConstraints(maxWidth: 400),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      child: SingleChildScrollView(
        padding:
            EdgeInsets.symmetric(horizontal: compact ? 16 : 22, vertical: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(children: [
              Expanded(
                  child: Semantics(
                header: true,
                child: Text(
                    verificationTitle(status,
                        clockOff: widget.clockOff, androidKeyRetry: keyRetry),
                    style: theme.textTheme.titleLarge!.copyWith(
                        fontSize: compact ? 19 : 22,
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.4)),
              )),
              IconButton(
                tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                alignment: Alignment.centerRight,
                padding: EdgeInsets.zero,
                icon: const Icon(Icons.close_rounded, size: 22),
                onPressed: () => Navigator.pop(context),
              ),
            ]),
            const SizedBox(height: 8),
            Text(message, style: body),
            if (request != null) ...[
              const SizedBox(height: 4),
              UploadReviewLink(request: request, body: body),
            ],
            if (guidance != null) ...[
              Divider(color: colors.outline, height: request == null ? 32 : 24),
              Text(guidance, style: body),
            ],
            if (hasAction || allowOffline || retry) const SizedBox(height: 18),
            if (openSetup != null)
              FilledButton(
                style: primaryStyle,
                onPressed: () {
                  Navigator.pop(context);
                  openSetup();
                },
                child: const Text('Installation Status'),
              ),
            if (update != null)
              FilledButton(
                style: primaryStyle,
                onPressed: () async {
                  try {
                    await launchUrl(update.uri,
                        mode: LaunchMode.externalApplication);
                  } catch (_) {}
                },
                child: Text(update.label, textAlign: TextAlign.center),
              ),
            if (allowOffline)
              if (hasAction)
                TextButton.icon(
                  style: TextButton.styleFrom(foregroundColor: accent),
                  onPressed: goOffline,
                  icon: const Icon(OfflineModeToggle.goOfflineIcon, size: 18),
                  label: const Text(OfflineModeToggle.goOfflineLabel),
                )
              else
                FilledButton.icon(
                  style: primaryStyle,
                  onPressed: goOffline,
                  icon: const Icon(OfflineModeToggle.goOfflineIcon, size: 18),
                  label: const Text(OfflineModeToggle.goOfflineLabel),
                ),
            if (retry)
              if (!allowOffline && !hasAction)
                FilledButton(
                  style: primaryStyle,
                  onPressed: waiting ? null : tryAgain,
                  child: Text(retryLabel, textAlign: TextAlign.center),
                )
              else ...[
                const SizedBox(height: 4),
                TextButton(
                  style: TextButton.styleFrom(
                      foregroundColor: accent,
                      disabledForegroundColor: colors.onSurfaceVariant),
                  onPressed: waiting ? null : tryAgain,
                  child: Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 5,
                    children: [
                      if (!waiting && status == AuthStatus.installRevoked)
                        Text('Access restored?',
                            style: theme.textTheme.bodyMedium!
                                .copyWith(color: colors.onSurfaceVariant)),
                      Text(retryLabel, textAlign: TextAlign.center),
                    ],
                  ),
                ),
              ],
          ],
        ),
      ),
    );
  }
}

Color verificationAccent(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF6EE7B7)
        : const Color(0xFF047857);

String? reviewRequest(AuthStatus? status) => switch (status) {
      AuthStatus.installRevoked =>
        'Please review the upload block on my copy of MeshMapper.',
      AuthStatus.radioRevoked => 'Please review the upload block on my radio.',
      AuthStatus.accountSuspended =>
        'Please review the suspension of uploads on my account.',
      AuthStatus.approvalDeclined =>
        'Please review my declined request for upload access.',
      _ => null,
    };

class UploadReviewLink extends StatefulWidget {
  const UploadReviewLink(
      {super.key, required this.request, required this.body});
  final String request;
  final TextStyle body;

  @override
  State<UploadReviewLink> createState() => _UploadReviewLinkState();
}

class _UploadReviewLinkState extends State<UploadReviewLink> {
  // Email review works without an upload grant and carries no identifiers.
  static const _address = ServerConfig.supportEmail;
  bool _showAddress = false;
  bool _copied = false;

  Future<void> _email(String request) async {
    final draft = Uri(
      scheme: 'mailto',
      path: _address,
      query: 'subject=MeshMapper%20upload%20access%20review'
          '&body=${Uri.encodeComponent(request)}',
    );
    try {
      if (await launchUrl(draft, mode: LaunchMode.externalApplication)) return;
    } on Exception {
      // Some platforms throw when there is no mail app, others return false.
    }
    if (mounted) setState(() => _showAddress = true);
  }

  Future<void> _copyAddress() async {
    try {
      await Clipboard.setData(const ClipboardData(text: _address));
      if (mounted) setState(() => _copied = true);
    } on PlatformException {
      // The visible address can still be selected by hand.
    }
  }

  @override
  Widget build(BuildContext context) {
    final body = widget.body;
    final accent = verificationAccent(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (_showAddress) ...[
        const SizedBox(height: 8),
        Text('No email app opened. Send your request to', style: body),
        Row(children: [
          Expanded(
              child: SelectableText(_address,
                  style: body.copyWith(
                      color: accent, fontWeight: FontWeight.w600))),
          IconButton(
            tooltip: _copied ? 'Copied' : 'Copy email address',
            icon: Icon(_copied ? Icons.check_rounded : Icons.copy_rounded),
            onPressed: _copyAddress,
          ),
        ]),
      ] else
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => _email(widget.request),
            style: TextButton.styleFrom(
                foregroundColor: accent, padding: EdgeInsets.zero),
            icon: const Icon(Icons.mail_outline_rounded, size: 20),
            label: const Text('Request review by email'),
          ),
        ),
    ]);
  }
}
