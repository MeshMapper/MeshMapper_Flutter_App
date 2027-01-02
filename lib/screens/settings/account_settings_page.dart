import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../models/repeater.dart';
import '../../providers/app_state_provider.dart';
import '../../services/portal_account_service.dart';
import '../../services/repeater_admin/repeater_admin_models.dart';
import '../../services/server_config.dart';
import '../../utils/debug_logger_io.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/repeater_admin_sheet.dart';
import 'account_overview_widgets.dart';
import 'portal_actions.dart';
import 'settings_section_card.dart';

/// Settings folder: MeshMapper Account.
class AccountSettingsPage extends StatefulWidget {
  const AccountSettingsPage({super.key});

  @override
  State<AccountSettingsPage> createState() => _AccountSettingsPageState();
}

class _AccountSettingsPageState extends State<AccountSettingsPage>
    with WidgetsBindingObserver {
  String? _deletionPortal;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || _deletionPortal == null) return;
    final portal = _deletionPortal;
    _deletionPortal = null;
    final app = context.read<AppStateProvider>();
    // Only the portal can invalidate a login. Returning from Cancel or a
    // failed browser launch must never sign out a working account.
    if (portal == ServerConfig.portalUrl && app.isPortalLoggedIn) {
      unawaited(app.refreshPortalAccount(force: true));
    }
  }

  Future<void> _reviewDeletion() async {
    final portal = ServerConfig.portalUrl;
    _deletionPortal = portal;
    try {
      if (await launchUrl(Uri.parse('$portal/delete-account/'),
          mode: LaunchMode.externalApplication)) {
        return;
      }
    } catch (_) {
      // No browser available. Show the same safe URL for a manual visit.
    }
    if (!mounted) return;
    _deletionPortal = null;
    AppToast.error(context, 'Open $portal/delete-account/ in your browser.');
  }

  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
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
    final account = appState.portalAccount;
    final claims = appState.portalRepeaterClaims;
    final overview = appState.portalOverview;
    final accountTitle = ServerConfig.isDev ? 'MeshMapper Development' : 'Account';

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
          SettingsSectionCard(title: accountTitle, children: [
            if (ServerConfig.isDev)
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 8, 16, 4),
                child: Text('Development accounts are separate from Live. '
                    'You can map without signing in.'),
              ),
            if (!appState.isPortalLoggedIn)
              ListTile(
                leading: const Icon(Icons.account_circle_outlined),
                title: Text(ServerConfig.isDev
                    ? 'Sign in or create a Development account'
                    : 'Sign in to MyMeshMapper'),
                subtitle: Text(appState.portalSignInInterrupted
                    ? 'Couldn’t reach MyMeshMapper. Tap to sign in again.'
                    : 'Link your radios so wardriving counts toward your account'),
                trailing: const Icon(Icons.open_in_new, size: 18),
                onTap: () => startPortalSignIn(context, appState),
              )
            else ...[
              ListTile(
                leading: Icon(Icons.account_circle,
                    color: account == null ? null : Colors.green),
                title: Text(account?.displayName ?? 'Sign-in not confirmed'),
                subtitle: Text(account == null
                    ? 'Refresh to check your saved sign-in.'
                    : '@${account.username}'),
              ),
              ListTile(
                leading: const Icon(Icons.logout, color: Colors.orange),
                title: const Text('Sign Out'),
                subtitle: const Text('Keeps your linked devices on the server'),
                onTap: () => _showPortalSignOutConfirmation(context, appState),
              ),
              ListTile(
                textColor: Theme.of(context).colorScheme.error,
                iconColor: Theme.of(context).colorScheme.error,
                leading: const Icon(Icons.delete_outline),
                title: const Text('Delete account'),
                subtitle: Text(
                  account != null && account.username.isNotEmpty
                      ? 'Confirm @${account.username} in your browser'
                      : 'Confirm your account in your browser',
                  style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
                trailing: const Icon(Icons.open_in_new, size: 18),
                onTap: _reviewDeletion,
              ),
            ],
          ]),
          if (account != null && overview != null)
            AccountOverviewCard(
              overview: overview,
              companionCount: appState.portalCompanions.length,
            ),
          if (account != null)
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
          // Claims belong to the radio. Hide the cache here until the portal
          // confirms a login, without changing radio administration on the map.
          if (account != null)
            SettingsSectionCard(title: 'My Repeaters', children: [
              if (claims.isEmpty)
                const ListTile(
                  leading: Icon(Icons.cell_tower),
                  title: Text('No cached claims for linked radios'),
                  subtitle: Text('Pick a repeater on the map and tap Manage to '
                      'log in with its admin password'),
                )
              else
                for (final claim in claims)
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

  Future<void> _linkPortalDevice(
      BuildContext context, AppStateProvider appState) async {
    final radio = appState.devicePublicKey;
    final account = appState.portalAccount?.id;
    final proceed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Link this radio?'),
        content: const Text('If the radio or your account is Private, your '
            'whole account and all linked radios will be Private.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Link')),
        ],
      ),
    );
    if (!context.mounted || proceed != true || radio != appState.devicePublicKey ||
        account != appState.portalAccount?.id) {
      return;
    }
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
          'Too many refreshes. Try again in ${formatPortalBackoff(backoff)}.');
      return;
    }
    if (ok) {
      AppToast.simple(context, 'Account refreshed');
    } else {
      AppToast.error(context, 'Could not refresh right now');
    }
  }

  Future<void> _resetPortalDeclines(
      BuildContext context, AppStateProvider appState) async {
    await appState.resetLinkPromptDeclines();
    if (!context.mounted) return;
    AppToast.success(context, 'Link prompts re-enabled');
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
