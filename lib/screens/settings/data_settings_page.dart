import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

// Conditional import for web file helpers
import '../../utils/web_file_helpers_stub.dart'
    if (dart.library.html) '../../utils/web_file_helpers.dart';

import '../../providers/app_state_provider.dart';
import '../../services/offline_session_export.dart';
import '../../services/offline_session_service.dart';
import '../../services/server_config.dart';
import '../../utils/debug_logger_io.dart';
import '../../utils/share_origin.dart';
import '../../utils/connection_messages.dart';
import '../../utils/store_links.dart';
import '../../widgets/alpha_empty_state.dart';
import '../../widgets/update_required_panel.dart';
import 'api_endpoints_settings_page.dart';
import 'settings_section_card.dart';

enum _DataView {
  overview('Data'),
  queue('Upload Queue'),
  sessions('Offline Sessions');

  const _DataView(this.title);
  final String title;
}

/// Settings folder: Data.
class DataSettingsPage extends StatelessWidget {
  const DataSettingsPage({super.key}) : _view = _DataView.overview;
  const DataSettingsPage._(this._view);

  final _DataView _view;

  List<Widget> _overview(BuildContext context, AppStateProvider app) {
    final colors = Theme.of(context).colorScheme;
    final sessions = app.offlineSessions;
    var uploaded = 0, recording = 0, local = 0, pending = 0;
    for (final session in sessions) {
      if (app.isRecordingSession(session.filename)) {
        recording++;
      } else if (session.uploaded) {
        uploaded++;
      } else if (session.localOnly) {
        local++;
      } else {
        pending++;
      }
    }
    final held = app.heldUploadCount;
    final waiting = app.queueSize;
    final caughtUp = waiting == 0 && held == 0;
    final allUploaded = sessions.isNotEmpty && uploaded == sessions.length;
    Widget folder(IconData icon, String title, String subtitle, Widget page,
            {Color? color}) =>
        ListTile(
          leading: Icon(icon, color: color),
          title: Text(title),
          subtitle: Text(subtitle),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.push(
              context, MaterialPageRoute<void>(builder: (_) => page)),
        );

    return [
      SettingsSectionCard(children: [
        folder(
            Icons.cloud_outlined,
            'API Endpoints',
            // Alpha suspends forwarding to custom destinations.
            app.preferences.customApiEnabled
                ? 'MeshMapper only · Custom forwarding paused on Dev'
                : 'MeshMapper only',
            const ApiEndpointsSettingsPage()),
      ]),
      SettingsSectionCard(title: 'Current Session', children: [
        folder(
            caughtUp ? Icons.cloud_done : Icons.cloud_upload,
            'Upload Queue',
            _queueStatus(waiting, held),
            const DataSettingsPage._(_DataView.queue),
            color: caughtUp ? colors.primary : colors.secondary),
        ListTile(
          leading: Icon(Icons.delete_sweep_outlined, color: colors.error),
          title: const Text('Clear Ping Markers'),
          subtitle: const Text('Remove current pings from the map'),
          onTap: () => _confirmClearPings(context, app),
        ),
      ]),
      SettingsSectionCard(children: [
        folder(
            app.hasUnsavedSessions
                ? Icons.warning_amber
                : pending > 0
                    ? Icons.cloud_upload
                    : allUploaded
                        ? Icons.cloud_done
                        : Icons.cloud_off_outlined,
            'Offline Sessions',
            sessions.isEmpty
                ? 'No saved sessions'
                : [
                    if (pending > 0)
                      uploaded == 0
                          ? '$pending awaiting upload'
                          : '$pending pending',
                    if (uploaded > 0) '$uploaded uploaded',
                    if (recording > 0) '$recording recording',
                    if (local > 0) '$local local only',
                  ].join(' · '),
            const DataSettingsPage._(_DataView.sessions),
            color: app.hasUnsavedSessions
                ? Colors.orange
                : pending > 0
                    ? colors.secondary
                    : allUploaded
                        ? colors.primary
                        : null),
        if (app.hasUnsavedSessions) _retrySave(context, app),
      ]),
    ];
  }

  String _queueStatus(int waiting, int held) {
    if (waiting == 0 && held == 0) return 'All caught up';
    if (waiting == 0) return '$held awaiting confirmation';
    if (held == 0) return '$waiting ${waiting == 1 ? 'ping' : 'pings'} waiting';
    return '$waiting waiting · $held unconfirmed';
  }

  Widget _retrySave(BuildContext context, AppStateProvider appState) =>
      ListTile(
        leading: const Icon(Icons.warning_amber, color: Colors.orange),
        title: const Text('Session changes are only in memory'),
        subtitle: const Text('Keep MeshMapper open until saving succeeds.'),
        trailing: TextButton(
          style: ServerConfig.isAlpha
              ? TextButton.styleFrom(
                  foregroundColor: Theme.of(context).colorScheme.secondary)
              : null,
          onPressed: () async {
            final saved = await appState.retrySessionSave();
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(saved
                  ? 'Session changes saved'
                  : 'Still unable to save. Check available storage.'),
            ));
          },
          child: const Text(ServerConfig.isAlpha ? 'Retry Save' : 'Retry save'),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    final colors = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        title: Text(_view.title, style: const TextStyle(fontSize: 18)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
        children: [
          if (ServerConfig.isAlpha && _view == _DataView.overview)
            ..._overview(context, appState),
          if (!ServerConfig.isAlpha || _view == _DataView.queue)
            SettingsSectionCard(
                title: ServerConfig.isAlpha ? null : 'Current Session',
                children: [
                  if (appState.queueSize > 0 && appState.profileHeld)
                    const ListTile(title: Text('Uploads on hold'),
                        subtitle: Text('Verify Profile Visibility in Account & Access.')),
                  if (ServerConfig.isAlpha) ...[
                    if (appState.queueSize == 0 && appState.heldUploadCount == 0)
                      const AlphaEmptyState(
                        icon: Icons.cloud_done,
                        title: 'All caught up',
                        message: 'Pings waiting to upload will appear here.',
                        compact: true,
                      )
                    else
                      ListTile(
                        leading: Icon(Icons.cloud_upload, color: colors.secondary),
                        title: Text(_queueStatus(
                            appState.queueSize, appState.heldUploadCount)),
                      ),
                    if (appState.queueSize > 0)
                      ListTile(
                        leading: Icon(Icons.cloud_upload, color: colors.secondary),
                        textColor: colors.secondary,
                        title: const Text('Force Upload'),
                        onTap: appState.profileHeld ? null : () => appState.forceUploadQueue(),
                      ),
                  ] else
                    ListTile(
                      leading: const Icon(Icons.cloud_queue),
                      title: const Text('Queued Pings'),
                      subtitle: Text('${appState.queueSize} items waiting'),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            icon: const Icon(Icons.cloud_upload),
                            onPressed: appState.queueSize > 0 && !appState.profileHeld
                                ? () => appState.forceUploadQueue()
                                : null,
                            tooltip: 'Force upload',
                          ),
                          IconButton(
                            icon: const Icon(Icons.delete_outline),
                            onPressed: appState.queueSize > 0 ||
                                    appState.heldUploadCount > 0
                                ? () => _confirmClearQueue(context, appState)
                                : null,
                            tooltip: 'Clear queue',
                          ),
                        ],
                      ),
                    ),
                  if (appState.heldUploadCount > 0)
                    ListTile(
                      leading: const Icon(Icons.hourglass_bottom),
                      title: const Text('Unconfirmed Uploads'),
                      subtitle: Text(
                          'Sent but not confirmed: ${appState.heldUploadCount}. '
                          'Kept on this phone and checked with the server when '
                          'the radio and account that sent them connect again. '
                          'Removed unchecked after 90 days, or when the account '
                          'or the upload key of this app changes. Clearing the '
                          'queue while that radio is connected discards them.'),
                    ),
                  if (ServerConfig.isAlpha &&
                      (appState.queueSize > 0 || appState.heldUploadCount > 0))
                    ListTile(
                      leading: Icon(Icons.delete_outline, color: colors.error),
                      title: const Text('Clear Queue'),
                      onTap: () => _confirmClearQueue(context, appState),
                    ),
                  if (!ServerConfig.isAlpha)
                    ListTile(
                      leading: const Icon(Icons.delete_sweep),
                      title: const Text('Clear Map Markers'),
                      subtitle: const Text('Remove all TX/RX markers from map'),
                      onTap: () => _confirmClearPings(context, appState),
                    ),
                ]),

          // Offline Sessions
          if (!ServerConfig.isAlpha || _view == _DataView.sessions)
            SettingsSectionCard(
                title: ServerConfig.isAlpha ? null : 'Offline Sessions',
                children: [
                  if (appState.hasUnsavedSessions)
                    _retrySave(context, appState)
                  else if (ServerConfig.isAlpha && appState.offlineSessions.isEmpty)
                    const AlphaEmptyState(
                      icon: Icons.cloud_off_outlined,
                      title: 'No offline sessions stored',
                      message: 'Record a drive in offline mode to save it here for later upload.',
                      compact: true,
                    )
                  else if (appState.offlineSessions.isEmpty)
                    ListTile(
                      leading:
                          Icon(Icons.cloud_off, color: Colors.grey.shade400),
                      title: Text(
                        'No offline sessions stored',
                        style: TextStyle(color: Colors.grey.shade500),
                      ),
                      subtitle: Text(
                        'Sessions recorded in offline mode will appear here',
                        style: TextStyle(
                            fontSize: 12, color: Colors.grey.shade400),
                      ),
                    ),
                  if (appState.offlineSessions.isNotEmpty)
                    ...appState.offlineSessions
                        .map((session) => _OfflineSessionTile(
                              session: session,
                              privacyHeld: !session.uploaded && appState.profileUploadHeld(session.devicePublicKey),
                              recording:
                                  appState.isRecordingSession(session.filename),
                              enabled: !appState.isUploadingOfflineSession &&
                                  !appState.isSwitchingServer &&
                                  !appState.hasUnsavedSessions,
                              onUpload: () => _uploadOfflineSession(
                                  context, appState, session.filename),
                              onDelete: () => _confirmDeleteOfflineSession(
                                  context, appState, session.filename),
                              onDownload: (origin) => _downloadOfflineSession(
                                  context, appState, session.filename, origin),
                            )),
                  // Export all: only with sessions to export (the empty state above
                  // says there are none). Never deletes or marks them uploaded.
                  if (appState.offlineSessions.isNotEmpty)
                    Builder(
                      builder: (tileContext) {
                        final exporting = appState.isExportingOfflineSessions;
                        final count = appState.offlineSessions.length;
                        return ListTile(
                          leading:
                              const Icon(Icons.download, color: Colors.blue),
                          title: const Text('Export all'),
                          subtitle: Text(count == 1
                              ? '1 session as a JSON file'
                              : '$count sessions as JSON files'),
                          trailing: exporting
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child:
                                      CircularProgressIndicator(strokeWidth: 2),
                                )
                              : null,
                          enabled: !exporting,
                          onTap: () => _exportAllOfflineSessions(
                              context, appState, globalRectOf(tileContext)),
                        );
                      },
                    ),
                ]),
        ],
      ),
    );
  }

  void _confirmClearQueue(BuildContext context, AppStateProvider appState) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear Queue?'),
        content: Text(
          ServerConfig.isAlpha
              ? 'This will clear ${appState.queueSize} waiting '
                '${appState.queueSize == 1 ? 'ping' : 'pings'}.'
                '${appState.heldUploadCount > 0 ? ' Of the ${appState.heldUploadCount} unconfirmed across all radios, only those for the connected radio will be cleared and no longer checked.' : ''}'
              : 'This will permanently delete ${appState.queueSize} queued pings that haven\'t been uploaded yet.'
          '${appState.heldUploadCount > 0 ? ' Unconfirmed uploads of the connected radio are discarded too.' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () async {
              final messenger = ScaffoldMessenger.of(context);
              Navigator.pop(context);
              if (!await appState.clearQueue()) {
                messenger.showSnackBar(const SnackBar(
                  content: Text(
                      'The queue is busy. Nothing was cleared. Try again shortly.'),
                  backgroundColor: Colors.orange,
                ));
              }
            },
            style: ServerConfig.isAlpha
                ? TextButton.styleFrom(
                    foregroundColor: Theme.of(context).colorScheme.error)
                : null,
            child: const Text('Clear'),
          ),
        ],
      ),
    );
  }

  void _confirmClearPings(BuildContext context, AppStateProvider appState) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text(ServerConfig.isAlpha ? 'Clear Ping Markers?' : 'Clear Map Markers?'),
        content: const Text(
          ServerConfig.isAlpha
              ? 'Only the markers on your live map will be cleared. Your logs, stats and Top Heard will stay the same.'
              : 'This will remove all markers from the map. This won\'t affect uploaded data.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              if (ServerConfig.isAlpha) {
                appState.clearLivePingMarkers();
                ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Ping markers cleared')));
              } else {
                appState.clearPings();
              }
              Navigator.pop(context);
            },
            style: ServerConfig.isAlpha
                ? TextButton.styleFrom(
                    foregroundColor: Theme.of(context).colorScheme.error)
                : null,
            child: const Text('Clear'),
          ),
        ],
      ),
    );
  }

  Future<void> _uploadOfflineSession(
      BuildContext context, AppStateProvider appState, String filename) async {
    // Progress text notifier for updating dialog without rebuilding screen
    final progressNotifier = ValueNotifier<String>('Authenticating...');

    // Remove only our own dialog, even if another route opens meanwhile.
    final navigator = Navigator.of(context, rootNavigator: true);
    final dialog = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              const Text(
                'Uploading session...',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 4),
              Text(
                filename,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
              ),
              const SizedBox(height: 8),
              ValueListenableBuilder<String>(
                valueListenable: progressNotifier,
                builder: (_, status, __) => Text(
                  status,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: Colors.grey.shade500),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    navigator.push(dialog);
    AppUpdateRequirement? update;
    final OfflineUploadResult result;
    try {
      result = await appState.uploadOfflineSessionWithAuth(
        filename,
        onUpdateRequired: (value) => update = value,
        onProgress: (status) => progressNotifier.value = status,
      );
    } finally {
      if (navigator.mounted && dialog.isActive) navigator.removeRoute(dialog);
      progressNotifier.dispose();
    }

    if (context.mounted) {
      // Show result via SnackBar
      String message;
      Color backgroundColor;

      switch (result) {
        case OfflineUploadResult.success:
          message = 'Upload Success';
          backgroundColor = ServerConfig.isAlpha
              ? Theme.of(context).colorScheme.primary
              : Colors.green;
          break;
        case OfflineUploadResult.recording:
          message = 'Finish recording before uploading this drive.';
          backgroundColor = Colors.orange;
          break;
        case OfflineUploadResult.serverChanging:
          message = 'Wait for the server change to finish.';
          backgroundColor = Colors.orange;
          break;
        case OfflineUploadResult.sessionChanged:
          message =
              'The drive or server changed. Check the session before retrying.';
          backgroundColor = Colors.orange;
          break;
        case OfflineUploadResult.storageError:
          message = appState.hasUnsavedSessions
              ? 'Keep MeshMapper open and tap Retry save.'
              : 'Could not save changes. Check available storage and retry.';
          backgroundColor = Colors.red;
          break;
        case OfflineUploadResult.notFound:
          message = 'Session not found: $filename';
          backgroundColor = Colors.red;
          break;
        case OfflineUploadResult.privacyPending:
          message = 'Drive kept on this phone. Verify the recorded radio in '
              'Settings > Account & Access > Profile Visibility before uploading.';
          backgroundColor = Colors.orange;
          break;
        case OfflineUploadResult.localOnly:
          message = 'Upload needs the original recording proof. Unlock the '
              'original phone and retry, or export the saved data here.';
          backgroundColor = Colors.red;
          break;
        case OfflineUploadResult.invalidSession:
          message = 'Invalid session data or missing device credentials';
          backgroundColor = Colors.red;
          break;
        case OfflineUploadResult.updateRequired:
          return showDialog<void>(
            context: context,
            builder: (dialogContext) => Dialog.fullscreen(
              child: UpdateRequiredPanel(
                requirement: update!,
                onUpdate: (link) async {
                  try {
                    await launchUrl(link.uri,
                        mode: LaunchMode.externalApplication);
                  } catch (e) {
                    debugWarn('[UI] Opening update link failed: $e');
                  }
                },
                onBack: () => Navigator.of(dialogContext).pop(),
              ),
            ),
          );
        case OfflineUploadResult.authFailed:
          message = 'Authentication failed - Advert your device on the mesh';
          backgroundColor = Colors.red;
          break;
        case OfflineUploadResult.verificationRefused:
          // The verification prompt already gave the reason and next step.
          return;
        case OfflineUploadResult.networkError:
          message = uploadUnconfirmed;
          backgroundColor = Colors.orange;
          break;
        case OfflineUploadResult.gpsRequired:
          message = 'GPS required - enable location services to upload';
          backgroundColor = Colors.red;
          break;
        case OfflineUploadResult.partialFailure:
          message = 'Partial upload - tap again to retry remaining pings';
          backgroundColor = Colors.orange;
          break;
        case OfflineUploadResult.uploadInProgress:
          message = 'Another upload is already in progress';
          backgroundColor = Colors.orange;
          break;
        case OfflineUploadResult.zoneDisabled:
          message = 'Upload failed - wardriving is disabled in this zone';
          backgroundColor = Colors.red;
          break;
      }

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message,
              style: ServerConfig.isAlpha && result == OfflineUploadResult.success
                  ? TextStyle(color: Theme.of(context).colorScheme.onPrimary)
                  : null),
          duration: const Duration(seconds: 3),
          backgroundColor: backgroundColor,
        ),
      );
    }
  }

  void _confirmDeleteOfflineSession(
      BuildContext context, AppStateProvider appState, String filename) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Offline Session?'),
        content: Text(
          'This will permanently delete the offline session "$filename" without uploading.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              appState.deleteOfflineSession(filename);
              Navigator.pop(context);
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }

  Future<void> _downloadOfflineSession(BuildContext context,
      AppStateProvider appState, String filename, Rect? origin) async {
    try {
      final sessionData =
          appState.offlineSessionService.getSessionData(filename);
      if (sessionData == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Failed to load session data'),
            backgroundColor: Colors.red,
          ),
        );
        return;
      }

      // Convert to pretty JSON
      final jsonString = offlineSessionJson(sessionData);

      if (kIsWeb && isWebFileHelpersAvailable) {
        // Web: Create a blob and trigger download
        downloadFileWeb(
          content: jsonString,
          filename: filename,
          mimeType: 'application/json',
        );

        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Downloaded: $filename'),
              duration: const Duration(seconds: 2),
              backgroundColor: Colors.green,
            ),
          );
        }
      } else {
        // Mobile: write the JSON to a temp file and open the native share
        // sheet (Save to Files, Drive, email, …) — mirrors the debug-log share.
        await appState.shareOfflineSession(filename,
            sharePositionOrigin: origin);
      }
    } catch (e) {
      debugError('[OFFLINE] Failed to download session $filename: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error downloading: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  /// Export every offline session at once (#560). Mobile: one share sheet
  /// with a file per session. Web: one download per session. A dismissed
  /// share sheet is not an error; the sessions are kept either way.
  Future<void> _exportAllOfflineSessions(
      BuildContext context, AppStateProvider appState, Rect? origin) async {
    try {
      if (kIsWeb && isWebFileHelpersAvailable) {
        final sessions = appState.offlineSessions;
        for (final session in sessions) {
          downloadFileWeb(
            content: offlineSessionJson(session.data),
            filename: session.filename,
            mimeType: 'application/json',
          );
        }
        debugLog('[OFFLINE] Downloaded all ${sessions.length} sessions');
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Downloaded ${sessions.length} sessions'),
              duration: const Duration(seconds: 2),
              backgroundColor: Colors.green,
            ),
          );
        }
      } else {
        await appState.shareAllOfflineSessions(sharePositionOrigin: origin);
      }
    } catch (e) {
      debugError('[OFFLINE] Failed to export all sessions: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error exporting: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }
}

/// Widget for displaying an offline session in the list
class _OfflineSessionTile extends StatelessWidget {
  final OfflineSession session;
  final bool enabled;
  final bool recording;
  final bool privacyHeld;
  final VoidCallback onUpload;
  final VoidCallback onDelete;

  /// Called with the download button's global rect (the iPad share anchor).
  final ValueChanged<Rect?> onDownload;

  const _OfflineSessionTile({
    required this.session,
    required this.enabled,
    required this.recording,
    required this.privacyHeld,
    required this.onUpload,
    required this.onDelete,
    required this.onDownload,
  });

  bool get _hasSummary =>
      (session.placementCounts?.isNotEmpty ?? false) ||
      ((session.tooFarRegion ?? 0) > 0);

  /// e.g. "DSA 88 · EMA 157 · too far 3"
  String _placementSummary() {
    final parts = <String>[];
    final pc = session.placementCounts;
    if (pc != null && pc.isNotEmpty) {
      final entries = pc.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      parts.addAll(entries.map((e) => '${e.key} ${e.value}'));
    }
    final tf = session.tooFarRegion ?? 0;
    if (tf > 0) parts.add('too far $tf');
    return parts.join(' · ');
  }

  void _showSummaryDialog(BuildContext context) {
    final pc = session.placementCounts ?? <String, int>{};
    final tf = session.tooFarRegion ?? 0;
    final entries = pc.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: ServerConfig.isAlpha ? const Icon(Icons.info_outline) : null,
        scrollable: ServerConfig.isAlpha,
        title: const Text('Upload Summary'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(session.filename,
                style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 10),
            if (entries.isEmpty)
              const Text('No regional placement recorded.')
            else
              ...entries.map((e) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(e.key,
                            style:
                                const TextStyle(fontWeight: FontWeight.w600)),
                        Text('${e.value} pings'),
                      ],
                    ),
                  )),
            if (tf > 0)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  '$tf ping(s) dropped — more than 50 km outside every region',
                  style: TextStyle(color: Colors.orange.shade800, fontSize: 12),
                ),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text(ServerConfig.isAlpha ? 'Got it' : 'Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isUploaded = session.uploaded;
    final uploadEnabled = enabled && !recording;
    final pending = ServerConfig.isAlpha && !recording && !session.localOnly;
    final successColor = ServerConfig.isAlpha ? colors.primary : Colors.green;

    final actions = Wrap(
      children: [
        // Download button - always available
        Builder(
          builder: (buttonContext) => IconButton(
            icon: const Icon(Icons.download),
            onPressed: () => onDownload(globalRectOf(buttonContext)),
            tooltip: 'Download JSON',
            color: Colors.blue,
          ),
        ),
        // Upload button - only when not uploaded
        if (!isUploaded)
          IconButton(
            icon: const Icon(Icons.cloud_upload),
            onPressed: uploadEnabled && !(ServerConfig.isAlpha && session.localOnly && session.source == null) ? onUpload : null,
            tooltip: 'Upload session',
            color: ServerConfig.isAlpha
                ? colors.secondary
                : uploadEnabled ? Colors.green : Colors.grey,
          ),
        // Delete button - always available
        IconButton(
          icon: const Icon(Icons.delete_outline),
          onPressed: uploadEnabled ? onDelete : null,
          tooltip: 'Delete session',
          color: ServerConfig.isAlpha ? colors.error : Colors.red,
        ),
      ],
    );
    return LayoutBuilder(builder: (context, constraints) {
      // A trailing button strip can leave too little room to identify a file.
      final compact = constraints.maxWidth < 440 ||
          MediaQuery.textScalerOf(context).scale(16) > 20;
      return ListTile(
        onTap: (isUploaded && _hasSummary)
            ? () => _showSummaryDialog(context)
            : null,
        leading: Icon(
          isUploaded
              ? Icons.cloud_done
              : pending ? Icons.cloud_upload : Icons.cloud_off,
          color: isUploaded
              ? successColor
              : pending ? colors.secondary : Colors.orange,
          semanticLabel: !isUploaded && pending ? 'Awaiting upload' : null,
        ),
        title: Text(session.filename),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${session.recordSummary} • ${session.displayDate}'),
            if (privacyHeld)
              const Text('Saved on this phone · Waiting for Private profile confirmation'),
            if (session.localOnly && !isUploaded)
              const Text(
                  'Recording proof unavailable. Keep this file or export its data.',
                  style: TextStyle(fontSize: 12)),
            if (recording)
              const Text('Finish recording before uploading',
                  style: TextStyle(fontSize: 12)),
            if (isUploaded)
              Text(
                _hasSummary ? 'Uploaded · ${_placementSummary()}' : 'Uploaded',
                style: TextStyle(
                    color: successColor,
                    fontSize: 12,
                    fontWeight: FontWeight.w500),
              ),
            if (session.deviceName != null)
              Text(
                'Device: ${session.deviceName}',
                style: TextStyle(color: Colors.grey.shade600, fontSize: 11),
              ),
            if (compact) actions,
          ],
        ),
        isThreeLine: session.deviceName != null || isUploaded || recording,
        trailing: compact ? null : actions,
      );
    });
  }
}
