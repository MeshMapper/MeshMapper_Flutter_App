import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/repeater.dart';
import '../../providers/app_state_provider.dart';
import '../../services/portal_account_service.dart';
import '../../services/app_auth/grant_coordinator.dart';
import '../../services/app_auth/enrollment_client.dart';
import '../../services/app_auth/models.dart';
import '../../widgets/verification_dialog.dart';
import '../../services/repeater_admin/repeater_admin_models.dart';
import '../../services/server_config.dart';
import '../../utils/debug_logger_io.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/repeater_admin_sheet.dart';
import 'account_overview_widgets.dart';
import 'settings_section_card.dart';

/// Settings folder: MeshMapper Account.
class AccountSettingsPage extends StatefulWidget {
  const AccountSettingsPage({super.key});

  @override
  State<AccountSettingsPage> createState() => _AccountSettingsPageState();
}

class _AccountSettingsPageState extends State<AccountSettingsPage> {
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    // Opening the page is the natural moment to catch up on points and
    // awards. Non-forced: the service's once-an-hour throttle bounds the
    // writes this makes to the portal's auth DB, and it returns at once when
    // signed out.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final appState = context.read<AppStateProvider>();
      if (appState.isPortalLoggedIn) {
        debugLog('[ACCOUNT] Account page opened, refreshing');
        unawaited(appState.refreshPortalAccount());
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    final isAutoMode = appState.autoPingEnabled;
    final connectedPubkey =
        appState.isConnected ? appState.devicePublicKey?.toUpperCase() : null;
    final overview = appState.portalOverview;

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        title: const Text('MeshMapper Account', style: TextStyle(fontSize: 18)),
        actions: [
          if (appState.isPortalLoggedIn)
            IconButton(
              icon: _refreshing
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh),
              tooltip: 'Refresh',
              onPressed: _refreshing
                  ? null
                  : () => _refreshPortalAccount(context, appState),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
        children: [
          if (isAutoMode) const AutoPingLockBanner(),
          SettingsSectionCard(title: 'Account', children: [
            if (!appState.isPortalLoggedIn)
              ListTile(
                leading: const Icon(Icons.account_circle_outlined),
                title: const Text('Sign in to MyMeshMapper'),
                subtitle: const Text(
                    'Link your radios so wardriving counts toward your account'),
                trailing: const Icon(Icons.open_in_new, size: 18),
                onTap: () => _startPortalSignIn(context, appState),
              )
            else ...[
              ListTile(
                leading: const Icon(Icons.account_circle, color: Colors.green),
                title: Text(appState.portalAccount?.displayName ?? 'Signed in'),
                subtitle: Text('@${appState.portalAccount?.username ?? ''}'),
              ),
              ListTile(
                leading: const Icon(Icons.logout, color: Colors.orange),
                title: const Text('Sign Out'),
                subtitle: const Text('Keeps your linked devices on the server'),
                onTap: () => _showPortalSignOutConfirmation(context, appState),
              ),
            ],
          ]),
          if (appState.grants case final grants?)
            _uploadAccess(context, appState, grants),
          if (appState.isPortalLoggedIn && overview != null)
            AccountOverviewCard(
              overview: overview,
              companionCount: appState.portalCompanions.length,
            ),
          if (appState.isPortalLoggedIn)
            SettingsSectionCard(title: 'Devices', children: [
              ListTile(
                leading: Icon(
                  appState.isCurrentDeviceLinked ? Icons.link : Icons.link_off,
                  color: appState.isCurrentDeviceLinked
                      ? Colors.green
                      : Colors.grey,
                ),
                title: const Text('This Device'),
                subtitle: Text(
                  !appState.isConnected
                      ? 'Connect a device to link it'
                      : appState.isCurrentDeviceLinked
                          ? 'Linked to your account'
                          : 'Not linked',
                ),
                trailing: !appState.isConnected
                    ? null
                    : appState.isCurrentDeviceLinked
                        ? TextButton(
                            onPressed: isAutoMode
                                ? null
                                : () => _unlinkPortalDevice(context, appState),
                            child: const Text('Unlink'),
                          )
                        : TextButton(
                            // Linking drives the radio (CMD_SIGN), so it
                            // follows this screen's auto-ping lock.
                            onPressed: isAutoMode
                                ? null
                                : () => _linkPortalDevice(context, appState),
                            child: const Text('Link now'),
                          ),
              ),
              const Divider(height: 1),
              if (appState.portalCompanions.isEmpty)
                const ListTile(
                  leading: Icon(Icons.devices_other),
                  title: Text('No companions linked yet'),
                  subtitle: Text(
                      'Link a radio so its wardriving counts toward your account'),
                )
              else
                for (final companion in appState.portalCompanions)
                  CompanionTile(
                    companion: companion,
                    isConnected: companion.pubkey == connectedPubkey,
                  ),
              // Linked points follow the region leaderboard, which can lag up
              // to 24 hours, so a fresh link looks empty for a while.
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: Text(
                  'Points from a newly linked radio move onto your account '
                  'the next time the leaderboard updates, which can take up '
                  'to 24 hours.',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
              ),
              if (appState.hasPortalLinkResets)
                ListTile(
                  leading: const Icon(Icons.replay),
                  title: const Text('Re-enable Link Prompts'),
                  subtitle: const Text('Ask again for declined or unsupported '
                      'devices'),
                  onTap: () => _resetPortalDeclines(context, appState),
                ),
            ]),
          // Repeaters this account has logged in to. The rows come from the
          // local claim cache, so the card shows with no radio connected.
          SettingsSectionCard(title: 'My Repeaters', children: [
            if (appState.repeaterClaims.isEmpty)
              const ListTile(
                leading: Icon(Icons.cell_tower),
                title: Text('No repeaters claimed yet'),
                subtitle: Text('Pick a repeater on the map and tap Manage to '
                    'log in with its admin password'),
              )
            else
              for (final claim in appState.repeaterClaims)
                ListTile(
                  leading: const Icon(Icons.cell_tower),
                  title: Text(claim.name.isEmpty
                      ? claim.repeaterHex.substring(0, 8)
                      : claim.name),
                  subtitle: Text('${claim.repeaterHex.substring(0, 8)}'
                      '${claim.regionLabel != null ? '  ${claim.regionLabel}' : ''}'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openClaim(context, appState, claim),
                ),
          ]),
        ],
      ),
    );
  }

  /// Opens the manage sheet for a claimed repeater from the account page.
  /// Refuses through the shared block reason, the same gate the map's Manage
  /// button uses.
  Future<void> _openClaim(BuildContext context, AppStateProvider appState,
      RepeaterClaim claim) async {
    final block = appState.repeaterAdminBlockReason;
    if (block != null) {
      AppToast.error(context, block);
      return;
    }
    // Position from the loaded list when the zone has it; the contact the
    // radio may need to add carries it. (0, 0) is the API's "unknown".
    Repeater? known;
    for (final r in appState.repeaters) {
      if (r.hexId.toUpperCase() == claim.repeaterHex) {
        known = r;
        break;
      }
    }
    final target = known != null
        ? RepeaterTarget.fromRepeater(known)
        : RepeaterTarget(
            hexId: claim.repeaterHex, name: claim.name, lat: 0, lon: 0);
    await showRepeaterAdminSheet(context, target);
  }

  Future<void> _startPortalSignIn(
      BuildContext context, AppStateProvider appState) async {
    debugLog('[ACCOUNT] Opening the portal sign-in page');
    final launched = await appState.beginPortalSignIn();
    if (!context.mounted) return;
    if (launched) {
      AppToast.info(context, 'Finish signing in, then return to the app');
    } else {
      AppToast.error(context, 'Could not open the browser');
    }
  }

  Future<void> _linkPortalDevice(
      BuildContext context, AppStateProvider appState) async {
    AppToast.info(context, 'Linking this device...');
    final outcome = await appState.startManualDeviceLink();
    if (!context.mounted) return;
    switch (outcome.status) {
      case PortalLinkStatus.linked:
        AppToast.success(
          context,
          'Linked to ${outcome.accountName ?? 'your MeshMapper account'}. '
          'Its points move over at the next leaderboard update, within 24 '
          'hours.',
          duration: const Duration(seconds: 6),
        );
      case PortalLinkStatus.adoptionRequired:
        AppToast.warning(
          context,
          'Claim your ${outcome.adoptionDeviceCount} placeholder device(s) at '
          '${ServerConfig.portalHost} first',
          duration: const Duration(seconds: 6),
        );
      case PortalLinkStatus.alreadyLinkedOtherAccount:
        AppToast.error(context, 'This radio is linked to a different account');
      case PortalLinkStatus.unauthorized:
        AppToast.error(context, 'Signed out. Please sign in again');
      case PortalLinkStatus.skipped:
      case PortalLinkStatus.failed:
        // A manual tap deserves feedback even though the automatic path is
        // deliberately silent. When the portal named a wait, say it: retrying
        // inside the block only re-arms a fresh penalty.
        final wait = outcome.retryAfter;
        if (wait != null) {
          AppToast.warning(
              context, 'Too many attempts. Try again in ${_waitLabel(wait)}.');
        } else if (outcome.radioCouldNotSign) {
          // Waiting never helps here: some fork firmware can only sign
          // again after a reboot.
          AppToast.error(
            context,
            'Your radio could not sign the link request. Reboot the radio '
            'and try again.',
            duration: const Duration(seconds: 6),
          );
        } else {
          AppToast.error(context, 'Could not link right now. Try again later');
        }
    }
  }

  /// Round a backoff up to a whole unit the user can act on.
  String _waitLabel(Duration wait) {
    if (wait.inSeconds < 60) return '${wait.inSeconds}s';
    return '${(wait.inSeconds / 60).ceil()} min';
  }

  Future<void> _unlinkPortalDevice(
      BuildContext context, AppStateProvider appState) async {
    final ok = await appState.unlinkCurrentDevice();
    if (!context.mounted) return;
    if (ok) {
      AppToast.success(
        context,
        'Device unlinked. Its points leave your account the next time the '
        'leaderboard updates, which can take up to 24 hours.',
        duration: const Duration(seconds: 6),
      );
    } else {
      AppToast.error(context, 'Could not unlink right now');
    }
  }

  Future<void> _refreshPortalAccount(
      BuildContext context, AppStateProvider appState) async {
    setState(() => _refreshing = true);
    final ok = await appState.refreshPortalAccount(force: true);
    if (!mounted) return;
    setState(() => _refreshing = false);
    if (!context.mounted) return;
    // A rate-limited refresh makes no request, so the toast below would claim
    // a refresh that never happened, which reads as a dead button and invites
    // more tapping. Every tap during a block extends it server-side.
    final backoff = appState.portalRefreshBackoff;
    if (backoff != null) {
      AppToast.error(context,
          'Too many refreshes. Try again in ${_formatBackoff(backoff)}.');
      return;
    }
    if (ok) {
      AppToast.simple(context, 'Account refreshed');
    } else {
      AppToast.error(context, 'Could not refresh right now');
    }
  }

  /// Rounded up: telling someone to wait "0 minutes" is worse than telling
  /// them to wait a beat longer than they have to.
  String _formatBackoff(Duration backoff) {
    if (backoff.inSeconds < 60) return '${backoff.inSeconds + 1} seconds';
    final minutes = (backoff.inSeconds / 60).ceil();
    return minutes == 1 ? '1 minute' : '$minutes minutes';
  }

  Future<void> _resetPortalDeclines(
      BuildContext context, AppStateProvider appState) async {
    await appState.resetLinkPromptDeclines();
    if (!context.mounted) return;
    AppToast.success(context, 'Link prompts re-enabled');
  }

  Widget _uploadAccess(BuildContext context, AppStateProvider appState,
      GrantCoordinator access) {
    final status = access.status;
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
    final paused = access.needsRecovery || status != null;
    final showConsent = access.canConsent;
    final canReturn = access.requiresReauthentication &&
        access.sameAccount != false &&
        !showConsent;
    final mayChange = enabled &&
        !appState.isConnected &&
        !appState.isAutoReconnecting &&
        !appState.isUploadingOfflineSession;
    final summary = access.awaitingConsent
        ? 'Finish authorizing uploads in your browser or cancel this request.'
        : status != null
            ? verificationMessage(status, clockOff: access.clockOff)
            : personal && active
                ? 'This installation uses a personal approval.'
                : access.enrolled
                    ? 'Verified independently. Portal sign-out does not interrupt mapping.'
                    : 'Online mapping checks this installation. You can record offline at any time.';

    Future<void> run(Future<void> Function() action) async {
      try {
        await action();
      } on GrantFailure catch (failure) {
        if (!context.mounted || appState.grants != access) return;
        final delay = failure.retryAfter;
        AppToast.error(
            context,
            delay == null
                ? verificationMessage(failure.status, clockOff: access.clockOff)
                : 'Try again in ${_formatBackoff(delay)}.');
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
                  : 'Allow personal uploads?';
      final account = user == null ? 'your signed-in account' : '@$user';
      final explanation = replace
          ? '$account will replace ${name == null ? "the previous upload account" : "@$name"}. '
              'Returning to the previous account will require a new approval. '
              'Saved drives stay local until you choose Upload.'
          : returning
              ? 'Sign in to the same account in your browser to keep the existing approval or pending request.'
              : rotating
                  ? 'Confirm the same account in your browser. The new key keeps this installation and its approval.'
                  : 'You are asking to submit your own drives using $account. '
                      'This privately associates your account with this installation. '
                      'You can withdraw permission in the portal under Connected apps.';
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

    return SettingsSectionCard(title: 'Upload access', children: [
      ListTile(
        leading:
            Icon(paused ? Icons.pause_circle_outline : Icons.verified_outlined),
        title: Text(active && name != null
            ? 'Personal uploads with @$name'
            : personal
                ? 'Personal uploads'
                : 'Installation verification'),
        subtitle: Text(summary),
      ),
      if (access.keyMissing)
        ListTile(
          title: const Text('Installation key missing'),
          subtitle: const Text(
              'A new installation needs fresh verification or a new personal approval. '
              'Your saved drives stay on this phone.'),
          trailing: TextButton(
              onPressed:
                  mayChange ? () => run(access.startFreshInstallation) : null,
              child: const Text('Start fresh')),
        )
      else if (access.awaitingConsent)
        TextButton(
            onPressed: enabled ? () => run(access.cancelConsent) : null,
            child: const Text('Cancel request'))
      else ...[
        if (!access.requiresReauthentication &&
            (access.needsRecovery ||
                status == AuthStatus.approvalPending ||
                status == AuthStatus.verificationUnavailable ||
                status == AuthStatus.rateLimited ||
                status == AuthStatus.proofInvalid ||
                status == AuthStatus.installRevoked && !personal ||
                status == AuthStatus.updateRequired ||
                status == AuthStatus.buildBlocked ||
                status == AuthStatus.deviceUnsupported))
          TextButton(
              onPressed: enabled
                  ? () => run(() async {
                        await access.verifyAgain();
                      })
                  : null,
              child: Text(status == AuthStatus.approvalPending
                  ? 'Check approval'
                  : 'Try again')),
        if ((showConsent || canReturn) && !appState.isPortalLoggedIn)
          TextButton(
              onPressed: mayChange
                  ? () => _startPortalSignIn(context, appState)
                  : null,
              child: const Text('Sign in for uploads')),
        if (showConsent && appState.isPortalLoggedIn)
          TextButton(
              onPressed:
                  mayChange ? () => confirm(AuthPurpose.portalConsent) : null,
              child: const Text('Request personal uploads')),
        if (canReturn && appState.isPortalLoggedIn)
          TextButton(
              onPressed:
                  mayChange ? () => confirm(AuthPurpose.portalReauth) : null,
              child: const Text('Sign back in for uploads')),
        if (access.canManageApplication &&
            appState.isPortalLoggedIn &&
            access.sameAccount != true)
          TextButton(
              onPressed:
                  mayChange ? () => confirm(AuthPurpose.portalReplace) : null,
              child: Text(user == null
                  ? 'Change upload account'
                  : 'Change upload account to @$user')),
        if (personal && access.enrolled && active && !paused) ...[
          TextButton(
              onPressed: mayChange ? () => confirm(AuthPurpose.rotate) : null,
              child: const Text('Rotate installation key')),
          TextButton(
              onPressed: mayChange
                  ? () => run(() async {
                        await access.verifyAgain(rotate: true);
                      })
                  : null,
              child: const Text('Check for verified access')),
        ],
      ],
    ]);
  }

  void _showPortalSignOutConfirmation(
      BuildContext context, AppStateProvider appState) {
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Sign Out'),
        content: Text(appState.grants?.personal == true
            ? 'Sign out on this phone? Uploads pause until you sign back in. Your radios stay linked.'
            : 'Sign out of MyMeshMapper on this phone? Your radios stay linked and verified uploads continue.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              appState.portalSignOut();
            },
            style: TextButton.styleFrom(foregroundColor: Colors.orange),
            child: const Text('Sign Out'),
          ),
        ],
      ),
    );
  }
}
