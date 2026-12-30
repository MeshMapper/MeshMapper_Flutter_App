import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../debug/store_capture.dart';
import '../models/connection_state.dart';
import '../providers/app_state_provider.dart';
import '../services/location_consent.dart';
import '../services/permission_disclosure_service.dart';
import '../services/portal_account_service.dart';
import '../services/precise_location_gate.dart';
import '../services/server_config.dart';
import '../utils/debug_logger_io.dart';
import '../widgets/app_toast.dart';
import '../widgets/ping_controls.dart' show ConnectRadioNotification;
import 'home_screen.dart';
import 'log_screen.dart';
import 'connection_screen.dart';
import 'settings_screen.dart';
import 'settings/installation_status_page.dart';
import 'settings/wardriving_settings_page.dart';
import 'settings/wardriving_upgrade_page.dart';
import 'graph_screen.dart';
import 'onboarding/onboarding_prompt_gate.dart';

/// Main scaffold with bottom navigation
class MainScaffold extends StatefulWidget {
  const MainScaffold({super.key});

  @override
  State<MainScaffold> createState() => _MainScaffoldState();
}

class _MainScaffoldState extends State<MainScaffold> {
  int _selectedIndex = 0;
  bool _hasCheckedDisclosure = false;
  bool _carpeaterPromptOpen = false;
  bool _carpeaterNoticeOpen = false;
  bool _linkPromptDialogOpen = false;
  bool _preciseLocationDialogOpen = false;
  AppStateProvider? _appStateForUpgrade;
  bool _signInErrorToastOpen = false;
  final _onboardingGate = OnboardingPromptGate();
  final _onboardingGuidePresenter = OnboardingGuidePresenter();
  bool _startupPromptsSettled = false;
  bool _onboardingGuideOpen = false;
  bool _driveNoticeOpen = false;

  /// Debug-only store capture mode: opens on a chosen tab and skips the
  /// startup prompts so screenshots show the screen, not a dialog.
  bool get _capturing => kDebugMode && StoreCaptureConfig.active != null;

  // Built per frame so the Log screen knows when it is the tab on screen:
  // the IndexedStack keeps every tab alive, so being built says nothing.
  List<Widget> _screens(bool allowAntennaPrompt) => [
        NotificationListener<ConnectRadioNotification>(
          onNotification: (_) {
            _selectTab(3);
            return true;
          },
          child: const HomeScreen(),
        ),
        LogScreen(active: _selectedIndex == 1),
        const GraphScreen(),
        ConnectionScreen(allowAntennaPrompt: allowAntennaPrompt),
        const SettingsScreen(),
      ];

  @override
  void initState() {
    super.initState();
    if (kDebugMode && StoreCaptureConfig.active != null) {
      _selectedIndex = StoreCaptureConfig.active!.screen.tabIndex;
    }
    _onboardingGuidePresenter.coordinator
        .addListener(_onOnboardingReservationChanged);
    // Android's Precise Location upgrade at Connect goes through the same
    // disclosure as every other location prompt, which needs this context.
    if (!kIsWeb && Platform.isAndroid) {
      _appStateForUpgrade = context.read<AppStateProvider>()
        ..preciseLocationUpgradeRequester = _requestPreciseLocationUpgrade;
    }
    // Check disclosure after first frame (needs context)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkAndShowDisclosure();
    });
  }

  @override
  void dispose() {
    _appStateForUpgrade?.preciseLocationUpgradeRequester = null;
    _onboardingGuidePresenter.coordinator
        .removeListener(_onOnboardingReservationChanged);
    super.dispose();
  }

  void _onOnboardingReservationChanged() {
    if (mounted) setState(() {});
  }

  /// Ensure location permission at startup. The disclosure comes up inside
  /// [_ensureLocationPermission].
  Future<void> _checkAndShowDisclosure() async {
    if (_hasCheckedDisclosure) return;
    _hasCheckedDisclosure = true;

    try {
      if (kIsWeb) {
        // Web: No disclosure dialog needed, just request permission
        // This triggers the browser's native location permission prompt
        debugLog(
            '[DISCLOSURE] Web platform - requesting GPS permission directly');
        await _requestWebGpsPermission();
        return;
      }

      debugLog('[DISCLOSURE] Ensuring location permission');
      await _ensureLocationPermission();
    } finally {
      if (mounted) {
        setState(() => _startupPromptsSettled = true);
      }
    }
  }

  Future<void> _showOnboardingGuide() async {
    final appState = context.read<AppStateProvider>();
    try {
      await _onboardingGuidePresenter.showAutomatic(
        context,
        complete: appState.completeOnboardingGuide,
        returnToMap: () => setState(() => _selectedIndex = 0),
      );
    } finally {
      _onboardingGate.markAutomaticAttemptClosed();
      if (mounted) {
        setState(() => _onboardingGuideOpen = false);
      }
    }
  }

  /// Request GPS permission on web (triggers browser's native prompt)
  Future<void> _requestWebGpsPermission() async {
    LocationPermission permission = await Geolocator.checkPermission();
    debugLog('[DISCLOSURE] Web GPS permission check: $permission');

    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
      debugLog('[DISCLOSURE] Web GPS permission after request: $permission');
    }

    final granted = permission == LocationPermission.always ||
        permission == LocationPermission.whileInUse;

    if (granted && mounted) {
      debugLog('[DISCLOSURE] Web GPS permission granted, starting GPS service');
      final appState = context.read<AppStateProvider>();
      await appState.restartGpsAfterPermission();
    }
  }

  /// Show the location disclosure. False means Not Now: skip the request and
  /// leave GPS off.
  Future<bool> _discloseLocation() async {
    if (_capturing) {
      await LocationConsent.markAgreed();
      return true;
    }
    if (!mounted) return false;
    debugLog('[DISCLOSURE] Showing location disclosure dialog');
    final agreed = await PermissionDisclosureService.showLocationDisclosure(
      context,
    );
    if (!agreed) debugLog('[DISCLOSURE] Location disclosure declined');
    return agreed;
  }

  /// Ensure location permission. Shows the disclosure until it is agreed to
  /// and again before every system prompt (Google Play), requests when the
  /// prompt can still appear, restarts GPS when granted, and surfaces a
  /// settings CTA when the permission has been permanently denied.
  Future<void> _ensureLocationPermission() async {
    bool granted = false;

    // Until it is agreed to, the disclosure comes up even when location is
    // already granted: review devices can install with it granted.
    var disclosed = false;
    if (!await LocationConsent.hasAgreed()) {
      if (!await _discloseLocation()) return;
      disclosed = true;
    }

    if (Platform.isIOS) {
      // iOS: Request location via Geolocator
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        if (!disclosed && !await _discloseLocation()) return;
        permission = await Geolocator.requestPermission();
      }
      debugLog('[DISCLOSURE] iOS location permission: $permission');
      // Denied for good: the Connect tab says so and offers the settings.
      if (permission == LocationPermission.deniedForever) return;
      granted = permission == LocationPermission.always ||
          permission == LocationPermission.whileInUse;
    } else {
      // Android: only request if needed so previously granted permission just restarts GPS.
      var status = await Permission.locationWhenInUse.status;
      var deniedSilently = false;
      if (status.isDenied) {
        if (!disclosed && !await _discloseLocation()) return;
        final stopwatch = Stopwatch()..start();
        status = await Permission.locationWhenInUse.request();
        stopwatch.stop();
        // Android stops showing the dialog after two refusals but can still
        // report plain `denied`, answered in a few milliseconds. Treat that
        // like a permanent denial so the user is offered the settings.
        deniedSilently = status.isDenied &&
            PermissionDisclosureService.deniedWithoutDialog(stopwatch.elapsed);
        debugLog('[DISCLOSURE] Android location request took '
            '${stopwatch.elapsedMilliseconds}ms');
      }
      debugLog('[DISCLOSURE] Android location permission: $status');
      if (status.isPermanentlyDenied || deniedSilently) {
        if (deniedSilently) {
          debugLog('[DISCLOSURE] Location denied without a system dialog, '
              'offering app settings');
        }
        // Denied for good, or approximate only once the precise upgrade
        // was refused: the Connect tab says so and offers the settings.
        return;
      }
      granted = status.isGranted;
    }

    // If permission was granted, restart GPS service (it skipped starting earlier)
    if (granted && mounted) {
      debugLog('[DISCLOSURE] Permission granted, starting GPS service');
      final appState = context.read<AppStateProvider>();
      await appState.restartGpsAfterPermission();
    }
  }

  /// Android: re-request fine location while only approximate is granted,
  /// after the usual disclosure (Google Play wants it before every system
  /// location prompt). Android 12+ answers with its "precise" upgrade dialog.
  /// True when the request was made. Starts no GPS.
  Future<bool> _requestPreciseLocationUpgrade() async {
    if (!mounted) return false;
    final status = await Permission.locationWhenInUse.status;
    if (status.isPermanentlyDenied) {
      debugLog('[GPS] Fine location permanently denied, no re-request');
      return false;
    }
    if (!await _discloseLocation()) return false;
    final result = await Permission.locationWhenInUse.request();
    debugLog('[GPS] Fine location re-request returned $result');
    return true;
  }

  /// Explains a connect refused for approximate location.
  void _showPreciseLocationDialog() {
    debugLog('[GPS] Showing the Precise Location needed dialog');
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text(preciseLocationDialogTitle),
        content: const Text(preciseLocationDialogBody),
        actions: [
          TextButton(
            onPressed: () {
              debugLog('[GPS] Precise Location dialog: cancelled');
              Navigator.pop(dialogContext);
            },
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              debugLog('[GPS] Precise Location dialog: opening app settings');
              Navigator.pop(dialogContext);
              Geolocator.openAppSettings();
            },
            child: const Text('Open settings'),
          ),
        ],
      ),
    );
  }

  /// One-tap offer to bind the connected radio to the signed-in account.
  ///
  /// Mirrors the flood-disabled alert: a postFrameCallback plus a local
  /// open-guard, because build() runs on every provider notify.
  Future<void> _showLinkPrompt() async {
    final appState = context.read<AppStateProvider>();
    final deviceName = appState.portalLinkPromptDeviceName ?? 'this device';
    final accountName = appState.portalAccount?.displayName ?? 'your account';
    debugLog('[ACCOUNT] Showing the device link prompt');

    // try/finally, not a plain assignment: anything that throws between here
    // and the reset (a dialog torn down mid-route, a respondToLinkPrompt
    // failure) would leave the guard latched TRUE for the life of the screen,
    // and the prompt could never be shown again this session.
    try {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Link This Device?'),
          content: Text(
            "Link '$deviceName' to your MeshMapper account ($accountName)? "
            'Wardriving data from this device will count toward your account. '
            'Its points move onto your account the next time the leaderboard '
            'updates, which can take up to 24 hours.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('No thanks'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Link Device'),
            ),
          ],
        ),
      );

      final outcome = await appState.respondToLinkPrompt(accepted ?? false);
      // Released BEFORE the outcome is presented, as before: the outcome
      // dialog is its own modal and must not hold the prompt guard.
      _linkPromptDialogOpen = false;
      if (!mounted) return;
      await showLinkOutcome(context, outcome);
    } finally {
      _linkPromptDialogOpen = false;
    }
  }

  /// Present a link result. Success is a toast; the two cases that need the
  /// user to go somewhere else get a dialog. Every other outcome (network,
  /// server, unsupported firmware, unauthorized) is deliberately SILENT:
  /// linking must never look like a wardriving failure.
  static Future<void> showLinkOutcome(
      BuildContext context, PortalLinkOutcome outcome) async {
    switch (outcome.status) {
      case PortalLinkStatus.linked:
        final account = outcome.accountName ?? 'your MeshMapper account';
        final linked = outcome.adoptedCount > 1
            ? 'Linked to $account and claimed ${outcome.adoptedCount} radios'
            : 'Linked to $account';
        AppToast.success(
          context,
          '$linked. Points move over at the next leaderboard update, within '
          '24 hours.',
          duration: const Duration(seconds: 6),
        );
      case PortalLinkStatus.adoptionRequired:
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Claim This Radio in the Portal'),
            content: Text(
              'This radio is in a group of ${outcome.adoptionDeviceCount} '
              'that a region admin set up before accounts existed. To claim '
              'it, sign in at ${ServerConfig.portalHost}, choose Link a companion '
              'and link this same radio over Bluetooth. All '
              '${outcome.adoptionDeviceCount} radios in the group move to '
              'your account together.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('OK'),
              ),
            ],
          ),
        );
      case PortalLinkStatus.alreadyLinkedOtherAccount:
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Already Linked Elsewhere'),
            content: const Text(
              'This radio is already linked to a different MeshMapper '
              'account. Unlink it there first, then link it here.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('OK'),
              ),
            ],
          ),
        );
      case PortalLinkStatus.skipped:
      case PortalLinkStatus.unauthorized:
      case PortalLinkStatus.failed:
        break;
    }
  }

  /// Report a failed sign-in.
  ///
  /// The codes are the bounded set `PortalAccountService` emits (the portal's
  /// own are already held to `^[a-z_]{1,32}$` by `_sanitizeErrorCode`), but the
  /// copy is written here so an unrecognized code can never reach the user as
  /// raw text.
  void _showPortalSignInError(String code) {
    debugLog('[ACCOUNT] Reporting a failed sign-in (reason=$code)');
    // A cancel is a decision, not a failure, so it gets the neutral toast.
    final isCancel = code == 'denied' || code == 'access_denied';
    final message = switch (code) {
      'denied' || 'access_denied' => 'Sign-in cancelled',
      'expired' => 'That sign-in expired. Please try again',
      'timeout' ||
      'network' =>
        'Could not reach MyMeshMapper. Check your connection',
      'upload_request_invalid' =>
        'Couldn’t confirm this request. Sign in again to start a new one.',
      'code_invalid' => 'That sign-in link was already used. Please try again',
      _ => 'Sign-in did not finish. Please try again',
    };
    if (isCancel) {
      AppToast.info(context, message);
    } else {
      AppToast.error(context, message);
    }
  }

  void _showCarpeaterReentryDialog() {
    final appState = context.read<AppStateProvider>();
    debugLog('[APP] Showing the CARpeater re-entry prompt');
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('CARpeater filter reset'),
        content: const Text(
          'Your CARpeater filter now needs the full public key of your '
          'CARpeater. The key is shared with MeshMapper so every wardriver '
          'in your region filters it too.\n\n'
          'Pick it from the repeater list or paste the key in Settings.',
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              appState.dismissCarpeaterReentry();
            },
            child: const Text("I don't use a CARpeater"),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => const WardrivingSettingsPage(),
              ));
            },
            child: const Text('Open settings'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    final onboardingModalLaneReserved = _onboardingGate.reservesModalLane(
      isMobile: !kIsWeb,
      stateLoaded: appState.onboardingGuideStateLoaded,
      isDue: appState.shouldShowOnboardingGuide && !_capturing,
    );
    final onboardingPresentationReserved =
        _onboardingGuidePresenter.coordinator.isReserved;

    // Android or iOS can reclaim the app while the portal is open.
    // Restore the result over the originating tab, without starting a
    // second browser visit or resuming a radio connection.
    final access = appState.grants;
    if (access != null &&
        access.hasUploadReturn &&
        _startupPromptsSettled &&
        !onboardingModalLaneReserved &&
        !onboardingPresentationReserved &&
        !_onboardingGuideOpen &&
        ModalRoute.isCurrentOf(context) == true) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            appState.grants != access ||
            ModalRoute.isCurrentOf(context) != true) {
          return;
        }
        final fromConnect = access.takeUploadReturn();
        if (fromConnect == null) return;
        _selectTab(fromConnect ? 3 : 4);
        Navigator.of(context).push(MaterialPageRoute<void>(
            builder: (_) => InstallationStatusPage(
                setup: fromConnect ? access : null,
                fromConnect: fromConnect,
                restored: true)));
      });
    }

    // Listen for map navigation requests from log screen
    if (appState.requestMapTabSwitch && _selectedIndex != 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          setState(() {
            _selectedIndex = 0; // Switch to map tab
          });
          appState.clearMapTabSwitchRequest();
        }
      });
    }

    // Listen for error log requests - switch to Log tab
    if (appState.requestErrorLogSwitch && _selectedIndex != 1) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          setState(() {
            _selectedIndex = 1; // Switch to Log tab
          });
          // Don't clear yet - LogScreen needs to see it to switch to Error tab
        }
      });
    }

    if (!onboardingPresentationReserved &&
        _onboardingGate.shouldSchedule(
          isMobile: !kIsWeb,
          startupPromptsSettled: _startupPromptsSettled,
          stateLoaded: appState.onboardingGuideStateLoaded,
          isDue: appState.shouldShowOnboardingGuide && !_capturing,
        )) {
      _onboardingGate.markScheduled();
      _onboardingGuideOpen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _showOnboardingGuide();
        }
      });
    }

    // MyMeshMapper account link offer (post-connection, non-fatal).
    // A pending prompt survives disconnect by design (the provider no-ops
    // safely if it is answered afterwards), but never RAISE the dialog for a
    // dead connection: the link handshake needs the radio to sign a nonce.
    if (appState.isConnected &&
        appState.portalLinkPromptPending &&
        !onboardingModalLaneReserved &&
        !onboardingPresentationReserved &&
        !_onboardingGuideOpen &&
        !_linkPromptDialogOpen) {
      _linkPromptDialogOpen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _showLinkPrompt();
      });
    }

    // A failed MyMeshMapper sign-in is reported HERE and nowhere else: the
    // browser round trip outlives the Settings tap that started it, so by the
    // time the callback lands there is no live call site left to answer. The
    // scaffold survives the trip whichever tab the user comes back to. Like its
    // sibling prompts it waits for the onboarding lane: a toast raised under
    // the welcome dialog or the fullscreen guide is never seen, and clearing
    // the error there would lose it. Held, not cleared, until the lane is free.
    if (appState.portalSignInError != null &&
        !onboardingModalLaneReserved &&
        !onboardingPresentationReserved &&
        !_onboardingGuideOpen &&
        !_signInErrorToastOpen) {
      _signInErrorToastOpen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _signInErrorToastOpen = false;
        if (!mounted) return;
        final code = appState.portalSignInError;
        if (code == null) return;
        appState.clearPortalSignInError();
        _showPortalSignInError(code);
      });
    }

    // A connect refused for approximate location is explained here, whichever
    // tab the tap came from (the Connection screen, the remembered companion,
    // Siri).
    if (appState.preciseLocationPromptDue &&
        !onboardingModalLaneReserved &&
        !onboardingPresentationReserved &&
        !_onboardingGuideOpen &&
        !_preciseLocationDialogOpen) {
      _preciseLocationDialogOpen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _preciseLocationDialogOpen = false;
        if (!mounted) return;
        if (!appState.preciseLocationPromptDue) return;
        appState.acknowledgePreciseLocationPrompt();
        _showPreciseLocationDialog();
      });
    }

    // The CARpeater re-entry prompt is raised by the provider at the end of a
    // connect and shown here, whichever tab the user is on.
    if (appState.carpeaterReentryPromptDue &&
        !onboardingModalLaneReserved &&
        !onboardingPresentationReserved &&
        !_onboardingGuideOpen &&
        !_carpeaterPromptOpen) {
      _carpeaterPromptOpen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _carpeaterPromptOpen = false;
        if (!mounted) return;
        if (!appState.carpeaterReentryPromptDue) return;
        appState.acknowledgeCarpeaterReentryPrompt();
        _showCarpeaterReentryDialog();
      });
    }

    if (appState.carpeaterCapNotice != null &&
        !onboardingModalLaneReserved &&
        !onboardingPresentationReserved &&
        !_onboardingGuideOpen &&
        !_carpeaterNoticeOpen) {
      _carpeaterNoticeOpen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _carpeaterNoticeOpen = false;
        if (!mounted) return;
        final message = appState.carpeaterCapNotice;
        if (message == null) return;
        appState.clearCarpeaterCapNotice();
        AppToast.error(context, message);
      });
    }

    final promptsReady = ServerConfig.isAlpha &&
        !_capturing &&
        _startupPromptsSettled &&
        !onboardingModalLaneReserved &&
        !onboardingPresentationReserved &&
        !_onboardingGuideOpen &&
        !_linkPromptDialogOpen &&
        !_preciseLocationDialogOpen &&
        !_carpeaterPromptOpen &&
        !appState.isAnonymousReconnectInProgress;
    if (promptsReady &&
        !_driveNoticeOpen &&
        _selectedIndex == 0 &&
        appState.driveNoticeDue &&
        access?.hasUploadReturn != true &&
        !appState.autoPingEnabled &&
        !appState.isAutoPingStarting &&
        ModalRoute.isCurrentOf(context) == true) {
      _driveNoticeOpen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        try {
          if (_selectedIndex != 0 || appState.autoPingEnabled ||
              appState.isAutoPingStarting || ModalRoute.isCurrentOf(context) != true) {
            return;
          }
          final advanced = await Navigator.of(context).push<bool>(
            MaterialPageRoute(builder: (_) => WardrivingUpgradePage(
              floodsOn: appState.preferences.includeScopedFloods,
            )),
          );
          await appState.dismissDriveNotice();
          if (context.mounted && advanced == true) {
            openWardrivingSettings(context, advanced: true);
          }
        } finally {
          if (mounted) setState(() => _driveNoticeOpen = false);
        }
      });
    }

    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    return Scaffold(
      body: Stack(
        children: [
          IndexedStack(
            index: _selectedIndex,
            children: _screens(promptsReady && !_driveNoticeOpen &&
                (_selectedIndex == 0 || _selectedIndex == 3)),
          ),
          if (appState.isAnonymousReconnectInProgress)
            Positioned.fill(
              child: Container(
                color: Colors.black54,
                child: Center(
                  child: _buildAnonymousReconnectOverlay(appState),
                ),
              ),
            ),
        ],
      ),
      bottomNavigationBar: isLandscape
          ? _buildCompactNavBar(appState)
          : _buildStandardNavBar(appState),
    );
  }

  Widget _buildAnonymousReconnectOverlay(AppStateProvider appState) {
    final enabling = appState.anonymousReconnectEnabling;
    final step = appState.connectionStep;
    final totalSteps = ConnectionStepExtension.totalSteps;
    final progress = step.stepNumber > 0 ? step.stepNumber / totalSteps : 0.0;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 280),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
        decoration: BoxDecoration(
          color: const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(16),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.4),
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(
              color: Colors.orange.shade400,
            ),
            const SizedBox(height: 20),
            Text(
              ServerConfig.isAlpha
                  ? (enabling ? 'Changing radio name…' : 'Restoring radio name…')
                  : enabling
                  ? 'Enabling Anonymous Mode...'
                  : 'Disabling Anonymous Mode...',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.grey.shade100,
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 16),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: progress,
                backgroundColor: Colors.grey.shade800,
                color: Colors.orange.shade400,
                minHeight: 4,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              step.description,
              style: TextStyle(
                color: Colors.grey.shade400,
                fontSize: 13,
              ),
            ),
            if (step.stepNumber > 0)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'Step ${step.stepNumber} of $totalSteps',
                  style: TextStyle(
                    color: Colors.grey.shade600,
                    fontSize: 12,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Compact navigation bar for landscape mode (icon-only, shorter height)
  Widget _buildCompactNavBar(AppStateProvider appState) {
    // Pad for the system navigation/gesture bar so the icons aren't hidden
    // behind it in landscape; the surface background fills the inset area (#224).
    return Container(
      padding:
          EdgeInsets.only(bottom: MediaQuery.of(context).viewPadding.bottom),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        border: Border(
          top: BorderSide(
            color: Theme.of(context).colorScheme.outlineVariant,
            width: 0.5,
          ),
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          _buildCompactNavItem(
            icon: Icons.map_outlined,
            activeIcon: Icons.map,
            index: 0,
          ),
          _buildCompactNavItem(
            icon: Icons.list_alt_outlined,
            activeIcon: Icons.list_alt,
            index: 1,
            showBadge: appState.hasUnseenErrors,
          ),
          _buildCompactNavItem(
            icon: Icons.history_outlined,
            activeIcon: Icons.history,
            index: 2,
          ),
          _buildCompactNavItem(
            icon: appState.isConnected
                ? Icons.bluetooth_connected
                : Icons.bluetooth,
            activeIcon: appState.isConnected
                ? Icons.bluetooth_connected
                : Icons.bluetooth,
            index: 3,
            color: appState.isConnected ? Colors.green : null,
          ),
          _buildCompactNavItem(
            icon: Icons.settings_outlined,
            activeIcon: Icons.settings,
            index: 4,
          ),
        ],
      ),
    );
  }

  Widget _buildCompactNavItem({
    required IconData icon,
    required IconData activeIcon,
    required int index,
    bool showBadge = false,
    Color? color,
  }) {
    final isSelected = _selectedIndex == index;
    final effectiveColor = color ??
        (isSelected
            ? Theme.of(context).colorScheme.primary
            : Theme.of(context).colorScheme.onSurfaceVariant);

    return GestureDetector(
      onTap: () => _selectTab(index),
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 64,
        height: 56,
        child: Center(
          child: Badge(
            isLabelVisible: showBadge,
            child: Icon(
              isSelected ? activeIcon : icon,
              size: 24,
              color: effectiveColor,
            ),
          ),
        ),
      ),
    );
  }

  void _selectTab(int index) {
    setState(() => _selectedIndex = index);
    // The tab stays mounted offstage. Check a restored login on entry,
    // sharing the account page's hourly throttle and server backoff.
    if (index == 4 && !kIsWeb) {
      final app = context.read<AppStateProvider>();
      if (app.isPortalLoggedIn) unawaited(app.refreshPortalAccount());
    }
  }

  /// Standard navigation bar for portrait mode
  Widget _buildStandardNavBar(AppStateProvider appState) {
    return BottomNavigationBar(
      currentIndex: _selectedIndex,
      onTap: _selectTab,
      backgroundColor: Theme.of(context).colorScheme.surface,
      selectedItemColor: Theme.of(context).colorScheme.primary,
      unselectedItemColor: Theme.of(context).colorScheme.onSurfaceVariant,
      type: BottomNavigationBarType.fixed,
      selectedFontSize: 11,
      unselectedFontSize: 11,
      iconSize: 22,
      items: [
        const BottomNavigationBarItem(
          icon: Icon(Icons.map_outlined),
          activeIcon: Icon(Icons.map),
          label: 'Map',
        ),
        BottomNavigationBarItem(
          icon: Badge(
            isLabelVisible: appState.hasUnseenErrors,
            child: const Icon(Icons.list_alt_outlined),
          ),
          activeIcon: Badge(
            isLabelVisible: appState.hasUnseenErrors,
            child: const Icon(Icons.list_alt),
          ),
          label: 'Log',
        ),
        const BottomNavigationBarItem(
          icon: Icon(Icons.history_outlined),
          activeIcon: Icon(Icons.history),
          label: 'History',
        ),
        BottomNavigationBarItem(
          icon: Icon(
            appState.isConnected ? Icons.bluetooth_connected : Icons.bluetooth,
            color: appState.isConnected ? Colors.green : null,
          ),
          activeIcon: Icon(
            appState.isConnected ? Icons.bluetooth_connected : Icons.bluetooth,
            color: appState.isConnected ? Colors.green : null,
          ),
          label: appState.isConnected ? 'Connected' : 'Connect',
        ),
        const BottomNavigationBarItem(
          icon: Icon(Icons.settings_outlined),
          activeIcon: Icon(Icons.settings),
          label: 'Settings',
        ),
      ],
    );
  }
}
