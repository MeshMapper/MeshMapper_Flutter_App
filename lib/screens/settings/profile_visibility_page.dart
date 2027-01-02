import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/app_state_provider.dart';
import '../../services/portal_account_service.dart';
import '../../services/profile_visibility.dart';
import '../../services/server_config.dart';
import 'account_overview_widgets.dart';
import 'settings_section_card.dart';

Future<bool?> explainProfileMigration(BuildContext context) => showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
          title: const Text('Profile Visibility replaces Anonymous Mode'),
          content: const SingleChildScrollView(
              child: Text(
                  'We’ll request a Private profile for each radio you used with Anonymous Mode. '
                  'Once confirmed, only you can view your profile and personal rankings. '
                  'You’ll keep your points and your coverage will still count.\n\n'
                  'MeshMapper will use your radio’s configured name for new sessions and stop '
                  'renaming it. Others may see its name in advertisements. '
                  'Uploads will wait on this phone if verification fails.')),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialog, false),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: const Text('Continue')),
          ],
        ));

String profileSummary(AppStateProvider app) {
  if (!app.isPortalLoggedIn && app.devicePublicKey == null) {
    return 'Connect a radio or sign in';
  }
  final profile = app.ownerProfile;
  final last = profile == null
      ? null
      : profile.hidden
          ? 'Private'
          : 'Public';
  if (app.profilePending != VisibilityIntent.read || app.profileHeld) {
    return last == null ? 'Pending' : '$last · Pending';
  }
  return last ??
      (app.profileBusy ? 'Checking…' : 'Check who can see your profile');
}

class ProfileVisibilityPage extends StatefulWidget {
  const ProfileVisibilityPage({super.key});
  @override
  State<ProfileVisibilityPage> createState() => _ProfileVisibilityPageState();
}

class _ProfileVisibilityPageState extends State<ProfileVisibilityPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final app = context.read<AppStateProvider>();
      if (app.devicePublicKey != null || app.isPortalLoggedIn) {
        app.refreshProfile();
      }
    });
  }

  Future<void> _confirm(
      AppStateProvider app, String radio, String label) async {
    final revision = ServerConfig.revision.value;
    final count = app.offlineSessions
        .where((s) => visibilityKey(s.devicePublicKey) == radio)
        .length;
    final answer = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
                title: const Text('Resume uploads?'),
                content: Text(
                    'Resume uploads for $label, including queued data and $count saved '
                    '${count == 1 ? 'drive' : 'drives'}? Your profile and rankings may be visible to everyone. '
                    'An existing Private profile will stay private. Separate requests to go Private still apply.'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(dialog),
                      child: const Text('Cancel')),
                  FilledButton(
                      onPressed: () => Navigator.pop(dialog, true),
                      child: const Text('Continue Publicly')),
                ]));
    if (mounted && answer == true && revision == ServerConfig.revision.value) {
      await app.declineProfileMigration(radio);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppStateProvider>();
    final target = !app.isPortalLoggedIn && app.devicePublicKey == null
        ? null
        : app.profileTarget;
    final radio = target?.radio;
    final profile = target == null ? null : app.ownerProfile;
    final busy = app.profileBusy;
    final pending = target == null ? VisibilityIntent.read : app.profilePending;
    final migrating = radio != null && app.profileMigrationHeld;
    final held = radio != null && app.profileHeld;
    final name = radio == null
        ? null
        : '${app.displayDeviceName ?? 'Radio'} · ${radio.substring(0, 8)}';
    final owner =
        target?.account == null ? name : app.portalAccount?.displayName;
    final previous = radio == null ? null : app.previousRadioName;
    final overview = profile?.overview;
    return Scaffold(
        appBar: AppBar(title: const Text('Profile Visibility')),
        body: ListView(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
            children: [
              SettingsSectionCard(
                  title: owner ?? 'Profile and rankings',
                  children: [
                    ListTile(
                        leading: Icon(target?.account == null
                            ? Icons.cell_tower
                            : Icons.account_circle_outlined),
                        title: Text(profileSummary(app)),
                        subtitle: Text(target == null
                            ? 'Ownership is unavailable. Connect a radio or sign in to verify your account.'
                            : target.account != null
                                ? 'Applies to all radios linked to your account.'
                                : 'Applies to this radio only. Linked radios require the owner to sign in.')),
                    if (busy) const LinearProgressIndicator(),
                    RadioGroup<bool>(
                        groupValue: profile?.hidden,
                        onChanged: (hidden) {
                          if (hidden == null || app.profileTarget != target) {
                            return;
                          }
                          app.refreshProfile(
                              choice: hidden
                                  ? VisibilityIntent.hide
                                  : VisibilityIntent.publish);
                        },
                        child: Column(children: [
                          RadioListTile<bool>(
                              value: false,
                              enabled: !busy &&
                                  profile != null &&
                                  !held &&
                                  pending != VisibilityIntent.hide,
                              title: const Text('Public'),
                              subtitle: const Text(
                                  'Anyone can view your profile and see you on leaderboards.')),
                          RadioListTile<bool>(
                              value: true,
                              enabled: !busy && target != null,
                              title: const Text('Private'),
                              subtitle: const Text(
                                  'Only you can view your profile and personal rankings. '
                                  'You still earn points and contribute coverage.')),
                        ])),
                    if (target != null && !busy) ...[
                      if (held ||
                          pending == VisibilityIntent.hide ||
                          app.profileUnavailable)
                        ListTile(
                            leading: const Icon(Icons.info_outline),
                            title: Text(held || pending == VisibilityIntent.hide
                                ? 'Uploads on hold'
                                : 'Verification unavailable'),
                            subtitle: Text(held ||
                                    pending == VisibilityIntent.hide
                                ? 'Keep recording on this phone. Verify the radio or sign in to its linked account. If you just linked it, select Private for the account to resume uploads.'
                                : 'Check your connection and ownership. This server or radio may not support verification.')),
                      if (pending == VisibilityIntent.publish)
                        const ListTile(
                            title: Text('Public requested'),
                            subtitle: Text(
                                'Private stays in effect until confirmed. Select Public again to retry.')),
                      if (migrating)
                        TextButton(
                            onPressed: () => Navigator.pop(context),
                            child: const Text('Keep Recording Locally')),
                      TextButton(
                          onPressed: () => app.refreshProfile(),
                          child: Text(held || app.profileUnavailable
                              ? 'Retry Verification'
                              : 'Refresh')),
                      if (migrating)
                        TextButton(
                            onPressed: () => _confirm(app, radio, name!),
                            child: const Text('Continue Publicly')),
                    ],
                  ]),
              if (previous != null)
                SettingsSectionCard(title: 'Radio name', children: [
                  ListTile(
                      title: const Text('This radio is named Anonymous'),
                      subtitle: Text(
                          'To change it, open your companion app and edit the radio name.'
                          '${previous.isEmpty ? '' : ' Previously saved name: $previous.'}')),
                ]),
              if (overview != null)
                AccountOverviewCard(
                    overview: overview,
                    companionCount: target?.account == null
                        ? 1
                        : app.portalCompanions.length),
              if (profile != null) _Rankings(profile),
              Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                      'Visibility does not change coverage, GPS sharing or your radio name. '
                      'MeshMapper receives your radio key and GPS position. Your radio can advertise its name.'
                      '${ServerConfig.isDev ? ' Changes here apply only to Development.' : ''}',
                      style: Theme.of(context).textTheme.bodySmall)),
            ]));
  }
}

class _Rankings extends StatelessWidget {
  const _Rankings(this.profile);
  final OwnerProfile profile;
  @override
  Widget build(BuildContext context) {
    final rows = profile.rankings;
    return SettingsSectionCard(title: 'Personal rankings', children: [
      if (profile.hidden)
        const ListTile(
            leading: Icon(Icons.lock_outline),
            title: Text('Private'),
            subtitle: Text(
                'Only you can see how you compare with public mappers. Your place does not change theirs.')),
      if (rows == null || rows.isEmpty)
        const ListTile(title: Text('Rankings unavailable'))
      else
        for (final row in rows)
          ListTile(
              title: Text('${row.board} · ${row.period}'),
              subtitle: Text('${row.points} points'),
              trailing: Text(row.rank == null
                  ? 'Unranked'
                  : profile.hidden
                      ? 'Would be #${row.rank}'
                      : '#${row.rank}')),
    ]);
  }
}
