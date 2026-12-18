import 'package:flutter/foundation.dart' show kIsWeb;

import 'server_config.dart';

/// One owner from before the first await through the last request. Checking
/// the host inside a single HTTP retry cannot protect a multi-batch upload.
class ServerOperationGuard {
  int? _uploadRevision;
  bool _switching = false;
  int _connecting = 0;

  bool get switching => _switching;
  bool get uploading => _uploadRevision != null;
  bool get uploadCurrent => _uploadRevision == ServerConfig.revision.value;

  bool beginUpload() {
    if (switching || uploading) return false;
    _uploadRevision = ServerConfig.revision.value;
    return true;
  }

  void finishUpload() => _uploadRevision = null;

  bool connectionCurrent(int revision) =>
      !switching && revision == ServerConfig.revision.value;

  bool beginConnection(int revision) {
    if (!connectionCurrent(revision)) return false;
    _connecting++;
    return true;
  }

  void finishConnection() => _connecting--;

  bool beginSwitch({String? blockedReason}) {
    if (blockedReason != null || switching || uploading || _connecting > 0) {
      return false;
    }
    _switching = true;
    return true;
  }

  void finishSwitch() => _switching = false;
}

/// Why the server cannot be changed right now, or null when it can.
///
/// A change of server is refused while anything of the current server is
/// still in flight: a wardrive session, pings waiting to upload, an upload
/// in progress, or an offline drive not yet saved. Saved offline drives do
/// not count: each names the server it was recorded on and only ever
/// uploads there.
String? serverSwitchBlockReason({
  required bool radioConnected,
  required bool connecting,
  required bool sessionActive,
  required int queuedUploads,
  required bool uploading,
  required int unsavedOfflinePings,
}) {
  if (sessionActive) {
    return 'A wardrive session is active. Disconnect before changing the '
        'server.';
  }
  if (radioConnected || connecting) {
    return 'A radio is connected. Disconnect before changing the server.';
  }
  if (uploading) {
    return 'An upload is in progress. Wait for it to finish before changing '
        'the server.';
  }
  if (queuedUploads > 0) {
    final pings = queuedUploads == 1 ? '1 ping is' : '$queuedUploads pings are';
    return '$pings still waiting to upload. Let the upload finish before '
        'changing the server.';
  }
  if (unsavedOfflinePings > 0) {
    return 'An offline drive is still being recorded. Disconnect to save it '
        'before changing the server.';
  }
  return null;
}

/// What the user is told when the server refuses an App key (`bad_key`).
/// Only the browser client sends one. A phone sends no key, so the server
/// treating it as a keyed client means this build cannot work there.
String badKeyMessage({bool browser = kIsWeb}) {
  if (!browser) {
    return '${ServerConfig.baseDomain} does not accept this version of the '
        'app. Update MeshMapper and try again.';
  }
  return ServerConfig.isDev
      ? 'This key is not valid on ${ServerConfig.baseDomain}.'
      : 'Invalid API key. Please check configuration.';
}
