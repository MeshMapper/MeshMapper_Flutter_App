import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_auth/enrollment_client.dart';
import '../services/app_auth/grant_coordinator.dart';
import '../services/app_auth/models.dart';
import '../utils/store_links.dart';

const verificationPrivacy =
    'For 90 days after a drive ends, a master administrator can look up which installation submitted it. '
    'Personal uploads also include your account approval. MeshMapper keeps key history, access decisions '
    'and upload receipts without a scheduled expiry. Coverage and credit stay with the radio.';

String verificationMessage(AuthStatus status) => switch (status) {
      AuthStatus.approvalPending =>
        'Your upload request is waiting for review. Check the decision in Account settings.',
      AuthStatus.signInRequired =>
        'Sign in again in Account settings. Use the same account to keep your approval.',
      AuthStatus.consentWithdrawn =>
        'Upload permission was withdrawn. Sign in and request a new approval in Account settings.',
      AuthStatus.accountSuspended ||
      AuthStatus.approvalDeclined =>
        'This account cannot upload. Contact a MeshMapper administrator for review.',
      AuthStatus.installRevoked =>
        'This installation is blocked. Contact a MeshMapper administrator for review. Try again after access is restored.',
      AuthStatus.radioRevoked =>
        'This radio is blocked. Contact a MeshMapper administrator for review.',
      AuthStatus.verificationUnsupported =>
        'This installation could not be verified. You can request personal uploads in Account settings.',
      AuthStatus.buildBlocked ||
      AuthStatus.updateRequired =>
        'Update MeshMapper through your original app source to continue.',
      AuthStatus.proofInvalid =>
        'Verification failed. Check your device clock and app version, then try again. Contact support if this continues.',
      AuthStatus.operationConflict =>
        'The server has a different record of this upload. Keep the recording and contact support.',
      _ => 'Verification is temporarily unavailable.',
    };

Future<StartChoice?> showVerificationDialog(
        BuildContext context, GrantFailure failure,
        {required bool allowOffline,
        StoreLink? update,
        VoidCallback? account}) =>
    showDialog<StartChoice>(
        context: context,
        builder: (_) => VerificationDialog(
            failure: failure,
            allowOffline: allowOffline,
            update: update,
            account: account));

class VerificationDialog extends StatefulWidget {
  const VerificationDialog(
      {super.key,
      required this.failure,
      required this.allowOffline,
      this.update,
      this.account});
  final GrantFailure failure;
  final bool allowOffline;
  final StoreLink? update;
  final VoidCallback? account;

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
      AuthStatus.approvalPending,
      AuthStatus.signInRequired,
      AuthStatus.consentWithdrawn
    }.contains(status);
    final wait = _until.difference(DateTime.now());
    final retry = outage ||
        status == AuthStatus.proofInvalid ||
        status == AuthStatus.installRevoked;
    return AlertDialog(
        scrollable: true,
        title: Text(
            outage ? 'Verification temporarily unavailable' : 'Uploads paused'),
        content: Text([
          if (!outage) verificationMessage(status),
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
