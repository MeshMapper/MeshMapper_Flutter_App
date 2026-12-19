import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_auth/enrollment_client.dart';
import '../services/app_auth/grant_coordinator.dart';
import '../services/app_auth/models.dart';
import '../services/server_config.dart';
import '../utils/store_links.dart';

String verificationMessage(AuthStatus status, {bool clockOff = false}) =>
    switch (status) {
      AuthStatus.approvalPending =>
        'Your upload request is waiting for review. Check the decision in Account settings.',
      AuthStatus.signInRequired =>
        'Sign in again in Account settings. Use the same account to keep your approval.',
      AuthStatus.consentWithdrawn =>
        'Upload permission was withdrawn. Sign in and request a new approval in Account settings.',
      AuthStatus.accountSuspended =>
        'Uploads for this account are suspended. A MeshMapper admin can review your access.',
      AuthStatus.approvalDeclined =>
        'Your request to upload was declined. You can ask a MeshMapper admin to review the decision.',
      AuthStatus.installRevoked =>
        'This copy of MeshMapper can’t upload drives until an admin restores access. You don’t need to reinstall the app.',
      AuthStatus.radioRevoked =>
        'Uploads from this radio are blocked. A MeshMapper admin can review the block.',
      AuthStatus.verificationUnsupported =>
        'This installation could not be verified. You can request personal uploads in Account settings.',
      AuthStatus.deviceUnsupported =>
        'This phone or this build of the app cannot prove that it runs the official MeshMapper app, so it cannot be verified automatically. '
            'You can sign in and request personal uploads for this installation in Account settings. MeshMapper decides each request.',
      AuthStatus.buildBlocked ||
      AuthStatus.updateRequired =>
        'Update MeshMapper through your original app source to continue.',
      AuthStatus.proofInvalid => clockOff
          ? "Check the phone's date and time. They differ from the server by more than a minute, "
              'so uploads cannot be verified. Turn on automatic date and time in your phone settings, then try again.'
          : 'Verification failed. Check your device clock and app version, then try again. Contact support if this continues.',
      AuthStatus.operationConflict =>
        'The server has a different record of this upload. Keep the recording and contact support.',
      _ => 'Verification is temporarily unavailable.',
    };

Future<StartChoice?> showVerificationDialog(
        BuildContext context, GrantFailure failure,
        {required bool allowOffline,
        StoreLink? update,
        VoidCallback? account,
        bool clockOff = false}) =>
    showDialog<StartChoice>(
        context: context,
        builder: (_) => VerificationDialog(
            failure: failure,
            allowOffline: allowOffline,
            update: update,
            account: account,
            clockOff: clockOff));

class VerificationDialog extends StatefulWidget {
  const VerificationDialog(
      {super.key,
      required this.failure,
      required this.allowOffline,
      this.update,
      this.account,
      this.clockOff = false});
  final GrantFailure failure;
  final bool allowOffline;
  final StoreLink? update;
  final VoidCallback? account;

  /// The refusal came with evidence that the phone's clock is wrong.
  final bool clockOff;

  @override
  State<VerificationDialog> createState() => _VerificationDialogState();
}

class _VerificationDialogState extends State<VerificationDialog> {
  Timer? _timer;
  late final _until =
      DateTime.now().add(widget.failure.retryAfter ?? Duration.zero);
  @override
  void initState() {
    super.initState();
    if (widget.failure.retryAfter != null) {
      _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!DateTime.now().isBefore(_until)) timer.cancel();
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
    final outage = status == AuthStatus.rateLimited ||
        status == AuthStatus.verificationUnavailable;
    final account = {
      AuthStatus.verificationUnsupported,
      AuthStatus.deviceUnsupported,
      AuthStatus.approvalPending,
      AuthStatus.signInRequired,
      AuthStatus.consentWithdrawn
    }.contains(status);
    final wait = _until.difference(DateTime.now());
    final request = switch (status) {
      AuthStatus.installRevoked =>
        'Please review the upload block on my copy of MeshMapper.',
      AuthStatus.radioRevoked => 'Please review the upload block on my radio.',
      AuthStatus.accountSuspended =>
        'Please review the suspension of uploads on my account.',
      AuthStatus.approvalDeclined =>
        'Please review my declined request for upload access.',
      _ => null,
    };
    if (request != null) {
      return _UploadReviewDialog(
        status: status,
        allowOffline: widget.allowOffline,
        request: request,
        wait: wait,
      );
    }
    // After an update the Server is asked again; on the same build it
    // simply refuses again.
    final retry = outage ||
        status == AuthStatus.proofInvalid ||
        status == AuthStatus.updateRequired ||
        status == AuthStatus.buildBlocked;
    return AlertDialog(
        scrollable: true,
        title: Text(
            outage ? 'Verification temporarily unavailable' : 'Uploads paused'),
        content: Text([
          if (!outage) verificationMessage(status, clockOff: widget.clockOff),
          if (widget.allowOffline)
            'You can record this drive on your phone. Choose Upload later when access is available.'
          else
            'Your recordings stay on this phone.',
          if (wait > Duration.zero) 'Retry in ${wait.inSeconds + 1} seconds.',
        ].join('\n\n')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel')),
          if (widget.allowOffline)
            TextButton(
                onPressed: () => Navigator.pop(context, StartChoice.offline),
                child: const Text('Record offline')),
          if (retry)
            FilledButton(
                onPressed: wait > Duration.zero
                    ? null
                    : () => Navigator.pop(context, StartChoice.retry),
                child: Text(outage ? 'Retry verification' : 'Try again')),
          if (account && widget.account != null)
            FilledButton(
                onPressed: () {
                  Navigator.pop(context);
                  widget.account!();
                },
                child: const Text('Account settings')),
          if (widget.update case final link?)
            FilledButton(
                onPressed: () async {
                  try {
                    await launchUrl(link.uri,
                        mode: LaunchMode.externalApplication);
                  } catch (_) {}
                },
                child: Text(link.label)),
        ]);
  }
}

// The in-app ticket endpoint itself needs an upload grant. A private email
// draft works without one and carries no account, device or drive identifiers.
class _UploadReviewDialog extends StatefulWidget {
  const _UploadReviewDialog({
    required this.status,
    required this.allowOffline,
    required this.request,
    required this.wait,
  });

  final AuthStatus status;
  final bool allowOffline;
  final String request;
  final Duration wait;

  @override
  State<_UploadReviewDialog> createState() => _UploadReviewDialogState();
}

class _UploadReviewDialogState extends State<_UploadReviewDialog> {
  static const _address = ServerConfig.adminEmail;
  bool _showAddress = false;
  bool _copied = false;

  Future<void> _email() async {
    final draft = Uri(
      scheme: 'mailto',
      path: _address,
      query: 'subject=MeshMapper%20upload%20access%20review'
          '&body=${Uri.encodeComponent(widget.request)}',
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
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final accent = dark ? const Color(0xFF6EE7B7) : const Color(0xFF047857);
    final body = theme.textTheme.bodyMedium!.copyWith(
        color: colors.onSurfaceVariant,
        fontSize: 15,
        height: 1.45,
        letterSpacing: 0);
    final waiting = widget.wait > Duration.zero;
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
              Icon(Icons.cloud_off_outlined,
                  size: 26,
                  color:
                      dark ? const Color(0xFFFBBF24) : const Color(0xFFB45309)),
              SizedBox(width: compact ? 8 : 12),
              Expanded(
                  child: Semantics(
                header: true,
                child: Text('Uploads paused',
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
            Text(verificationMessage(widget.status), style: body),
            const SizedBox(height: 4),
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
                  icon:
                      Icon(_copied ? Icons.check_rounded : Icons.copy_rounded),
                  onPressed: _copyAddress,
                ),
              ]),
            ] else
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: _email,
                  style: TextButton.styleFrom(
                      foregroundColor: accent, padding: EdgeInsets.zero),
                  icon: const Icon(Icons.mail_outline_rounded, size: 20),
                  label: const Text('Request review by email'),
                ),
              ),
            Divider(color: colors.outline, height: 24),
            Text(
                widget.allowOffline
                    ? 'Record offline to save this drive on your phone. To upload it later, go to Settings › Data › Offline Sessions.'
                    : 'Your recordings stay on this phone. You decide when to retry the upload.',
                style: body),
            if (widget.allowOffline) ...[
              const SizedBox(height: 18),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(50),
                  backgroundColor: dark ? const Color(0xFF34D399) : accent,
                  foregroundColor:
                      dark ? const Color(0xFF022C22) : Colors.white,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14)),
                  textStyle: theme.textTheme.titleSmall!
                      .copyWith(fontSize: 16, fontWeight: FontWeight.w600),
                ),
                onPressed: () => Navigator.pop(context, StartChoice.offline),
                icon: const Icon(Icons.route_outlined, size: 21),
                label: const Text('Record offline'),
              ),
            ],
            if (widget.status == AuthStatus.installRevoked) ...[
              const SizedBox(height: 4),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: accent),
                onPressed: waiting
                    ? null
                    : () => Navigator.pop(context, StartChoice.retry),
                child: waiting
                    ? Text('Retry in ${widget.wait.inSeconds + 1} seconds')
                    : Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 5,
                        children: [
                          Text('Access restored?',
                              style: theme.textTheme.bodyMedium!
                                  .copyWith(color: colors.onSurfaceVariant)),
                          const Text('Try again'),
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
