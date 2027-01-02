import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../providers/app_state_provider.dart';
import '../services/debug_file_logger.dart';
import '../services/debug_submit_service.dart';
import '../services/server_config.dart';
import '../utils/constants.dart';
import '../utils/debug_logger_io.dart';
import 'log_upload_consent.dart';

/// Bottom sheet for submitting bug reports with optional debug log uploads
class BugReportSheet extends StatefulWidget {
  final AppStateProvider appState;
  final ScrollController scrollController;

  const BugReportSheet({
    super.key,
    required this.appState,
    required this.scrollController,
  });

  @override
  State<BugReportSheet> createState() => _BugReportSheetState();
}

class _BugReportSheetState extends State<BugReportSheet> {
  final _formKey = GlobalKey<FormState>();
  final _usernameController = TextEditingController();
  final _titleController = TextEditingController();
  final _descriptionController = TextEditingController();

  String _platform = 'app'; // app, map, other
  String _ticketType = 'bug'; // bug, enhancement
  bool _uploadLogs = false;
  final Set<String> _selectedLogFiles = {};
  bool _isSubmitting = false;
  String? _errorMessage;

  // Progress tracking
  double _progress = 0.0;
  String _progressStatus = '';
  int? _currentFile;
  int? _totalFiles;

  // Uploadable log files (excludes currently active log)
  List<File> _availableLogFiles = [];
  bool _isLoadingFiles = true;

  @override
  void initState() {
    super.initState();
    if (ServerConfig.isAlpha) return;
    _account = widget.appState.portalAccount?.id;
    widget.appState.addListener(_accountChanged);
    _usernameController.addListener(_edit);
    _email.addListener(_edit);
    _descriptionController.addListener(_edit);
    _titleController.addListener(_edit);
    if (!kIsWeb) _loadUploadableFiles();
    // Auto-populate username from remembered device (companion name for reconnect)
    final rememberedName = widget.appState.rememberedDevice?.name;
    if (rememberedName != null) {
      // Strip MeshCore- prefix if present
      _usernameController.text =
          rememberedName.replaceFirst(RegExp(r'^MeshCore-'), '');
    }
  }

  Future<void> _loadUploadableFiles() async {
    try {
      // Listed as they are. The live log is rotated once, at submit, and
      // only when logs are attached, never on opening the dialog.
      final files = await widget.appState.listDebugLogFiles();
      if (mounted) {
        setState(() {
          _availableLogFiles = files.where(DebugFileLogger.ownsFile).toList();
          _isLoadingFiles = false;
        });
      }
    } catch (e) {
      debugError('[BUG REPORT] Failed to load uploadable files: $e');
      if (mounted) {
        setState(() {
          _availableLogFiles = [];
          _isLoadingFiles = false;
        });
      }
    }
  }

  @override
  void dispose() {
    if (!ServerConfig.isAlpha) widget.appState.removeListener(_accountChanged);
    _email.dispose();
    _usernameController.dispose();
    _titleController.dispose();
    _descriptionController.dispose();
    super.dispose();
  }

  void _toggleFile(String path) {
    setState(() {
      if (_selectedLogFiles.contains(path)) {
        _selectedLogFiles.remove(path);
      } else {
        _selectedLogFiles.add(path);
      }
    });
  }

  void _onProgressUpdate(BugReportProgress progress) {
    if (mounted) {
      setState(() {
        _progress = progress.progress;
        _progressStatus = progress.status;
        _currentFile = progress.currentFile;
        _totalFiles = progress.totalFiles;
      });
    }
  }

  final _email = TextEditingController();
  final _submission = DebugSubmitService.newSubmission();
  bool _accountEmail = false;
  bool _attach = false;
  bool _confirming = false;
  int? _account;
  final _revision = ServerConfig.revision.value;

  bool get _question => _ticketType == 'question';
  bool get _allowFiles => !kIsWeb && _ticketType != 'feature';
  bool get _signedIn => _account != null;
  bool get _validEmail {
    final address = _email.text.trim();
    if (address.length > 254 ||
        !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(address)) {
      return false;
    }
    final parts = address.split('@');
    final local = parts.first;
    if (local.length > 64 ||
        (!local.startsWith('"') &&
            (local.startsWith('.') || local.endsWith('.') || local.contains('..')))) {
      return false;
    }
    return parts.last.split('.').every((label) =>
        label.isNotEmpty && label.length <= 63 &&
        !label.startsWith('-') && !label.endsWith('-'));
  }

  // The support endpoint counts Unicode code points (mb_strlen). TextField's
  // counter counts graphemes, which can contain multiple code points.
  String? _limitError(TextEditingController field, int max) =>
      field.text.trim().runes.length > max ? 'Shorten this entry.' : null;

  bool get _ready {
    final body = _descriptionController.text.trim();
    if (!_accountEmail &&
        (_question || _email.text.trim().isNotEmpty) &&
        !_validEmail) {
      return false;
    }
    if (_limitError(_usernameController, 50) != null ||
        _limitError(_descriptionController, 2000) != null) {
      return false;
    }
    if (_question) return body.isNotEmpty;
    return body.runes.length >= 20 &&
        _titleController.text.trim().runes.length >= 5 &&
        _limitError(_titleController, 100) == null;
  }

  void _edit() {
    if (mounted && !_isSubmitting) setState(() {});
  }

  void _accountChanged() {
    final id = widget.appState.portalAccount?.id;
    if (id != _account && mounted) {
      setState(() {
        _account = id;
        _accountEmail = false;
        _attach = false;
      });
    }
  }

  Future<void> _submit() async {
    if (ServerConfig.isAlpha ||
        !_ready ||
        _isSubmitting ||
        _confirming ||
        !_formKey.currentState!.validate()) {
      return;
    }
    final selected =
        _allowFiles && _uploadLogs ? Set.of(_selectedLogFiles) : <String>{};
    final account = _account;
    final useEmail = _accountEmail;
    final attach = _attach;
    if (selected.isNotEmpty) {
      _confirming = true;
      final agreed = await confirmLogUpload(context);
      _confirming = false;
      if (!agreed || !mounted) return;
    }
    setState(() {
      _isSubmitting = true;
      _errorMessage = null;
      _progress = 0;
      _progressStatus = 'Sending to Support…';
      _currentFile = null;
      _totalFiles = null;
    });
    final app = widget.appState;
    final service = DebugSubmitService(transport: app.signedTransport);
    try {
      final files = <File>[];
      if (selected.isNotEmpty) {
        final fresh = await app.prepareDebugLogsForUpload();
        files.addAll(fresh.where((file) =>
            selected.contains(file.path) && DebugFileLogger.ownsFile(file)));
        if (files.length != selected.length) throw StateError('Logs changed');
      }
      if (!mounted) return;
      if (account != _account || _revision != ServerConfig.revision.value) {
        throw StateError('Owner changed');
      }
      final result = await service.submitBugReport(
          submission: _submission,
          title: _titleController.text,
          body: _descriptionController.text,
          platform: _platform,
          ticketType: _ticketType,
          companion: _usernameController.text,
          accountEmail: useEmail,
          attachAccount: attach,
          accountId: account,
          accountProof: app.supportProof,
          email: _email.text,
          deviceId: app.lastConnectedDeviceName ?? 'not-connected',
          publicKey: app.devicePublicKey ??
              app.lastConnectedPublicKey ??
              'not-connected',
          appVersion: AppConstants.appVersion,
          devicePlatform: DebugSubmitService.getDevicePlatform(),
          debugFiles: files,
          onProgress: _onProgressUpdate);
      if (!mounted) return;
      if (result.success) {
        Navigator.of(context).pop(result);
        return;
      }
      setState(() {
        _isSubmitting = false;
        _errorMessage = result.errorMessage;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
          _errorMessage =
              'Check your account and selected logs, then try again.';
        });
      }
    } finally {
      service.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (ServerConfig.isAlpha) return const SizedBox.shrink();
    final theme = Theme.of(context);

    // Show progress view when submitting
    if (_isSubmitting) {
      return PopScope(canPop: false, child: _buildProgressView(theme));
    }

    return Column(
      children: [
        // Drag handle
        Center(
          child: Container(
            width: 40,
            height: 4,
            margin: const EdgeInsets.only(top: 12, bottom: 8),
            decoration: BoxDecoration(
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),

        // Header with icon
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
          child: Row(
            children: [
              Icon(Icons.feedback_outlined,
                  color: theme.colorScheme.primary, size: 28),
              const SizedBox(width: 12),
              Expanded(
                  child: Text('Contact Support',
                      style: theme.textTheme.titleLarge)),
              IconButton(
                icon: const Icon(Icons.close),
                onPressed:
                    _isSubmitting ? null : () => Navigator.of(context).pop(),
                tooltip: 'Close',
              ),
            ],
          ),
        ),

        const Divider(height: 1),

        // Scrollable content
        Expanded(
          child: GestureDetector(
            onTap: () => FocusScope.of(context).unfocus(),
            behavior: HitTestBehavior.opaque,
            child: Form(
              key: _formKey,
              child: ListView(
                controller: widget.scrollController,
                padding: const EdgeInsets.all(20),
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                children: [
                  Text(
                    'Your message goes privately to MeshMapper Support.',
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 16),
                  _buildSectionLabel(theme, Icons.category, 'Category'),
                  const SizedBox(height: 8),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'bug', label: Text('Bug')),
                      ButtonSegment(value: 'feature', label: Text('Feature')),
                      ButtonSegment(value: 'question', label: Text('Question')),
                    ],
                    selected: {_ticketType},
                    showSelectedIcon: false,
                    onSelectionChanged: (v) =>
                        setState(() => _ticketType = v.first),
                  ),
                  const SizedBox(height: 16),
                  _buildSectionLabel(theme, Icons.devices, 'Related to'),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, children: [
                    _buildPlatformChip(
                        theme, 'App', 'app', Icons.phone_android),
                    _buildPlatformChip(theme, 'Map', 'map', Icons.map),
                    _buildPlatformChip(theme, 'MyMeshMapper', 'mymeshmapper',
                        Icons.account_circle_outlined),
                    _buildPlatformChip(
                        theme, 'Other', 'other', Icons.more_horiz),
                  ]),
                  const SizedBox(height: 16),
                  _buildSectionLabel(
                      theme, Icons.cell_tower, 'Companion Name (optional)'),
                  const SizedBox(height: 8),
                  TextFormField(
                      key: const ValueKey('companion'),
                      controller: _usernameController,
                      maxLength: 50,
                      decoration: _buildInputDecoration(theme, hintText: 'Radio name')
                          .copyWith(errorText: _limitError(_usernameController, 50))),
                  if (!_question) ...[
                    _buildSectionLabel(theme, Icons.title, 'Title'),
                    const SizedBox(height: 8),
                    TextFormField(
                        key: const ValueKey('title'),
                        controller: _titleController,
                        maxLength: 100,
                        decoration: _buildInputDecoration(theme,
                            hintText: 'Brief summary (at least 5 characters)')
                            .copyWith(errorText: _limitError(_titleController, 100))),
                  ],
                  _buildSectionLabel(theme, Icons.description,
                      _question ? 'Your question' : 'Description'),
                  const SizedBox(height: 8),
                  TextFormField(
                      key: const ValueKey('message'),
                      controller: _descriptionController,
                      textCapitalization: TextCapitalization.sentences,
                      maxLines: 5,
                      maxLength: 2000,
                      decoration: _buildInputDecoration(theme,
                          alignLabelWithHint: true,
                          hintText: _question
                              ? 'What would you like to know?'
                              : 'Include at least 20 characters.')
                          .copyWith(errorText: _limitError(_descriptionController, 2000))),
                  if (_signedIn)
                    CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Use my account email'),
                        value: _accountEmail,
                        onChanged: (v) =>
                            setState(() => _accountEmail = v == true)),
                  if (!_accountEmail) ...[
                    _buildSectionLabel(theme, Icons.email_outlined,
                        _question ? 'Email for follow-up (required)' : 'Email (optional)'),
                    const SizedBox(height: 8),
                    TextFormField(
                        key: const ValueKey('email'),
                        controller: _email,
                        keyboardType: TextInputType.emailAddress,
                        decoration: _buildInputDecoration(theme,
                                hintText: 'you@example.com')
                            .copyWith(
                                helperText:
                                    _question && _email.text.trim().isEmpty
                                        ? 'Support needs an email to reply.'
                                        : null,
                                errorText: _email.text.trim().isNotEmpty &&
                                        !_validEmail
                                    ? 'Enter a valid email address.'
                                    : null)),
                  ],
                  if (_signedIn)
                    CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Attach MyMeshMapper account'),
                        subtitle: Text(widget.appState.portalAccount!.displayName),
                        value: _attach,
                        onChanged: (v) => setState(() => _attach = v == true)),
                  // Debug logs section (mobile only)
                  if (_allowFiles && _isLoadingFiles) ...[
                    const SizedBox(height: 24),
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHighest
                            .withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color:
                              theme.colorScheme.outline.withValues(alpha: 0.3),
                        ),
                      ),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                              child: Text(
                            'Preparing log files...',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          )),
                        ],
                      ),
                    ),
                  ],
                  // Debug logs section - always visible when files available
                  if (_allowFiles &&
                      !_isLoadingFiles &&
                      _availableLogFiles.isNotEmpty) ...[
                    const SizedBox(height: 24),
                    _buildSectionLabel(theme, Icons.description, 'Debug Logs'),
                    const SizedBox(height: 8),
                    Container(
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHighest
                            .withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color:
                              theme.colorScheme.outline.withValues(alpha: 0.3),
                        ),
                      ),
                      child: Column(
                        children: [
                          // Header with attach toggle
                          SwitchListTile(
                            title: const Text('Include debug logs'),
                            subtitle: Text(
                              'Select logs to attach to this report',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                            value: _uploadLogs,
                            onChanged: _isSubmitting
                                ? null
                                : (value) {
                                    setState(() {
                                      _uploadLogs = value;
                                      if (!_uploadLogs) {
                                        _selectedLogFiles.clear();
                                      }
                                    });
                                  },
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 16, vertical: 4),
                          ),
                          Divider(
                            height: 1,
                            color: theme.colorScheme.outline
                                .withValues(alpha: 0.3),
                          ),
                          // Log file list - only shown when toggle is on
                          if (_uploadLogs)
                            ...List.generate(_availableLogFiles.length,
                                (index) {
                              final file = _availableLogFiles[index];
                              final filename = file.path.split('/').last;
                              final sizeBytes = file.lengthSync();
                              final isSelected =
                                  _selectedLogFiles.contains(file.path);

                              // Format size and show part count for oversized files
                              String sizeDisplay;
                              final partCount =
                                  DebugFileLogger.estimatePartCount(sizeBytes);
                              if (sizeBytes >=
                                  DebugFileLogger.maxUploadSizeBytes) {
                                final sizeMb = (sizeBytes / 1024 / 1024)
                                    .toStringAsFixed(1);
                                sizeDisplay = '$sizeMb MB ($partCount parts)';
                              } else {
                                sizeDisplay =
                                    '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
                              }
                              if (file.path == DebugFileLogger.currentLogPath) {
                                sizeDisplay = '$sizeDisplay (current)';
                              }

                              return ListTile(
                                dense: true,
                                leading: Checkbox(
                                  value: isSelected,
                                  onChanged: _isSubmitting
                                      ? null
                                      : (_) => _toggleFile(file.path),
                                ),
                                title: Text(
                                  filename,
                                  style: const TextStyle(fontSize: 13),
                                ),
                                trailing: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 8, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: theme
                                        .colorScheme.surfaceContainerHighest,
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    sizeDisplay,
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                onTap: _isSubmitting
                                    ? null
                                    : () => _toggleFile(file.path),
                              );
                            }),
                        ],
                      ),
                    ),
                  ],

                  // Error message
                  if (_errorMessage != null) ...[
                    const SizedBox(height: 16),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.error.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: theme.colorScheme.error.withValues(alpha: 0.3),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.error_outline,
                            size: 20,
                            color: theme.colorScheme.error,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _errorMessage!,
                              style: TextStyle(color: theme.colorScheme.error),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],

                  // Bottom padding for safe area
                  SizedBox(height: MediaQuery.of(context).padding.bottom + 80),
                ],
              ),
            ),
          ),
        ),

        // Sticky bottom action bar
        Container(
          padding: EdgeInsets.fromLTRB(
            20,
            12,
            20,
            MediaQuery.of(context).padding.bottom + 12,
          ),
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            border: Border(
              top: BorderSide(
                color: theme.colorScheme.outline.withValues(alpha: 0.3),
              ),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed:
                      _isSubmitting ? null : () => Navigator.of(context).pop(),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  child: const Text('Cancel'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: FilledButton.icon(
                  onPressed: _isSubmitting || !_ready ? null : _submit,
                  icon: _isSubmitting
                      ? SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: theme.colorScheme.onPrimary,
                          ),
                        )
                      : const Icon(Icons.send, size: 18),
                  label: Text(_isSubmitting ? 'Submitting...' : 'Submit'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildProgressView(ThemeData theme) {
    return Column(
      children: [
        // Drag handle
        Center(
          child: Container(
            width: 40,
            height: 4,
            margin: const EdgeInsets.only(top: 12, bottom: 8),
            decoration: BoxDecoration(
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),

        // Header
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
          child: Row(
            children: [
              Icon(Icons.feedback_outlined,
                  color: theme.colorScheme.primary, size: 28),
              const SizedBox(width: 12),
              Text('Submitting...', style: theme.textTheme.titleLarge),
            ],
          ),
        ),

        const Divider(height: 1),

        // Progress content
        Expanded(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Animated icon
                  Container(
                    width: 80,
                    height: 80,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primaryContainer
                          .withValues(alpha: 0.3),
                      shape: BoxShape.circle,
                    ),
                    child: Center(
                      child: SizedBox(
                        width: 40,
                        height: 40,
                        child: CircularProgressIndicator(
                          strokeWidth: 3,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 32),

                  // Status text
                  Text(
                    _progressStatus.isNotEmpty
                        ? _progressStatus
                        : 'Please wait...',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 8),

                  // File counter
                  if (_totalFiles != null && _currentFile != null)
                    Text(
                      'File $_currentFile of $_totalFiles',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  const SizedBox(height: 24),

                  // Progress bar
                  SizedBox(
                    width: 250,
                    child: Column(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: LinearProgressIndicator(
                            value: _progress,
                            backgroundColor:
                                theme.colorScheme.surfaceContainerHighest,
                            color: theme.colorScheme.primary,
                            minHeight: 8,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '${(_progress * 100).toInt()}%',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),

        // Bottom hint
        Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            12,
            20,
            MediaQuery.of(context).padding.bottom + 12,
          ),
          child: Text(
            'Please don\'t close this screen',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSectionLabel(ThemeData theme, IconData icon, String label) {
    return Row(
      children: [
        Icon(icon, size: 18, color: theme.colorScheme.primary),
        const SizedBox(width: 8),
        Expanded(
            child: Text(
          label,
          style: theme.textTheme.titleSmall?.copyWith(
            color: theme.colorScheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
        )),
      ],
    );
  }

  InputDecoration _buildInputDecoration(
    ThemeData theme, {
    String? hintText,
    bool alignLabelWithHint = false,
  }) {
    return InputDecoration(
      hintText: hintText,
      alignLabelWithHint: alignLabelWithHint,
      filled: true,
      fillColor: theme.colorScheme.surfaceContainerHighest,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: theme.colorScheme.outline),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(
          color: theme.colorScheme.outline.withValues(alpha: 0.5),
        ),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: theme.colorScheme.primary, width: 2),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: theme.colorScheme.error),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: theme.colorScheme.error, width: 2),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    );
  }

  Widget _buildPlatformChip(
    ThemeData theme,
    String label,
    String value,
    IconData icon,
  ) {
    final isSelected = _platform == value;
    return FilterChip(
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: 16,
            color: isSelected
                ? theme.colorScheme.onSecondaryContainer
                : theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 6),
          Text(label),
        ],
      ),
      selected: isSelected,
      onSelected: _isSubmitting
          ? null
          : (selected) {
              if (selected) {
                setState(() => _platform = value);
              }
            },
      showCheckmark: false,
    );
  }
}

/// Show the bug report dialog and return the result
Future<BugReportResult?> showBugReportDialog(
  BuildContext context,
  AppStateProvider appState,
) async {
  if (ServerConfig.isAlpha || kIsWeb) return null;
  return showModalBottomSheet<BugReportResult>(
    context: context,
    isScrollControlled: true,
    enableDrag: false,
    isDismissible: false,
    useSafeArea: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (context) => DraggableScrollableSheet(
      initialChildSize: 0.9,
      minChildSize: 0.5,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, scrollController) => BugReportSheet(
        appState: appState,
        scrollController: scrollController,
      ),
    ),
  );
}

/// Retry state belongs to this dialog. Closing it discards the selection.
class TicketSubmitted extends StatefulWidget {
  const TicketSubmitted(this.result, {super.key});
  final BugReportResult result;
  @override
  State<TicketSubmitted> createState() => _TicketSubmittedState();
}

class _TicketSubmittedState extends State<TicketSubmitted> {
  late BugReportResult result = widget.result;
  bool copied = false;
  bool busy = false;
  Future<void> retry() async {
    if (busy || result.retry == null || ServerConfig.isAlpha) return;
    setState(() => busy = true);
    try {
      final next = await result.retry!();
      if (mounted) setState(() => result = next);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final number = 'MM-${result.issueNumber}';
    return PopScope(
        canPop: !busy,
        child: AlertDialog(
          title: const Text('Ticket Submitted'),
          content: SingleChildScrollView(
              child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Row(children: [
                  Expanded(
                      child: SelectableText(number,
                          style: Theme.of(context).textTheme.titleLarge)),
                  TextButton.icon(
                      icon: Icon(copied ? Icons.check : Icons.copy),
                      label: Text(copied ? 'Copied' : 'Copy'),
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: number));
                        if (mounted) setState(() => copied = true);
                      }),
                ]),
                if (result.willReply)
                  const Text('We’ll reply by email if follow-up is needed.'),
                if (result.uploadedFileCount + result.failedFileCount > 0)
                  Text(
                      'Debug logs: ${result.uploadedFileCount} uploaded, ${result.failedFileCount} failed.'),
                if (result.errorMessage != null) Text(result.errorMessage!),
              ])),
          actions: [
            if (result.retry != null)
              TextButton(
                  onPressed: busy ? null : retry,
                  child: Text(busy ? 'Uploading…' : 'Retry Upload')),
            FilledButton(
                onPressed: busy ? null : () => Navigator.pop(context),
                child: const Text('Done')),
          ],
        ));
  }
}
