import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;

import '../utils/debug_logger_io.dart';
import 'api_service.dart';
import 'app_auth/enrollment_client.dart';
import 'app_auth/models.dart';
import 'app_auth/signed_transport.dart';
import 'debug_file_logger.dart';
import 'server_config.dart';

/// Progress update during bug report submission
class BugReportProgress {
  final String status;
  final double progress; // 0.0 to 1.0
  final int? currentFile;
  final int? totalFiles;

  const BugReportProgress({
    required this.status,
    required this.progress,
    this.currentFile,
    this.totalFiles,
  });
}

/// Callback for progress updates
typedef BugReportProgressCallback = void Function(BugReportProgress progress);

/// Result of a bug report submission
class BugReportResult {
  final bool success;
  final String? issueUrl;
  final int? issueNumber;
  final String? errorMessage;
  final int uploadedFileCount;
  final int failedFileCount;

  const BugReportResult({
    required this.success,
    this.issueUrl,
    this.issueNumber,
    this.errorMessage,
    this.uploadedFileCount = 0,
    this.failedFileCount = 0,
  });

  factory BugReportResult.error(String message) => BugReportResult(
        success: false,
        errorMessage: message,
      );
}

/// Upload session info from request-upload endpoint
class UploadSession {
  final String uploadUrl;
  final String sessionId;
  final int expiresAt;

  /// Proves this phone opened the session: sent back with the file and with
  /// upload-complete, in the body and never in an address. Null from a server
  /// that does not hand one out. Never logged.
  final String? uploadToken;

  /// The digest declared when this session was opened. The file is checked
  /// against it again at the moment it is sent.
  final String? fileHash;

  const UploadSession({
    required this.uploadUrl,
    required this.sessionId,
    required this.expiresAt,
    this.uploadToken,
    this.fileHash,
  });

  factory UploadSession.fromJson(Map<String, dynamic> json,
          {String? fileHash}) =>
      UploadSession(
        uploadUrl: json['upload_url'] as String,
        sessionId: json['session_id'] as String,
        expiresAt: json['expires_at'] as int,
        uploadToken: json['upload_token'] is String
            ? json['upload_token'] as String
            : null,
        fileHash: fileHash,
      );
}

/// Outcome of one file upload attempt.
enum UploadAttemptOutcome {
  /// The server stored the file.
  success,

  /// The request never got a usable answer (connection dropped, timeout).
  /// The bytes may still have landed.
  transportError,

  /// HTTP 400 "Session Closed": the server no longer accepts uploads for
  /// this session, which it does once a file has landed.
  sessionClosed,

  /// HTTP 401: the server does not accept this app's key or the session's
  /// upload token. Never retried; the server's message is shown as is.
  refused,

  /// Any other refusal.
  failed,
}

/// Result of the upload step for one file, before it is confirmed.
enum _UploadStepResult {
  /// An attempt succeeded.
  uploaded,

  /// "Session Closed" after an earlier transport error: the file most likely
  /// landed on that earlier attempt, so upload-complete decides (its hash
  /// check is the authority).
  landedUnconfirmed,

  /// Every attempt failed.
  failed,
}

/// Service for submitting bug reports and uploading debug files.
///
/// Every call carries the app's API key (`key`), and each upload session's
/// `upload_token` goes back with its file and its upload-complete. Both travel
/// in the request body, never in an address, and neither is logged. Contract:
/// MeshMapper_Server/docs/APP_API.md, appendix A.
class DebugSubmitService {
  static String get baseUrl => ServerConfig.debugSubmitUrl;

  final http.Client _client;

  /// A fixed key for tests. The app passes none.
  final String? _apiKeyOverride;

  /// The app's API key, as sent on every wardrive API call. Read at send
  /// time, so it is always the key of the server the request goes to.
  String get _apiKey => _apiKeyOverride ?? ApiService.apiKey;

  String? _refusalMessage;

  /// The server's own words from its last HTTP 401, or null. Set when the
  /// server refuses this app's key or an upload token; cleared when
  /// [submitBugReport] or [uploadDebugFileOnly] starts. A refusal is final:
  /// nothing is retried and the remaining pieces are not sent.
  String? get refusalMessage => _refusalMessage;

  /// Base step for retry backoff. Tests shorten it; the app uses 1 s.
  final Duration _retryDelayUnit;

  /// Signs every action for the mobile app, which sends no key. A browser
  /// build has none and keeps the keyed requests.
  final SignedTransport? _transport;

  /// A report belongs to the server that was selected when it started,
  /// through its last upload-complete: after a switch nothing more is sent,
  /// neither a token nor a later file. A step called on its own uses the
  /// server selected at that moment.
  _Server? _report;
  _Server get _server => _report ?? _Server.selected();
  String get _origin => _server.origin;
  String get _base => _server.base;

  /// The server revision each upload session was opened under. Its token
  /// and file go nowhere once that revision is no longer selected.
  final _sessions = <String, int>{};

  DebugSubmitService({
    http.Client? client,
    Duration retryDelayUnit = const Duration(seconds: 1),
    String? apiKey,
    SignedTransport? transport,
  })  : _client = client ?? http.Client(),
        _retryDelayUnit = retryDelayUnit,
        _apiKeyOverride = apiKey,
        _transport = transport;

  static String _operation() {
    final random = Random.secure();
    return authBase64Url(List.generate(16, (_) => random.nextInt(256)));
  }

  Future<T> _during<T>(Future<T> Function() report) async {
    final outer = _report;
    _report = outer ?? _Server.selected();
    try {
      return await report();
    } finally {
      _report = outer;
    }
  }

  void _pinned([String? sessionId]) {
    final selected = ServerConfig.revision.value;
    final report = _report;
    final opened = sessionId == null ? null : _sessions[sessionId];
    if (report != null && report.revision != selected ||
        opened != null && opened != selected) {
      throw const _ServerChanged();
    }
  }

  /// One JSON action under [operationId], which stays the same when the
  /// caller retries it.
  Future<http.Response> _postJson(
      String route, Map<String, dynamic> fields, String operationId,
      {String? session}) async {
    _pinned(session);
    final revision = ServerConfig.revision.value;
    final signed = _transport;
    final http.Response response;
    if (signed == null) {
      response = await _client
          .post(
            Uri.parse('$_base/$route'),
            headers: {'Content-Type': 'application/json'},
            body: json.encode({'key': _apiKey, ...fields}),
          )
          .timeout(const Duration(seconds: 30));
    } else {
      response = (await signed.send(PreparedOperation.json(
              audience: _origin,
              path: '/debug/submitdebug.php/$route',
              purpose: AuthScope.debugUpload,
              operationId: operationId,
              fields: fields)))
          .toHttp();
    }
    // An answer from a server that is no longer selected opens nothing.
    if (revision != ServerConfig.revision.value) throw const _ServerChanged();
    return response;
  }

  /// Records an HTTP 401 and returns the message to show: the server's
  /// `message` as it is. Returns null for any other status.
  String? _noteRefusal(http.Response response) {
    if (_transport != null) {
      // A signed request is refused with a typed reason and no prose.
      final status = response.statusCode;
      if (status != 401 && status != 403 && status != 409 && status != 429) {
        return null;
      }
      // The server answers content it will not take (a long title, a log
      // that trips its screen) with the generic reason. Verifying again
      // cannot change that, so the driver is not told to.
      var content = status == 409;
      if (status == 403) {
        try {
          final reply = json.decode(response.body);
          content = reply is Map && reply['reason'] == 'proof_invalid';
        } catch (_) {}
      }
      final message = status == 429
          ? 'Too many requests. Try again later.'
          : content
              ? 'The server did not accept this request.'
              : 'App verification is needed before a report can be sent. '
                  'Reconnect to verify this app, then try again.';
      _refusalMessage = message;
      debugWarn('[BUG REPORT] Refused by the server ($status), not retrying');
      return message;
    }
    if (response.statusCode != 401) return null;
    var message = 'The server refused this request.';
    try {
      final data = json.decode(response.body);
      if (data is Map && data['message'] is String) {
        final text = (data['message'] as String).trim();
        if (text.isNotEmpty) message = text;
      }
    } catch (_) {}
    _refusalMessage = message;
    debugWarn('[BUG REPORT] Refused by the server (401), not retrying: '
        '$message');
    return message;
  }

  /// Attempts at request-upload: the first plus two retries on a transport
  /// error.
  static const int _requestUploadAttempts = 3;

  /// Attempts at upload-complete: the first plus two retries on a transport
  /// error. The server gives the same answer when asked again.
  static const int _completeAttempts = 3;

  /// Attempts at the file upload itself.
  static const int _uploadAttempts = 3;

  /// Upload [file] to [session], retrying up to [_uploadAttempts] times.
  Future<_UploadStepResult> _uploadWithRetries({
    required UploadSession session,
    required File file,
    required String tag,
  }) async {
    var sawTransportError = false;
    final operation = _operation();
    for (int attempt = 1; attempt <= _uploadAttempts; attempt++) {
      final outcome = await uploadFileAttempt(
        uploadUrl: session.uploadUrl,
        file: file,
        uploadToken: session.uploadToken,
        session: session,
        operationId: operation,
      );

      if (outcome == UploadAttemptOutcome.refused) {
        // A refusal is the server's final word; another attempt would only
        // be refused again.
        return _UploadStepResult.failed;
      }
      if (outcome == UploadAttemptOutcome.success) {
        debugLog('$tag File data uploaded');
        return _UploadStepResult.uploaded;
      }
      if (outcome == UploadAttemptOutcome.sessionClosed) {
        if (sawTransportError) {
          // The earlier attempt's answer was lost, but the server has since
          // closed the session, which it does once a file lands. Let
          // upload-complete check the hash instead of failing here.
          debugLog('$tag Session closed after an earlier dropped attempt; '
              'asking the server to confirm the file');
          return _UploadStepResult.landedUnconfirmed;
        }
        // No attempt of ours can have landed, and a closed session takes no
        // more uploads, so a retry cannot succeed.
        debugWarn('$tag Upload session closed with no file from this app; '
            'not retrying');
        return _UploadStepResult.failed;
      }
      if (outcome == UploadAttemptOutcome.transportError) {
        sawTransportError = true;
      }

      if (attempt < _uploadAttempts) {
        final delay = _retryDelayUnit * (attempt * 2); // 2s, 4s backoff
        debugWarn('$tag Upload attempt $attempt/$_uploadAttempts failed, '
            'retrying in ${delay.inMilliseconds / 1000}s...');
        await Future.delayed(delay);
      }
    }
    return _UploadStepResult.failed;
  }

  /// Main orchestration method - submits bug report with optional file uploads
  Future<BugReportResult> submitBugReport({
    required String title,
    required String body,
    required String platform,
    required String ticketType,
    required String deviceId,
    required String publicKey,
    required String appVersion,
    required String devicePlatform,
    List<File>? debugFiles,
    String? userNotes,
    BugReportProgressCallback? onProgress,
  }) =>
      _during(() async {
        if (ServerConfig.isAlpha) {
          return BugReportResult.error('Use Discord for Alpha feedback.');
        }
        if (debugFiles != null &&
            debugFiles.any((f) => !DebugFileLogger.ownsFile(f))) {
          return BugReportResult.error('Select logs from this server.');
        }
        final totalFiles = debugFiles?.length ?? 0;
        final hasFiles = totalFiles > 0;

        // Progress calculation:
        // - Creating ticket: 0% -> 20%
        // - Uploading files: 20% -> 90% (divided among files)
        // - Finalizing: 90% -> 100%

        void reportProgress(String status, double progress,
            {int? currentFile}) {
          onProgress?.call(BugReportProgress(
            status: status,
            progress: progress.clamp(0.0, 1.0),
            currentFile: currentFile,
            totalFiles: hasFiles ? totalFiles : null,
          ));
        }

        _refusalMessage = null;
        debugLog('[BUG REPORT] ========================================');
        debugLog('[BUG REPORT] Starting bug report submission');
        debugLog('[BUG REPORT] Title: $title');
        debugLog('[BUG REPORT] Platform: $platform, Type: $ticketType');
        debugLog('[BUG REPORT] Device ID: $deviceId');
        debugLog('[BUG REPORT] App Version: $appVersion, OS: $devicePlatform');
        if (hasFiles) {
          debugLog('[BUG REPORT] Files to upload: $totalFiles');
          for (final file in debugFiles!) {
            final filename = file.path.split('/').last;
            final sizeKb = (await file.length() / 1024).toStringAsFixed(1);
            debugLog('[BUG REPORT]   - $filename ($sizeKb KB)');
          }
        }
        debugLog('[BUG REPORT] ----------------------------------------');

        // Step 1: Create the ticket
        reportProgress('Creating GitHub ticket...', 0.05);
        debugLog('[BUG REPORT] Step 1/4: Creating GitHub ticket...');
        final ticketResult = await createTicket(
          title: title,
          body: body,
          platform: platform,
          ticketType: ticketType,
        );

        if (ticketResult == null || ticketResult['success'] != true) {
          final error =
              ticketResult?['message'] as String? ?? 'Failed to create ticket';
          debugError('[BUG REPORT] FAILED: Ticket creation failed: $error');
          debugLog('[BUG REPORT] ========================================');
          return BugReportResult.error(error);
        }

        final issueUrl = ticketResult['issue_url'] as String?;
        final issueNumber = ticketResult['issue_number'] as int?;
        debugLog('[BUG REPORT] SUCCESS: Ticket created - Issue #$issueNumber');
        debugLog('[BUG REPORT] URL: $issueUrl');

        reportProgress('Ticket created: #$issueNumber', 0.20);

        // Step 2-4: Upload debug files (if any)
        int uploadedCount = 0;
        int failedCount = 0;

        if (hasFiles) {
          debugLog('[BUG REPORT] ----------------------------------------');
          debugLog('[BUG REPORT] Starting file uploads ($totalFiles files)...');

          // Calculate progress per file (70% of progress bar divided among files)
          final progressPerFile = 0.70 / totalFiles;

          for (int i = 0; i < totalFiles; i++) {
            final file = debugFiles![i];
            final filename = file.path.split('/').last;
            final fileProgress = 0.20 + (i * progressPerFile);

            debugLog('[BUG REPORT] ----------------------------------------');
            debugLog('[BUG REPORT] File ${i + 1}/$totalFiles: $filename');

            reportProgress('Uploading $filename...', fileProgress,
                currentFile: i + 1);

            // Add delay before file uploads to prevent server overload
            if (totalFiles > 1) {
              final delayMs =
                  i == 0 ? 500 : 1000; // 500ms before first, 1s between others
              debugLog('[BUG REPORT] Waiting ${delayMs}ms before upload...');
              await Future.delayed(Duration(milliseconds: delayMs));
            }

            final success = await _uploadSingleFile(
              file: file,
              deviceId: deviceId,
              publicKey: publicKey,
              appVersion: appVersion,
              devicePlatform: devicePlatform,
              issueNumber: issueNumber,
            );

            if (success) {
              uploadedCount++;
              debugLog('[BUG REPORT] File ${i + 1}/$totalFiles: SUCCESS');
              reportProgress(
                  'Uploaded $filename', fileProgress + progressPerFile,
                  currentFile: i + 1);
            } else {
              failedCount++;
              debugError('[BUG REPORT] File ${i + 1}/$totalFiles: FAILED');
              reportProgress(
                  'Failed to upload $filename', fileProgress + progressPerFile,
                  currentFile: i + 1);
              if (_refusalMessage != null) {
                // The server refused this app; the other files would be refused
                // the same way.
                failedCount += totalFiles - i - 1;
                debugWarn(
                    '[BUG REPORT] Server refused the upload; skipping the '
                    'remaining files');
                break;
              }
            }
          }

          debugLog('[BUG REPORT] ----------------------------------------');
          debugLog(
              '[BUG REPORT] Upload summary: $uploadedCount succeeded, $failedCount failed');
        }

        reportProgress('Finalizing...', 0.95);

        debugLog('[BUG REPORT] ========================================');
        debugLog('[BUG REPORT] Bug report submission complete');
        debugLog('[BUG REPORT] Issue: #$issueNumber');
        debugLog(
            '[BUG REPORT] Files: $uploadedCount uploaded, $failedCount failed');
        debugLog('[BUG REPORT] ========================================');

        reportProgress('Complete!', 1.0);

        return BugReportResult(
          success: true,
          issueUrl: issueUrl,
          issueNumber: issueNumber,
          errorMessage: _refusalMessage,
          uploadedFileCount: uploadedCount,
          failedFileCount: failedCount,
        );
      });

  /// Upload a single file, splitting into chunks if it exceeds the size limit.
  ///
  /// For files under 4.5MB, uploads directly via [_uploadSingleChunk].
  /// For larger files, splits at newline boundaries and uploads each chunk.
  Future<bool> _uploadSingleFile({
    required File file,
    required String deviceId,
    required String publicKey,
    required String appVersion,
    required String devicePlatform,
    int? issueNumber,
  }) async {
    final filename = file.path.split('/').last;
    final fileSize = await file.length();

    // Split file if needed
    final chunks = await DebugFileLogger.splitFileIntoChunks(file);

    if (chunks.length == 1 && chunks.first.path == file.path) {
      // No splitting needed - upload directly
      return _uploadSingleChunk(
        file: file,
        deviceId: deviceId,
        publicKey: publicKey,
        appVersion: appVersion,
        devicePlatform: devicePlatform,
        issueNumber: issueNumber,
      );
    }

    // File was split into chunks
    debugLog(
        '[BUG REPORT] File $filename (${(fileSize / 1024 / 1024).toStringAsFixed(1)} MB) split into ${chunks.length} chunks');

    bool allSucceeded = true;
    try {
      for (int i = 0; i < chunks.length; i++) {
        final chunkName = chunks[i].path.split('/').last;
        debugLog(
            '[BUG REPORT] Uploading chunk ${i + 1}/${chunks.length}: $chunkName');

        if (i > 0) {
          // Delay between chunk uploads
          debugLog('[BUG REPORT] Waiting 1s before next chunk...');
          await Future.delayed(const Duration(seconds: 1));
        }

        final success = await _uploadSingleChunk(
          file: chunks[i],
          deviceId: deviceId,
          publicKey: publicKey,
          appVersion: appVersion,
          devicePlatform: devicePlatform,
          issueNumber: issueNumber,
        );

        if (!success) {
          debugError(
              '[BUG REPORT] Chunk ${i + 1}/${chunks.length} failed: $chunkName');
          allSucceeded = false;
          break;
        }
        debugLog(
            '[BUG REPORT] Chunk ${i + 1}/${chunks.length} uploaded successfully');
      }
    } finally {
      // Always clean up temp chunk files
      debugLog('[BUG REPORT] Cleaning up ${chunks.length} temp chunk files');
      await DebugFileLogger.cleanupChunkFiles(chunks);
    }

    return allSucceeded;
  }

  /// Upload a single file (or chunk) through the 3-step process (request, upload, complete)
  Future<bool> _uploadSingleChunk({
    required File file,
    required String deviceId,
    required String publicKey,
    required String appVersion,
    required String devicePlatform,
    int? issueNumber,
  }) async {
    final filename = file.path.split('/').last;

    try {
      // Compute file hash and size
      debugLog('[BUG REPORT] Computing file hash for: $filename');
      final fileHash = await computeFileHash(file);
      final fileSize = await file.length();
      final fileSizeKb = (fileSize / 1024).toStringAsFixed(1);
      debugLog(
          '[BUG REPORT] File size: $fileSizeKb KB, Hash: ${fileHash.substring(0, 16)}...');

      // Step 2: Request upload URL
      debugLog('[BUG REPORT] Step 2/4: Requesting upload URL...');
      final session = await requestUpload(
        deviceId: deviceId,
        publicKey: publicKey,
        fileSizeBytes: fileSize,
        fileHash: fileHash,
        appVersion: appVersion,
        platform: devicePlatform,
      );

      if (session == null) {
        debugError(
            '[BUG REPORT] FAILED: Could not get upload URL for: $filename');
        return false;
      }
      debugLog(
          '[BUG REPORT] SUCCESS: Got upload session: ${session.sessionId}');

      // Step 3: Upload the file (with retry logic)
      debugLog('[BUG REPORT] Step 3/4: Uploading file data...');
      final upload = await _uploadWithRetries(
        session: session,
        file: file,
        tag: '[BUG REPORT]',
      );

      if (upload == _UploadStepResult.failed) {
        debugError('[BUG REPORT] FAILED: File upload failed after '
            '$_uploadAttempts attempts for: $filename');
        return false;
      }

      // Step 4: Complete the upload with GitHub issue reference
      debugLog('[BUG REPORT] Step 4/4: Confirming upload...');
      final userNotes =
          issueNumber != null ? 'GitHub Issue: $issueNumber' : null;
      if (userNotes != null) {
        debugLog('[BUG REPORT] User notes: $userNotes');
      }

      final completeSuccess = await completeUpload(
        deviceId: deviceId,
        publicKey: publicKey,
        sessionId: session.sessionId,
        uploadToken: session.uploadToken,
        success: true,
        userNotes: userNotes,
      );

      if (!completeSuccess) {
        // Without the server's confirmation the file is not hash-checked and
        // its notes are not stored, so the upload did not succeed.
        debugError('[BUG REPORT] FAILED: Server did not confirm $filename');
        return false;
      }
      debugLog('[BUG REPORT] SUCCESS: Upload confirmed');

      return true;
    } catch (e, stackTrace) {
      debugError('[BUG REPORT] EXCEPTION uploading file $filename: $e');
      debugError('[BUG REPORT] Stack trace: $stackTrace');
      return false;
    }
  }

  /// Step 1: Create a ticket (GitHub issue)
  Future<Map<String, dynamic>?> createTicket({
    required String title,
    required String body,
    required String platform,
    required String ticketType,
  }) async {
    if (ServerConfig.isAlpha) return null;
    try {
      final payload = <String, dynamic>{
        'title': title,
        'body': body,
        'platform': platform,
        'ticket_type': ticketType,
      };

      final url = '$_base/create-ticket';
      debugLog('[BUG REPORT] POST $url');
      debugLog('[BUG REPORT] Request payload:');
      debugLog('[BUG REPORT]   title: $title');
      debugLog('[BUG REPORT]   platform: $platform');
      debugLog('[BUG REPORT]   ticket_type: $ticketType');
      debugLog('[BUG REPORT]   body: ${body.length} chars');

      final stopwatch = Stopwatch()..start();
      final response = await _postJson('create-ticket', payload, _operation());
      stopwatch.stop();

      debugLog(
          '[BUG REPORT] Response received in ${stopwatch.elapsedMilliseconds}ms');
      debugLog('[BUG REPORT] HTTP Status: ${response.statusCode}');

      final refusal = _noteRefusal(response);
      if (refusal != null) {
        return {'success': false, 'message': refusal};
      }
      if (response.statusCode != 200) {
        debugError('[BUG REPORT] HTTP error: ${response.statusCode}');
        debugError('[BUG REPORT] Server message: '
            '${_serverMessage(response.body) ?? '(none)'}');
        // The server says why in `message` (a title that is too long, too
        // many reports); show that when it is there.
        return {
          'success': false,
          'message': _serverMessage(response.body) ??
              'Server error: ${response.statusCode}'
        };
      }

      final data = json.decode(response.body) as Map<String, dynamic>;
      debugLog('[BUG REPORT] Response JSON:');
      debugLog('[BUG REPORT]   success: ${data['success']}');
      debugLog('[BUG REPORT]   issue_number: ${data['issue_number']}');
      debugLog('[BUG REPORT]   issue_url: ${data['issue_url']}');
      if (data['message'] != null) {
        debugLog('[BUG REPORT]   message: ${data['message']}');
      }

      return data;
    } on GrantFailure catch (failure) {
      debugWarn('[BUG REPORT] Ticket access check: ${failure.status.name}');
      const settings = 'Settings → Account & Access → Installation Status';
      final message = switch (failure.status) {
        AuthStatus.verificationUnavailable ||
        AuthStatus.rateLimited =>
          'We couldn’t verify upload access. Open $settings or try again later.',
        AuthStatus.verificationUnsupported ||
        AuthStatus.androidKeyFailed ||
        AuthStatus.deviceUnsupported =>
          'To send feedback, request personal upload access in $settings.',
        _ => 'Check your upload access in $settings before sending feedback.',
      };
      return {'success': false, 'message': message};
    } catch (e, stackTrace) {
      debugError('[BUG REPORT] Create ticket exception: ${_describe(e)}');
      debugError('[BUG REPORT] Stack trace: $stackTrace');
      return {'success': false, 'message': 'Network error: ${_describe(e)}'};
    }
  }

  /// Step 2: Request an upload URL for a file
  Future<UploadSession?> requestUpload({
    required String deviceId,
    required String publicKey,
    required int fileSizeBytes,
    required String fileHash,
    required String appVersion,
    required String platform,
  }) async {
    try {
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      // One operation. Each retry sends the same bytes with a new proof.
      final operation = _operation();
      final payload = <String, dynamic>{
        'device_id': deviceId,
        'public_key': publicKey,
        'timestamp': timestamp,
        'file_size_bytes': fileSizeBytes,
        'file_hash': fileHash,
        'app_version': appVersion,
        'platform': platform,
      };

      final url = '$_base/request-upload';
      final fileSizeKb = (fileSizeBytes / 1024).toStringAsFixed(1);
      debugLog('[BUG REPORT] POST $url');
      debugLog('[BUG REPORT] Request payload:');
      debugLog('[BUG REPORT]   device_id: $deviceId');
      debugLog(
          '[BUG REPORT]   public_key: ${publicKey.length > 20 ? '${publicKey.substring(0, 20)}...' : publicKey}');
      debugLog(
          '[BUG REPORT]   file_size_bytes: $fileSizeBytes ($fileSizeKb KB)');
      debugLog('[BUG REPORT]   file_hash: ${fileHash.substring(0, 16)}...');
      debugLog('[BUG REPORT]   app_version: $appVersion');
      debugLog('[BUG REPORT]   platform: $platform');

      final stopwatch = Stopwatch()..start();
      http.Response? response;
      for (int attempt = 1; response == null; attempt++) {
        try {
          response = await _postJson('request-upload', payload, operation);
        } on Exception catch (e) {
          if (!_isTransportError(e) || attempt >= _requestUploadAttempts) {
            rethrow;
          }
          final delay = _retryDelayUnit * attempt; // 1s, 2s backoff
          debugWarn('[BUG REPORT] Request upload attempt '
              '$attempt/$_requestUploadAttempts got no answer '
              '(${_describe(e)}), '
              'retrying in ${delay.inMilliseconds / 1000}s...');
          await Future.delayed(delay);
        }
      }
      stopwatch.stop();

      debugLog(
          '[BUG REPORT] Response received in ${stopwatch.elapsedMilliseconds}ms');
      debugLog('[BUG REPORT] HTTP Status: ${response.statusCode}');

      if (_noteRefusal(response) != null) return null;
      if (response.statusCode != 200) {
        debugError('[BUG REPORT] HTTP error: ${response.statusCode}');
        debugError('[BUG REPORT] Server message: '
            '${_serverMessage(response.body) ?? '(none)'}');
        return null;
      }

      final data = json.decode(response.body) as Map<String, dynamic>;
      debugLog('[BUG REPORT] Response JSON:');
      debugLog('[BUG REPORT]   session_id: '
          '${data['session_id'] != null ? '(present)' : '(missing)'}');
      debugLog(
          '[BUG REPORT]   upload_url: ${data['upload_url'] != null ? '(present)' : '(missing)'}');
      debugLog('[BUG REPORT]   expires_at: ${data['expires_at']}');

      if (data['upload_url'] == null || data['session_id'] == null) {
        debugError('[BUG REPORT] Missing required fields in response');
        // Field names only: the answer can hold the session's upload token.
        debugError('[BUG REPORT] Response fields: ${data.keys.join(', ')}');
        return null;
      }

      final session = UploadSession.fromJson(data, fileHash: fileHash);
      if (_transport != null &&
          (session.uploadToken == null ||
              session.uploadUrl !=
                  '$_base/upload/?session_id=${session.sessionId}')) {
        // The file only ever goes to this server's own upload route.
        debugError('[BUG REPORT] Upload session names another address');
        return null;
      }
      _sessions[session.sessionId] = ServerConfig.revision.value;
      return session;
    } catch (e, stackTrace) {
      debugError('[BUG REPORT] Request upload exception: ${_describe(e)}');
      debugError('[BUG REPORT] Stack trace: $stackTrace');
      return null;
    }
  }

  /// A failure to get any answer back, as opposed to a server refusal.
  static bool _isTransportError(Object e) =>
      e is http.ClientException ||
      e is TimeoutException ||
      e is SocketException ||
      e is HttpException ||
      // The signed transport reports a lost request without its details.
      e is GrantFailure && e.status == AuthStatus.verificationUnavailable;

  /// A log line for an error. A raw one can quote an address or a body.
  String _describe(Object e) => _transport == null ? '$e' : '${e.runtimeType}';

  /// The signed upload: the two parts are frozen in memory, the file must
  /// still have the digest its session declared, and each attempt of one
  /// [operationId] proves the same bytes again.
  Future<http.Response> _signedUpload(
      UploadSession session, File file, String operationId) async {
    _pinned(session.sessionId);
    final declared = session.fileHash;
    final token = session.uploadToken;
    if (declared == null ||
        token == null ||
        session.uploadUrl != '$_base/upload/?session_id=${session.sessionId}') {
      throw invalidProof;
    }
    final operation = PreparedOperation.upload(
        audience: _origin,
        sessionId: session.sessionId,
        uploadToken: token,
        file: await file.readAsBytes(),
        fileHash: declared,
        operationId: operationId);
    _pinned(session.sessionId);
    return (await _transport!.send(operation)).toHttp();
  }

  /// Step 3: Upload the file using multipart/form-data
  Future<bool> uploadFile({
    required String uploadUrl,
    required File file,
    String? uploadToken,
  }) async =>
      await uploadFileAttempt(
          uploadUrl: uploadUrl, file: file, uploadToken: uploadToken) ==
      UploadAttemptOutcome.success;

  /// One upload attempt, saying how it went so the caller can tell a lost
  /// answer from a refusal.
  ///
  /// The key and the session's [uploadToken] go as form fields beside the
  /// file, never in [uploadUrl].
  Future<UploadAttemptOutcome> uploadFileAttempt({
    required String uploadUrl,
    required File file,
    String? uploadToken,
    UploadSession? session,
    String? operationId,
  }) async {
    try {
      _pinned(session?.sessionId);
      if (!DebugFileLogger.ownsFile(file) ||
          (ServerConfig.serverLocked &&
              !uploadUrl.startsWith('$_base/upload/?session_id='))) {
        return UploadAttemptOutcome.refused;
      }
      final filename = file.path.split('/').last;
      final fileSize = await file.length();
      final fileSizeKb = (fileSize / 1024).toStringAsFixed(1);

      debugLog('[BUG REPORT] POST $_base/upload/');
      debugLog('[BUG REPORT] Uploading: $filename ($fileSizeKb KB)');
      debugLog('[BUG REPORT] Content-Type: multipart/form-data');

      final stopwatch = Stopwatch()..start();
      final http.Response response;
      if (_transport != null) {
        if (session == null) return UploadAttemptOutcome.failed;
        response =
            await _signedUpload(session, file, operationId ?? _operation());
      } else {
        final request = http.MultipartRequest('POST', Uri.parse(uploadUrl))
          ..followRedirects = false;
        request.fields['key'] = _apiKey;
        if (uploadToken != null) request.fields['upload_token'] = uploadToken;

        request.files.add(await http.MultipartFile.fromPath(
          'debug_file',
          file.path,
          filename: filename,
        ));

        final streamedResponse =
            await _client.send(request).timeout(const Duration(seconds: 120));
        response = await http.Response.fromStream(streamedResponse);
      }
      stopwatch.stop();

      final durationSec =
          (stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(1);
      final speedKbps = fileSize > 0
          ? ((fileSize / 1024) / (stopwatch.elapsedMilliseconds / 1000))
              .toStringAsFixed(1)
          : '0';
      debugLog(
          '[BUG REPORT] Upload completed in ${durationSec}s ($speedKbps KB/s)');
      debugLog('[BUG REPORT] HTTP Status: ${response.statusCode}');

      if (_noteRefusal(response) != null) return UploadAttemptOutcome.refused;
      if (response.statusCode != 200) {
        if (response.statusCode == 400 && _isSessionClosed(response.body)) {
          debugWarn('[BUG REPORT] Upload refused: session closed');
          return UploadAttemptOutcome.sessionClosed;
        }
        debugError('[BUG REPORT] HTTP error: ${response.statusCode}');
        debugError('[BUG REPORT] Server message: '
            '${_serverMessage(response.body) ?? '(none)'}');
        return UploadAttemptOutcome.failed;
      }

      final data = json.decode(response.body) as Map<String, dynamic>;
      debugLog('[BUG REPORT] Response JSON:');
      debugLog('[BUG REPORT]   success: ${data['success']}');
      if (data['message'] != null) {
        debugLog('[BUG REPORT]   message: ${data['message']}');
      }
      if (data['stored_hash'] != null) {
        debugLog(
            '[BUG REPORT]   stored_hash: ${data['stored_hash'].toString().substring(0, 16)}...');
      }

      return data['success'] == true
          ? UploadAttemptOutcome.success
          : UploadAttemptOutcome.failed;
    } catch (e, stackTrace) {
      if (_isTransportError(e)) {
        debugWarn('[BUG REPORT] Upload attempt got no answer: ${_describe(e)}');
        return UploadAttemptOutcome.transportError;
      }
      debugError('[BUG REPORT] Upload file exception: ${_describe(e)}');
      debugError('[BUG REPORT] Stack trace: $stackTrace');
      return UploadAttemptOutcome.failed;
    }
  }

  /// The `message` of a server answer, or null when it has none.
  static String? _serverMessage(String body) {
    try {
      final data = json.decode(body);
      if (data is Map && data['message'] is String) {
        final text = (data['message'] as String).trim();
        if (text.isNotEmpty) return text;
      }
    } catch (_) {}
    return null;
  }

  static bool _isSessionClosed(String body) {
    try {
      final data = json.decode(body);
      if (data is Map && data['message'] is String) {
        return (data['message'] as String).trim().toLowerCase() ==
            'session closed';
      }
    } catch (_) {}
    return false;
  }

  /// Step 4: Confirm upload completion.
  ///
  /// True only when the server confirms the file and its hash matches. A
  /// dropped connection is retried (the server answers the same when asked
  /// again); a refusal is not.
  Future<bool> completeUpload({
    required String deviceId,
    required String publicKey,
    required String sessionId,
    required bool success,
    String? uploadToken,
    String? userNotes,
  }) async {
    try {
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final operation = _operation();
      final payload = <String, dynamic>{
        if (uploadToken != null) 'upload_token': uploadToken,
        'device_id': deviceId,
        'public_key': publicKey,
        'session_id': sessionId,
        'timestamp': timestamp,
        'success': success,
        if (userNotes != null) 'user_notes': userNotes,
      };

      final url = '$_base/upload-complete';
      debugLog('[BUG REPORT] POST $url');
      debugLog('[BUG REPORT] Request payload:');
      debugLog('[BUG REPORT]   device_id: $deviceId');
      debugLog('[BUG REPORT]   success: $success');
      if (userNotes != null) {
        debugLog('[BUG REPORT]   user_notes: $userNotes');
      }

      final stopwatch = Stopwatch()..start();
      http.Response? response;
      for (int attempt = 1; response == null; attempt++) {
        try {
          response = await _postJson('upload-complete', payload, operation,
              session: sessionId);
        } on Exception catch (e) {
          if (!_isTransportError(e) || attempt >= _completeAttempts) {
            rethrow;
          }
          final delay = _retryDelayUnit * attempt; // 1s, 2s backoff
          debugWarn('[BUG REPORT] Upload-complete attempt '
              '$attempt/$_completeAttempts got no answer '
              '(${_describe(e)}), '
              'retrying in ${delay.inMilliseconds / 1000}s...');
          await Future.delayed(delay);
        }
      }
      stopwatch.stop();

      debugLog(
          '[BUG REPORT] Response received in ${stopwatch.elapsedMilliseconds}ms');
      debugLog('[BUG REPORT] HTTP Status: ${response.statusCode}');

      if (_noteRefusal(response) != null) return false;
      if (response.statusCode != 200) {
        debugError('[BUG REPORT] HTTP error: ${response.statusCode}');
        debugError('[BUG REPORT] Server message: '
            '${_serverMessage(response.body) ?? '(none)'}');
        return false;
      }

      final data = json.decode(response.body) as Map<String, dynamic>;
      debugLog('[BUG REPORT] Response JSON:');
      debugLog('[BUG REPORT]   success: ${data['success']}');
      debugLog('[BUG REPORT]   hash_match: ${data['hash_match']}');
      if (data['message'] != null) {
        debugLog('[BUG REPORT]   message: ${data['message']}');
      }

      // hash_match false: the stored file is not the one that was hashed
      // here, so the upload failed even though the call itself worked.
      final completed = data['success'] == true && data['hash_match'] != false;
      return completed;
    } catch (e, stackTrace) {
      debugError('[BUG REPORT] Complete upload exception: ${_describe(e)}');
      debugError('[BUG REPORT] Stack trace: $stackTrace');
      return false;
    }
  }

  /// Upload a single debug file without creating a ticket
  /// Returns true if successful. Automatically splits large files into chunks.
  Future<bool> uploadDebugFileOnly({
    required File file,
    required String deviceId,
    required String publicKey,
    required String appVersion,
    required String devicePlatform,
    String? userNotes,
    BugReportProgressCallback? onProgress,
  }) =>
      _during(() async {
        if (!DebugFileLogger.ownsFile(file)) return false;
        final filename = file.path.split('/').last;

        _refusalMessage = null;
        debugLog('[DEBUG UPLOAD] ========================================');
        debugLog('[DEBUG UPLOAD] Starting single file upload');
        debugLog('[DEBUG UPLOAD] File: $filename');
        debugLog('[DEBUG UPLOAD] Device ID: $deviceId');
        debugLog('[DEBUG UPLOAD] ----------------------------------------');

        try {
          // Split file into chunks if needed
          final chunks = await DebugFileLogger.splitFileIntoChunks(file);
          final totalChunks = chunks.length;
          final isChunked = totalChunks > 1 || chunks.first.path != file.path;

          if (isChunked) {
            final fileSize = await file.length();
            debugLog(
                '[DEBUG UPLOAD] File (${(fileSize / 1024 / 1024).toStringAsFixed(1)} MB) split into $totalChunks chunks');
          }

          // Progress range: 0.1 to 0.9 divided across chunks
          final progressPerChunk = 0.8 / totalChunks;
          bool allSucceeded = true;

          try {
            for (int i = 0; i < totalChunks; i++) {
              final chunk = chunks[i];
              final chunkName = chunk.path.split('/').last;
              final chunkBase = 0.1 + (i * progressPerChunk);

              if (isChunked) {
                debugLog(
                    '[DEBUG UPLOAD] Chunk ${i + 1}/$totalChunks: $chunkName');
              }

              void reportChunkProgress(String status, double chunkProgress) {
                final overallProgress =
                    chunkBase + (chunkProgress * progressPerChunk);
                onProgress?.call(BugReportProgress(
                  status: isChunked
                      ? '$status (part ${i + 1}/$totalChunks)'
                      : status,
                  progress: overallProgress.clamp(0.0, 1.0),
                  currentFile: isChunked ? i + 1 : 1,
                  totalFiles: isChunked ? totalChunks : 1,
                ));
              }

              // Delay between chunks
              if (i > 0) {
                debugLog('[DEBUG UPLOAD] Waiting 1s before next chunk...');
                await Future.delayed(const Duration(seconds: 1));
              }

              // Step 1: Compute hash
              reportChunkProgress('Preparing file...', 0.0);
              debugLog('[DEBUG UPLOAD] Computing file hash...');
              final fileHash = await computeFileHash(chunk);
              final chunkSize = await chunk.length();
              final chunkSizeKb = (chunkSize / 1024).toStringAsFixed(1);
              debugLog(
                  '[DEBUG UPLOAD] Chunk size: $chunkSizeKb KB, Hash: ${fileHash.substring(0, 16)}...');

              // Step 2: Request upload URL
              reportChunkProgress('Requesting upload...', 0.2);
              debugLog('[DEBUG UPLOAD] Requesting upload URL...');
              final session = await requestUpload(
                deviceId: deviceId,
                publicKey: publicKey,
                fileSizeBytes: chunkSize,
                fileHash: fileHash,
                appVersion: appVersion,
                platform: devicePlatform,
              );

              if (session == null) {
                debugError(
                    '[DEBUG UPLOAD] FAILED: Could not get upload URL for $chunkName');
                allSucceeded = false;
                break;
              }
              debugLog('[DEBUG UPLOAD] Got upload session');

              // Step 3: Upload file
              reportChunkProgress('Uploading $chunkName...', 0.4);
              debugLog('[DEBUG UPLOAD] Uploading file...');
              final upload = await _uploadWithRetries(
                session: session,
                file: chunk,
                tag: '[DEBUG UPLOAD]',
              );

              if (upload == _UploadStepResult.failed) {
                debugError('[DEBUG UPLOAD] FAILED: Upload failed after '
                    '$_uploadAttempts attempts for $chunkName');
                allSucceeded = false;
                break;
              }

              // Step 4: Complete upload
              reportChunkProgress('Confirming upload...', 0.8);
              debugLog('[DEBUG UPLOAD] Confirming upload...');
              final completeSuccess = await completeUpload(
                deviceId: deviceId,
                publicKey: publicKey,
                sessionId: session.sessionId,
                uploadToken: session.uploadToken,
                success: true,
                userNotes: userNotes ?? 'Direct debug log upload',
              );

              if (!completeSuccess) {
                // Without the server's confirmation the file is not hash-checked
                // and its notes are not stored, so the upload did not succeed.
                debugError('[DEBUG UPLOAD] FAILED: Server did not confirm '
                    '$chunkName');
                allSucceeded = false;
                break;
              }

              debugLog('[DEBUG UPLOAD] Chunk ${i + 1}/$totalChunks complete');
            }
          } finally {
            // Clean up temp chunk files
            if (isChunked) {
              debugLog(
                  '[DEBUG UPLOAD] Cleaning up $totalChunks temp chunk files');
              await DebugFileLogger.cleanupChunkFiles(chunks);
            }
          }

          if (allSucceeded) {
            onProgress?.call(BugReportProgress(
              status: 'Complete!',
              progress: 1.0,
              currentFile: totalChunks,
              totalFiles: totalChunks,
            ));
            debugLog('[DEBUG UPLOAD] ========================================');
            debugLog(
                '[DEBUG UPLOAD] Upload complete: $filename${isChunked ? ' ($totalChunks chunks)' : ''}');
            debugLog('[DEBUG UPLOAD] ========================================');
          } else {
            debugLog('[DEBUG UPLOAD] ========================================');
            debugLog('[DEBUG UPLOAD] Upload FAILED: $filename');
            debugLog('[DEBUG UPLOAD] ========================================');
          }

          return allSucceeded;
        } catch (e, stackTrace) {
          debugError('[DEBUG UPLOAD] Exception: $e');
          debugError('[DEBUG UPLOAD] Stack trace: $stackTrace');
          return false;
        }
      });

  /// Compute SHA-256 hash of a file
  Future<String> computeFileHash(File file) async {
    final bytes = await file.readAsBytes();
    final digest = sha256.convert(bytes);
    return digest.toString();
  }

  /// Get the current device platform string
  static String getDevicePlatform() {
    if (kIsWeb) return 'web';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    return 'unknown';
  }

  void dispose() {
    _client.close();
  }
}

/// The server a report is being sent to.
class _Server {
  _Server.selected()
      : revision = ServerConfig.revision.value,
        origin = ServerConfig.siteUrl,
        base = ServerConfig.debugSubmitUrl;
  final int revision;
  final String origin;
  final String base;
}

/// The server selection changed while a report was being sent.
class _ServerChanged implements Exception {
  const _ServerChanged();

  @override
  String toString() => 'Server changed during the report';
}
