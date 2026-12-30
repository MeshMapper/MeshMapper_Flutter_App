import 'dart:io' show File;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:font_awesome_flutter/font_awesome_flutter.dart';
import 'package:intl/intl.dart';

import '../../providers/app_state_provider.dart';
import '../../services/debug_file_logger.dart';
import '../../services/server_config.dart';
import '../../utils/constants.dart';
import '../../utils/share_origin.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/bug_report_dialog.dart';
import '../../widgets/upload_logs_dialog.dart';
import '../onboarding/onboarding_prompt_gate.dart';
import 'settings_section_card.dart';

/// Settings folder: About & Support.
class AboutSettingsPage extends StatefulWidget {
  const AboutSettingsPage({super.key}) : _logs = false;
  const AboutSettingsPage._logPage() : _logs = true;
  final bool _logs;

  @override
  State<AboutSettingsPage> createState() => _AboutSettingsPageState();
}

class _AboutSettingsPageState extends State<AboutSettingsPage> {
  // Developer mode tap counter state
  int _versionTapCount = 0;
  DateTime? _lastVersionTap;

  Future<void> _showUploadLogsDialog(
      BuildContext context, AppStateProvider appState) async {
    final result = await showUploadLogsDialog(context, appState);

    if (!context.mounted || result == null) return;

    if (result.success) {
      String message =
          'Uploaded ${result.uploadedCount} log file${result.uploadedCount == 1 ? '' : 's'}';
      if (result.failedCount > 0) {
        message += ' (${result.failedCount} failed)';
      }
      if (result.refusalMessage != null) {
        message += '. ${result.refusalMessage}';
      }
      AppToast.success(context, message);
    } else if (result.errorMessage != null) {
      AppToast.error(context, result.errorMessage!);
    }
  }

  Future<void> _onVersionTap(AppStateProvider appState) async {
    // Copy version to clipboard on every tap
    Clipboard.setData(ClipboardData(text: AppConstants.appVersion));

    final now = DateTime.now();

    // Reset if last tap was more than 2 seconds ago
    if (_lastVersionTap != null &&
        now.difference(_lastVersionTap!).inSeconds > 2) {
      _versionTapCount = 0;
    }

    _lastVersionTap = now;
    _versionTapCount++;

    if (appState.developerModeEnabled) {
      AppToast.simple(context, 'Version copied to clipboard');
      return;
    }

    if (_versionTapCount >= 7) {
      _versionTapCount = 0;
      final error = await appState.setDeveloperMode(true);
      if (!mounted) return;
      if (error == null) {
        AppToast.success(context, 'Developer mode enabled!');
      } else {
        AppToast.error(context, error);
      }
    } else if (_versionTapCount >= 3) {
      final remaining = 7 - _versionTapCount;
      AppToast.simple(
        context,
        '$remaining taps to enable developer mode',
        duration: const Duration(milliseconds: 800),
      );
    } else {
      AppToast.simple(context, 'Version copied to clipboard');
    }
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        title: Text(widget._logs ? 'Debug Logs' : 'About & Support',
            style: const TextStyle(fontSize: 18)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
        children: [
          if (!widget._logs) ...[
            SettingsSectionCard(title: 'About', children: [
              const ListTile(
                leading: Icon(Icons.info_outline),
                title: Text(AppConstants.appName),
                subtitle: Text('Mesh network coverage mapper'),
              ),
              ListTile(
                leading: const Icon(Icons.new_releases_outlined),
                title: const Text('Version'),
                subtitle: Text(AppConstants.appVersion),
                onTap: () => _onVersionTap(appState),
              ),
            ]),
            SettingsSectionCard(title: 'Links', children: [
              ListTile(
                leading: const Icon(Icons.privacy_tip_outlined),
                title: const Text('Privacy Policy'),
                subtitle: const Text('What we collect and how long we keep it'),
                onTap: () => _launchUrl(ServerConfig.privacyPolicyUrl),
              ),
              ListTile(
                leading: const FaIcon(FontAwesomeIcons.github),
                title: const Text('GitHub'),
                subtitle: const Text('View issues and source code'),
                onTap: () => _launchUrl(
                    'https://github.com/MeshMapper/MeshMapper_Project'),
              ),
              ListTile(
                leading: const FaIcon(FontAwesomeIcons.discord),
                title: const Text('Discord'),
                subtitle: const Text(ServerConfig.isAlpha
                    ? 'Share feedback in the Alpha announcement channel'
                    : 'Join our community chat'),
                onTap: () => _launchUrl('https://discord.gg/D26P6c6QmG'),
              ),
              ListTile(
                leading: const Icon(Icons.groups),
                title: const Text('Community'),
                subtitle: const Text(
                    'Built with contributions from the Greater Ottawa Mesh Radio Enthusiasts community'),
                onTap: () => _launchUrl('https://ottawamesh.ca/'),
              ),
            ]),
            SettingsSectionCard(title: 'Support', children: [
              if (!kIsWeb)
                ListTile(
                  leading: const Icon(Icons.help_outline),
                  title: const Text('Quick Guide'),
                  subtitle:
                      const Text('Learn connections, modes, mapping, and data'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => OnboardingGuidePresenter().showManual(context),
                ),
              if (!ServerConfig.isAlpha)
                ListTile(
                  leading: const Icon(Icons.feedback_outlined),
                  title: const Text('Submit Feedback'),
                  subtitle: const Text('Report bugs or request features'),
                  onTap: () => _showBugReportDialog(context, appState),
                ),
              if (ServerConfig.isAlpha && !kIsWeb)
                ListTile(
                  leading: const Icon(Icons.bug_report_outlined),
                  title: const Text('Debug Logs'),
                  subtitle: Text(_logStatus(appState)),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    await Navigator.push(context, MaterialPageRoute<void>(
                        builder: (_) => const AboutSettingsPage._logPage()));
                    if (context.mounted) await appState.listDebugLogFiles();
                  },
                ),
            ]),
          ],
          // Debug logs are mobile only. The web build keeps no log files.
          if (!kIsWeb && (!ServerConfig.isAlpha || widget._logs))
            SettingsSectionCard(title: widget._logs ? null : 'Debug Logs', children: [
              SwitchListTile(
                secondary: Icon(
                  Icons.bug_report,
                  color: appState.debugLogsEnabled ? Colors.orange : null,
                ),
                title: widget._logs ? const Text('Write logs to file') : Row(
                  children: [
                    const Text('Write logs to file'),
                    if (appState.debugLogsEnabled) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: Colors.orange,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          'LOGGING',
                          style: TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                subtitle: Text(
                  appState.debugLogsEnabled
                      ? 'Writing logs to file'
                      : 'Enable to save debug logs to device',
                ),
                value: appState.debugLogsEnabled,
                onChanged: (value) async {
                  if (value) {
                    await appState.enableDebugLogs();
                  } else {
                    await appState.disableDebugLogs();
                  }
                },
              ),
              if (appState.debugLogsEnabled ||
                  appState.debugLogFiles.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Row(
                    children: [
                      Text(
                        'Log Files',
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                              color: Colors.grey.shade600,
                            ),
                      ),
                      const Spacer(),
                      if (appState.debugLogFiles.isNotEmpty) ...[
                        TextButton.icon(
                          style: ServerConfig.isAlpha
                              ? TextButton.styleFrom(
                                  foregroundColor: Theme.of(context).colorScheme.secondary)
                              : null,
                          icon: const Icon(Icons.cloud_upload, size: 18),
                          label: const Text('Upload'),
                          onPressed: () =>
                              _showUploadLogsDialog(context, appState),
                        ),
                        TextButton.icon(
                          style: ServerConfig.isAlpha
                              ? TextButton.styleFrom(
                                  foregroundColor: Theme.of(context).colorScheme.error)
                              : null,
                          icon: const Icon(Icons.delete_sweep, size: 18),
                          label: const Text('Delete All'),
                          onPressed: () =>
                              _confirmDeleteAllLogs(context, appState),
                        ),
                      ],
                    ],
                  ),
                ),
                if (appState.debugLogFiles.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(
                      'No debug logs yet',
                      style:
                          TextStyle(color: Colors.grey.shade500, fontSize: 13),
                    ),
                  )
                else
                  ...appState.debugLogFiles.map((file) {
                    final filename = file.path.split('/').last;
                    final sizeBytes = file.lengthSync();
                    final isCurrentLog =
                        file.path == DebugFileLogger.currentLogPath;
                    final started = DebugFileLogger.startedAtSeconds(file);
                    final dateStr = started == null
                        ? filename
                        : DateFormat('MMM d, h:mm a').format(
                            DateTime.fromMillisecondsSinceEpoch(started * 1000));
                    final source = DebugFileLogger.ownsFile(file)
                        ? (ServerConfig.isDev ? 'Dev' : 'Live')
                        : 'Older log';

                    String sizeDisplay;
                    final partCount =
                        DebugFileLogger.estimatePartCount(sizeBytes);
                    if (sizeBytes >= DebugFileLogger.maxUploadSizeBytes) {
                      final sizeMb =
                          (sizeBytes / 1024 / 1024).toStringAsFixed(1);
                      sizeDisplay = '$sizeMb MB ($partCount parts)';
                    } else {
                      sizeDisplay =
                          '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
                    }
                    if (isCurrentLog) {
                      sizeDisplay = '$sizeDisplay (current)';
                    }

                    return ListTile(
                      leading: const Icon(Icons.description, size: 20),
                      title:
                          Text('$source · $dateStr', style: const TextStyle(fontSize: 13)),
                      subtitle: Text(
                        sizeDisplay,
                        style: const TextStyle(fontSize: 11),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            icon: const Icon(Icons.visibility, size: 20),
                            onPressed: () =>
                                _showLogViewer(context, appState, file),
                            tooltip: 'View',
                          ),
                          Builder(
                            builder: (buttonContext) => IconButton(
                              icon: const Icon(Icons.share, size: 20),
                              onPressed: () => appState.shareDebugLog(file,
                                  sharePositionOrigin:
                                      globalRectOf(buttonContext)),
                              tooltip: 'Share',
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
              ],
            ]),
        ],
      ),
    );
  }

  Future<void> _launchUrl(String url) async {
    final uri = Uri.parse(url);
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
    } catch (e) {
      debugPrint('[SETTINGS] Failed to launch URL: $url - $e');
    }
    if (mounted) AppToast.error(context, 'Couldn’t open $url');
  }

  Future<void> _showBugReportDialog(
      BuildContext context, AppStateProvider appState) async {
    final result = await showBugReportDialog(context, appState);

    if (!context.mounted || result == null) return;

    if (result.success) {
      // Build success message
      String message = 'Feedback submitted successfully';
      if (result.uploadedFileCount > 0) {
        message += ' with ${result.uploadedFileCount} log file(s)';
      }
      if (result.failedFileCount > 0) {
        message += ' (${result.failedFileCount} failed)';
      }
      if (result.errorMessage != null) {
        // The server's own words when it refused the log files.
        message += '. ${result.errorMessage}';
      }

      AppToast.success(
        context,
        message,
        duration: const Duration(seconds: 5),
        actionLabel: result.issueUrl != null ? 'View' : null,
        onAction:
            result.issueUrl != null ? () => _launchUrl(result.issueUrl!) : null,
      );
    } else if (result.errorMessage != null) {
      AppToast.error(
        context,
        'Failed: ${result.errorMessage}',
        duration: const Duration(seconds: 4),
      );
    }
  }

  String _logStatus(AppStateProvider app) {
    final count = app.debugLogFiles.length;
    if (count == 0) return app.debugLogsEnabled ? 'Logging enabled' : 'Off';
    final files = count == 1 ? 'file' : 'files';
    return app.debugLogsEnabled
        ? 'Logging enabled · $count $files'
        : '$count saved $files';
  }

  /// Confirm deletion of all debug logs
  void _confirmDeleteAllLogs(BuildContext context, AppStateProvider appState) {
    final count = appState.debugLogFiles.length;
    final restart = appState.debugLogsEnabled;
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete All Logs?'),
        content: Text(
          ServerConfig.isAlpha
              ? 'This will delete $count saved log ${count == 1 ? 'file' : 'files'}. '
                '${restart ? 'Logging will continue in a new file.' : 'Logging will stay off.'}'
              : 'Delete $count debug log files?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(dialogContext);
              final deleted = await appState.deleteAllDebugLogs();
              if (!context.mounted || !ServerConfig.isAlpha) return;
              if (!deleted || (restart && !appState.debugLogsEnabled)) {
                AppToast.error(context, [
                  if (!deleted) 'Some log files could not be deleted.',
                  if (restart && !appState.debugLogsEnabled) 'Logging could not restart.',
                ].join(' '));
              }
            },
            style: ServerConfig.isAlpha
                ? TextButton.styleFrom(
                    foregroundColor: Theme.of(context).colorScheme.error)
                : null,
            child: const Text(ServerConfig.isAlpha ? 'Delete All' : 'Delete'),
          ),
        ],
      ),
    );
  }

  /// Show debug log viewer dialog
  void _showLogViewer(
      BuildContext context, AppStateProvider appState, File file) async {
    await appState.viewDebugLog(file);

    if (!context.mounted) return;

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(file.path.split('/').last),
        content: SizedBox(
          width: double.maxFinite,
          height: 400,
          child: SingleChildScrollView(
            child: SelectableText(
              appState.viewingLogContent ?? 'Loading...',
              style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              appState.closeLogViewer();
              Navigator.pop(context);
            },
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}
