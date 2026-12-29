import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/repeater.dart';
import '../providers/app_state_provider.dart';
import '../screens/settings/connection_antenna.dart';
import '../screens/settings/installation_status_page.dart';
import '../screens/settings/wardriving_settings_page.dart';
import '../services/ping_service.dart';
import '../services/server_config.dart';
import '../services/repeater_admin/manage_target.dart';
import '../services/repeater_admin/repeater_admin_models.dart';
import '../services/status/ping_control_labels.dart';
import '../services/status/session_status.dart';
import '../utils/debug_logger_io.dart';
import '../utils/ping_colors.dart';
import 'repeater_admin_sheet.dart';
import 'repeater_picker_sheet.dart';

/// The render-only facts every ping-control layout reads: the offline / zone
/// blocks, the Hybrid word, which mode is running, and whether a stop is
/// pending. Everything else a button shows comes from [AppStateProvider.sessionStatus],
/// the one model the glance surfaces read too, so the phone cannot drift from
/// what the watch and the Live Activity say. Timers and countdowns come from
/// that model's per-lane deadlines, not from here.
PingRenderFacts _renderFactsOf(AppStateProvider s) {
  final prefs = s.preferences;
  return (
    txBlockedByOffline: s.offlineMode && s.isConnected,
    txNotAllowed: s.isConnected && !s.txAllowed,
    hybridEnabled: prefs.hybridModeEnabled,
    isTxModeRunning: s.autoPingEnabled &&
        (s.autoMode == AutoMode.active || s.autoMode == AutoMode.hybrid),
    isPassiveModeRunning: s.autoPingEnabled && s.autoMode == AutoMode.passive,
    isTargetedRunning: s.isTargetedModeRunning,
    isPendingDisable: s.isPendingDisable,
  );
}

/// The three flags the blocking hint needs that are not session state: whether
/// the radio is connected and whether the antenna and power are declared. The
/// hint is a projection of the ping validators, which the model deliberately
/// does not carry, so it stays on facts.
PingHintFacts _hintFactsOf(AppStateProvider s) {
  final prefs = s.preferences;
  return (
    isConnected: s.isConnected,
    externalAntennaSet: prefs.externalAntennaSet,
    isPowerSet:
        prefs.autoPowerSet || prefs.powerLevelSet || s.deviceModel != null,
  );
}

/// The icon for a blocking reason. Exhaustive on purpose: a new reason in the
/// shared table cannot be added without this failing to compile.
IconData _hintIcon(StatusHint hint) => switch (hint) {
      StatusHint.antennaRequired => Icons.settings_input_antenna,
      StatusHint.powerRequired => Icons.bolt,
      StatusHint.airborne => Icons.airplanemode_active,
      StatusHint.noGpsLock => Icons.gps_off,
      StatusHint.gpsInaccurate => Icons.gps_not_fixed,
      StatusHint.outsideServiceArea => Icons.wrong_location,
    };

Color _hintColor(StatusHint hint) => switch (hint) {
      StatusHint.antennaRequired => Colors.orange,
      StatusHint.powerRequired => Colors.orange,
      StatusHint.airborne => Colors.red,
      StatusHint.noGpsLock => Colors.blue,
      StatusHint.gpsInaccurate => Colors.orange,
      StatusHint.outsideServiceArea => Colors.red,
    };

/// Whether [mode]'s button should show the "Scopes" badge (owner ruling 15):
/// a small pill at the corner of the running mode's button while the app is
/// asking a discovered repeater for its scopes
/// ([AppStateProvider.isScopeRequestActive]). Only Discovery and Hybrid ever
/// send a scope request. Active broadcasts on the shared channel and Trace
/// targets one repeater's zero-hop path, so both always answer false here,
/// regardless of [isScopeRequestActive].
bool showsScopesBadge(
  AutoMode mode, {
  required bool isModeRunning,
  required bool isScopeRequestActive,
}) {
  switch (mode) {
    case AutoMode.passive:
    case AutoMode.hybrid:
      return isModeRunning && isScopeRequestActive;
    case AutoMode.active:
    case AutoMode.targeted:
      return false;
  }
}

/// The phrase a screen reader adds to a mode button's label while its
/// [ScopesBadge] shows, so the pill is not a purely visual affordance.
const String scopesBadgeSemanticsSuffix = ', asking repeaters for scopes';

/// [label] with [scopesBadgeSemanticsSuffix] appended while [active], else
/// [label] unchanged.
String scopesBadgeSemanticsLabel(String label, bool active) =>
    active ? '$label$scopesBadgeSemanticsSuffix' : label;

/// The small "Scopes" pill itself. Purely presentational: every caller
/// decides whether to show it and where to position it (each button's own
/// corner). Colour is `PingColors.scopes`, the same accent the log tab's SCP
/// entries use.
class ScopesBadge extends StatelessWidget {
  const ScopesBadge({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: PingColors.scopes,
        borderRadius: BorderRadius.circular(8),
      ),
      child: const Text(
        'Scopes',
        style: TextStyle(
          fontSize: 8,
          fontWeight: FontWeight.w600,
          color: Colors.black87,
        ),
      ),
    );
  }
}

/// Fields the ping-control widgets depend on for their enabled/label state.
/// Used with `context.select` so the controls rebuild ONLY when one of these
/// changes — not on every GPS / noise-floor / battery `notifyListeners()`
/// (~1–2 Hz during wardriving). Timer (countdown) values are deliberately
/// excluded; they update via the inner `ListenableBuilder(timerListenable)`
/// in each widget. Keep this in sync with the `appState.*` reads in the build
/// bodies below — a missing field means a button can go stale while idle.
typedef _ControlsDeps = ({
  bool listeningOnly,
  ListeningAction listeningAction,
  PingValidation pingValidation,
  PingValidation manualValidation,
  PingValidation autoValidation,
  bool autoPingEnabled,
  AutoMode autoMode,
  bool isTargetedModeRunning,
  bool hybridModeEnabled,
  bool isPendingDisable,
  bool isPingSending,
  bool isAutoPingStarting,
  bool isPingInProgress,
  bool isConnected,
  bool offlineMode,
  bool txAllowed,
  bool externalAntenna,
  bool externalAntennaSet,
  bool isPowerSet,
  bool floodTrafficEnabled,
  bool hasTargetRepeaterId,
  bool isRepeaterAdminActive,
  bool isScopeRequestActive,
});

_ControlsDeps _controlsDepsOf(AppStateProvider s) {
  final prefs = s.preferences;
  final targetId = s.targetRepeaterId;
  return (
    listeningOnly: s.listeningOnly,
    listeningAction: s.listeningAction,
    pingValidation: s.pingValidation,
    manualValidation: s.manualPingValidation,
    autoValidation: s.autoModeValidation,
    autoPingEnabled: s.autoPingEnabled,
    autoMode: s.autoMode,
    isTargetedModeRunning: s.isTargetedModeRunning,
    hybridModeEnabled: prefs.hybridModeEnabled,
    isPendingDisable: s.isPendingDisable,
    isPingSending: s.isPingSending,
    isAutoPingStarting: s.isAutoPingStarting,
    isPingInProgress: s.isPingInProgress,
    isConnected: s.isConnected,
    offlineMode: s.offlineMode,
    txAllowed: s.txAllowed,
    externalAntenna: prefs.externalAntenna,
    externalAntennaSet: prefs.externalAntennaSet,
    isPowerSet:
        prefs.autoPowerSet || prefs.powerLevelSet || s.deviceModel != null,
    floodTrafficEnabled: s.floodTrafficEnabled,
    hasTargetRepeaterId: targetId != null && targetId.isNotEmpty,
    isRepeaterAdminActive: s.isRepeaterAdminActive,
    isScopeRequestActive: s.isScopeRequestActive,
  );
}

/// Subset of provider state the Trace Mode section depends on.
///
/// Every field the Start predicate reads must live here, or the button goes
/// stale: the section rebuilds only when this record changes, so a flipped
/// antenna/power pref or a cleared auto-start flag would not re-enable it.
typedef _TargetedDeps = ({
  bool isTargetedModeRunning,
  int traceHopBytes,
  String? targetRepeaterId,
  bool isConnected,
  bool externalAntennaSet,
  bool isPowerSet,
  bool isAutoPingStarting,
  bool isRepeaterAdminActive,
  bool isPingInProgress,
  bool isPingSending,
  bool isAutoReconnecting,
  int repeaterCount,
  int? companionFirmwareVersionCode,
  // Manage waits on it; the provider notifies when it flips.
  bool isScopeRadioBusy,
});

/// The Trace row's Selector record, public so a test can drive the real
/// selector against a fake provider.
@visibleForTesting
Object targetedDepsOf(AppStateProvider s) => _targetedDepsOf(s);

_TargetedDeps _targetedDepsOf(AppStateProvider s) {
  final prefs = s.preferences;
  return (
    isTargetedModeRunning: s.isTargetedModeRunning,
    traceHopBytes: s.traceHopBytes,
    targetRepeaterId: s.targetRepeaterId,
    isConnected: s.isConnected,
    externalAntennaSet: prefs.externalAntennaSet,
    isPowerSet:
        prefs.autoPowerSet || prefs.powerLevelSet || s.deviceModel != null,
    isAutoPingStarting: s.isAutoPingStarting,
    isRepeaterAdminActive: s.isRepeaterAdminActive,
    isPingInProgress: s.isPingInProgress,
    isPingSending: s.isPingSending,
    isAutoReconnecting: s.isAutoReconnecting,
    repeaterCount: s.repeaterCount,
    companionFirmwareVersionCode: s.companionFirmwareVersionCode,
    isScopeRadioBusy: s.isScopeRadioBusy,
  );
}

bool _showFloodActions(AppStateProvider state) =>
    state.floodTrafficEnabled &&
    (!state.isConnected || (!state.offlineMode && state.txAllowed));

Widget listeningControls(AppStateProvider state) {
  final running = state.autoPingEnabled;
  final action = state.listeningAction;
  return Center(
      child: FittedBox(
    fit: BoxFit.scaleDown,
    child: Row(mainAxisSize: MainAxisSize.min, children: [
      const Icon(Icons.hearing),
      const SizedBox(width: 8),
      const Text('Listening only'),
      const SizedBox(width: 8),
      if (running)
        TextButton(
          onPressed: () => state.toggleAutoPing(state.autoMode),
          child: const Text('Stop'),
        )
      else if (action == ListeningAction.installation)
        Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => const InstallationStatusPage())),
            child: const Text(InstallationStatusPage.title),
          ),
        )
      else if (action == ListeningAction.reconnect)
        const Text('Reconnect to start a new drive')
      else
        TextButton(
          onPressed: state.checkTransmitCapacity,
          child: const Text('Retry'),
        ),
    ]),
  ));
}

/// Modern ping control panel with icon-based buttons and animated status
class PingControls extends StatelessWidget {
  const PingControls({super.key});

  static double portraitHeight(AppStateProvider app, {required bool compact}) {
    final height = compact ? 78.0 : 146.0;
    // Leave room for a two-line title and explanation above the panel.
    return height + (_floodsPaused(app) ? 92 : 0);
  }

  @override
  Widget build(BuildContext context) {
    if (ServerConfig.isAlpha) return const WardrivingPanel();
    // Rebuild only when control-relevant state changes — NOT on every GPS /
    // noise-floor / battery notify. Countdown values update via the inner
    // ListenableBuilder(timerListenable) below, so they're excluded here.
    context.select<AppStateProvider, _ControlsDeps>(_controlsDepsOf);
    final appState = context.read<AppStateProvider>();
    return ListenableBuilder(
      listenable: appState.timerListenable,
      builder: (_, __) {
        if (appState.sessionStatus.activity == SessionActivity.listeningOnly) {
          return listeningControls(appState);
        }
        final manualValidation = appState
            .manualPingValidation; // Manual ping validation (no distance check)
        final autoValidation = appState.autoModeValidation;
        final canPingManual =
            manualValidation == PingValidation.valid; // For Send Ping button
        final canStartAuto = autoValidation == PingValidation.valid;
        final isActiveModeRunning =
            appState.autoPingEnabled && appState.autoMode == AutoMode.active;
        final isPassiveModeRunning =
            appState.autoPingEnabled && appState.autoMode == AutoMode.passive;
        final isHybridModeRunning =
            appState.autoPingEnabled && appState.autoMode == AutoMode.hybrid;
        final isTxModeRunning = isActiveModeRunning || isHybridModeRunning;
        final isTargetedRunning = appState.isTargetedModeRunning;
        final hybridEnabled = appState.preferences.hybridModeEnabled;
        final isPendingDisable = appState
            .isPendingDisable; // Disable pending, waiting for RX window to complete
        final isAutoStarting = appState
            .isAutoPingStarting; // True while an auto mode is starting (pre-first-notify)
        final cooldownActive = appState.cooldownTimer
            .isRunning; // Shared cooldown after disabling Active Mode
        final manualCooldownActive = appState.manualPingCooldownTimer
            .isRunning; // Manual ping cooldown (15 seconds)
        final rxWindowActive =
            appState.rxWindowTimer.isRunning; // RX listening window after ping
        final isPingSending = appState
            .isPingSending; // True immediately when manual ping button clicked
        final autoPingWaiting =
            appState.autoPingTimer.isRunning; // Waiting for next auto ping
        final discoveryWindowActive = appState.discoveryWindowTimer
            .isRunning; // Discovery listening window countdown (Discovery Mode)

        // TX is blocked when offline mode is active and connected
        final txBlockedByOffline = appState.offlineMode && appState.isConnected;

        // Hide flood actions while the radio or regional policy prevents TX.
        final txNotAllowed = appState.isConnected && !appState.txAllowed;

        final prefs = appState.preferences;
        final isPowerSet = prefs.autoPowerSet ||
            prefs.powerLevelSet ||
            appState.deviceModel != null;

        // Every word on these buttons comes from the shared table, so the
        // phone cannot drift away from what the watch and the Live Activity
        // say about the same instant.
        final status = appState.sessionStatus;
        final rf = _renderFactsOf(appState);
        // Which button owns a pending stop. Read from the shared table so the
        // colour, the caption and the word can never point at different
        // buttons: stopping Discovery lights up Discovery, not Active/Hybrid.
        final txStopping = isTxStopping(status, rf);
        final passiveStopping = isPassiveStopping(status, rf);

        final hint =
            blockingHint(_hintFactsOf(appState), appState.pingValidation);
        final blockingIcon = hint == null ? null : _hintIcon(hint.hint);
        final blockingColor = hint == null ? null : _hintColor(hint.hint);

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Action buttons row
            Row(
              children: [
                if (_showFloodActions(appState)) ...[
                  // Send Ping button
                  // State flow: "Send Ping" → "Sending..." → "Listening Xs" → "Cooldown Xs" → "Send Ping"
                  // Manual pings use 15-second cooldown, no distance requirement
                  // When Active/Discovery Mode is running, just shows "Send Ping" (disabled)
                  Expanded(
                    child: PingActionButton(
                      icon: Icons.cell_tower,
                      label: portraitSendPingLabel(status, rf),
                      color: const Color(0xFF0EA5E9), // sky-500
                      enabled: canPingManual &&
                          // Grey Send Ping while an auto mode is starting so the
                          // single-ping icon doesn't show until the first auto ping
                          // fires (matches active/passive gating) (#389)
                          !isAutoStarting &&
                          !isTxModeRunning &&
                          !isTargetedRunning &&
                          !cooldownActive &&
                          !manualCooldownActive &&
                          !txBlockedByOffline &&
                          !txNotAllowed &&
                          !rxWindowActive &&
                          !isPingSending &&
                          !appState.isRepeaterAdminActive &&
                          !discoveryWindowActive &&
                          !isPendingDisable,
                      isActive: (isPingSending || rxWindowActive) &&
                          !isTxModeRunning, // Only active during manual ping flow
                      onPressed: () => _sendPing(context, appState),
                      showCooldown:
                          false, // No longer needed - countdown shown in label
                      subtitle: txBlockedByOffline
                          ? 'Offline Mode'
                          : txNotAllowed
                              ? 'Zone full'
                              : null, // No "Move Xm" - manual pings have no distance requirement
                      subtitleColor: txBlockedByOffline
                          ? Colors.orange
                          : txNotAllowed
                              ? Colors.red
                              : null,
                    ),
                  ),
                  const SizedBox(width: 10),

                  // Active/Hybrid Mode button (toggle)
                  // When hybridEnabled: shows as "Hybrid Mode" with compare_arrows icon
                  // When ON: shows "Sending..."/"Discovering..." → "Listening Xs" → "Next ping Xs" cycle
                  // When OFF after being ON: shows "Cooldown Xs" like other buttons
                  // During manual ping: shows "Cooldown Xs" (disabled)
                  Expanded(
                    child: PingActionButton(
                      icon:
                          hybridEnabled ? Icons.compare_arrows : Icons.sensors,
                      label: portraitActiveModeLabel(status, rf),
                      color: txStopping
                          ? Colors.orange
                          : isTxModeRunning
                              ? const Color(0xFF22C55E) // green-500
                              : const Color(0xFF6366F1), // indigo-500
                      enabled: !isPendingDisable &&
                          !isTargetedRunning &&
                          !isAutoStarting &&
                          ((isTxModeRunning ||
                                  (canStartAuto &&
                                      !isPassiveModeRunning &&
                                      !cooldownActive &&
                                      !isPingSending &&
                                      !appState.isRepeaterAdminActive &&
                                      !rxWindowActive)) &&
                              !txBlockedByOffline &&
                              !txNotAllowed),
                      isActive: txStopping || isTxModeRunning,
                      onPressed: () => hybridEnabled
                          ? _toggleHybridAuto(context, appState)
                          : _toggleTxRxAuto(context, appState),
                      showCooldown: false,
                      subtitle: txBlockedByOffline
                          ? 'Offline Mode'
                          : txNotAllowed
                              ? 'Zone full'
                              : (txStopping ? 'Stopping' : null),
                      subtitleColor: txBlockedByOffline
                          ? Colors.orange
                          : txNotAllowed
                              ? Colors.red
                              : Colors.orange,
                      showScopesBadge: showsScopesBadge(AutoMode.hybrid,
                          isModeRunning: isHybridModeRunning,
                          isScopeRequestActive: appState.isScopeRequestActive),
                    ),
                  ),
                  const SizedBox(width: 10),
                ],

                // Discovery Mode button (toggle)
                // When ON: shows "Listening..." then "Next disc Xs" cycle
                // When OFF: returns to normal, Active/Hybrid Mode re-enables immediately
                // Disabled during manual ping countdown phases, shows "Cooldown Xs"
                // When Active/Hybrid Mode is running, just shows "Discovery Mode" (disabled, no countdown)
                Expanded(
                  child: PingActionButton(
                    icon: Icons.radar,
                    label: portraitPassiveModeLabel(status, rf),
                    color: passiveStopping
                        ? Colors.orange
                        : isPassiveModeRunning
                            ? const Color(0xFF22C55E) // green-500
                            : const Color(0xFF6366F1), // indigo-500
                    enabled: !isPendingDisable &&
                        (isPassiveModeRunning ||
                            (appState.isConnected &&
                                !isTxModeRunning &&
                                !isTargetedRunning &&
                                !isAutoStarting &&
                                !isPingSending &&
                                !appState.isRepeaterAdminActive &&
                                !rxWindowActive &&
                                !cooldownActive &&
                                prefs.externalAntennaSet &&
                                isPowerSet)),
                    isActive: passiveStopping ||
                        (isPassiveModeRunning &&
                            (discoveryWindowActive ||
                                autoPingWaiting)), // Active during listening/waiting phases
                    subtitle: passiveStopping ? 'Stopping' : null,
                    subtitleColor: Colors.orange,
                    showScopesBadge: showsScopesBadge(AutoMode.passive,
                        isModeRunning: isPassiveModeRunning,
                        isScopeRequestActive: appState.isScopeRequestActive),
                    onPressed: () => _toggleRxAuto(context, appState),
                  ),
                ),
              ],
            ),

            // Status hint area - only show when there's a hint
            if (hint != null)
              Padding(
                padding: const EdgeInsets.only(top: 6, bottom: 2),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(blockingIcon, size: 14, color: blockingColor),
                    const SizedBox(width: 6),
                    Text(
                      hint.text,
                      style: TextStyle(
                        fontSize: 12,
                        color: blockingColor,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              )
            else
              const SizedBox(height: 8),

            // Targeted Ping controls
            _TargetedPingSection(
              isAnyModeRunning: isActiveModeRunning ||
                  isPassiveModeRunning ||
                  isHybridModeRunning,
            ),
          ],
        );
      },
    );
  }

  Future<void> _sendPing(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.mediumImpact();

    final success = await appState.sendPing();

    if (success) {
      debugLog('[PING] Manual ping sent successfully');
    }
  }

  Future<void> _toggleTxRxAuto(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.lightImpact();
    await appState.toggleAutoPing(AutoMode.active);
  }

  Future<void> _toggleHybridAuto(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.lightImpact();
    await appState.toggleAutoPing(AutoMode.hybrid);
  }

  Future<void> _toggleRxAuto(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.lightImpact();
    await appState.toggleAutoPing(AutoMode.passive);
  }
}

/// Icon-based action button with animated active state (portrait layout).
/// Public only so widget tests can render the real button.
@visibleForTesting
class PingActionButton extends StatefulWidget {
  final IconData icon;
  final String label;
  final Color color;
  final bool enabled;
  final bool isActive;
  final bool showCooldown;
  final VoidCallback onPressed;
  final String? subtitle; // Optional subtitle text (e.g., "Move 5m")
  final Color? subtitleColor; // Optional subtitle color
  final bool showScopesBadge; // Show "Scopes" badge while requesting

  const PingActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.color,
    required this.enabled,
    required this.onPressed,
    this.isActive = false,
    this.showCooldown = false,
    this.subtitle,
    this.subtitleColor,
    this.showScopesBadge = false,
  });

  @override
  State<PingActionButton> createState() => _PingActionButtonState();
}

class _PingActionButtonState extends State<PingActionButton> {
  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    // Use color when enabled, active (RX listening), or during cooldown
    // This prevents the button from going grey during cooldown
    final showColor = widget.enabled || widget.isActive || widget.showCooldown;
    final effectiveColor =
        showColor ? widget.color : colorScheme.onSurfaceVariant;
    final borderOpacity = widget.isActive ? 0.6 : 0.3;
    // Static active-state background opacity. This was a repeating pulse
    // animation, removed because a .repeat() AnimationController kept the GPU
    // rendering at the display refresh rate for the entire wardriving session.
    // The button still reads as "active" via color, the dot, and the text.
    final bgOpacity = widget.isActive ? 0.25 : 0.12;

    final button = Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: widget.enabled ? widget.onPressed : null,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 14),
          decoration: BoxDecoration(
            color: effectiveColor.withValues(alpha: bgOpacity),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: effectiveColor.withValues(alpha: borderOpacity),
              width: widget.isActive ? 2 : 1,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Icon with indicator dot
              SizedBox(
                height: 30,
                child: Stack(
                  alignment: Alignment.center,
                  clipBehavior: Clip.none,
                  children: [
                    // Main icon
                    Icon(
                      widget.icon,
                      size: 26,
                      color: showColor
                          ? effectiveColor
                          : colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
                    ),
                    // Active indicator dot. Suppressed whenever a subtitle is
                    // showing, for the same reason the caption below prefers
                    // one: a green running dot on an orange "Stopping 5s"
                    // button says the mode is still going.
                    if (widget.isActive && widget.subtitle == null)
                      Positioned(
                        top: 0,
                        right: -6,
                        child: Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            color: const Color(0xFF22C55E),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: colorScheme.surface,
                              width: 2,
                            ),
                          ),
                        ),
                      ),
                    // Scopes badge while asking for scopes. Read through the
                    // wrapper's label instead, so not read on its own.
                    if (widget.showScopesBadge)
                      const Positioned(
                        top: -4,
                        right: -8,
                        child: ExcludeSemantics(child: ScopesBadge()),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              // Label - always same height. The wrapper's Semantics already
              // reads it, so it is excluded here to stop it reading twice.
              ExcludeSemantics(
                child: Text(
                  widget.label,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight:
                        widget.isActive ? FontWeight.w600 : FontWeight.w500,
                    color: showColor
                        ? (widget.isActive
                            ? effectiveColor
                            : colorScheme.onSurface)
                        : colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
                  ),
                ),
              ),
              // Subtitle OR the "Active" status text - always reserve space.
              // The subtitle wins, because it is the more specific word: a
              // button that is stopping is still "active", and captioning it
              // green "Active" under an orange "Stopping 5s" read as a mode
              // that was still running. Nothing else passes a subtitle while
              // it is active (Offline Mode and Zone full both disable the
              // button), so this only changes the stop.
              SizedBox(
                height: 12,
                child: widget.subtitle != null
                    ? Text(
                        widget.subtitle!,
                        style: TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.w500,
                          color: widget.subtitleColor ?? Colors.orange.shade600,
                        ),
                      )
                    : widget.isActive
                        ? const Text(
                            'Active',
                            style: TextStyle(
                              fontSize: 9,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF22C55E),
                            ),
                          )
                        : null,
              ),
            ],
          ),
        ),
      ),
    );

    return Semantics(
      button: true,
      enabled: widget.enabled,
      label: scopesBadgeSemanticsLabel(widget.label, widget.showScopesBadge),
      child: button,
    );
  }
}

/// Targeted Ping controls - hex text field + start/stop button
class _TargetedPingSection extends StatefulWidget {
  final bool isAnyModeRunning;
  final bool compact;

  final bool shortcuts;

  const _TargetedPingSection({
    required this.isAnyModeRunning,
    this.shortcuts = false,
    this.compact = false,
  });

  @override
  State<_TargetedPingSection> createState() => _TargetedPingSectionState();
}

class _TargetedPingSectionState extends State<_TargetedPingSection> {
  final _controller = TextEditingController();
  bool _isStarting = false;

  /// The repeater the user picked from the list, kept so Manage has a full
  /// public key even when the typed ID is only its first few characters.
  Repeater? _pickedRepeater;

  @override
  void initState() {
    super.initState();
    // Restore any previously set target ID. The section is rebuilt from
    // scratch when the control panel is minimised and reopened, and the
    // first build has already run with an empty field by the time this
    // fires, so it has to ask for another one: without the setState the
    // Trace and Manage buttons stayed grey behind a filled-in ID until the
    // next timer tick.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final appState = context.read<AppStateProvider>();
      final existing = appState.targetRepeaterId;
      if (existing != null &&
          existing.isNotEmpty &&
          _controller.text != existing) {
        _controller.text = existing;
        // The picked repeater does not survive the rebuild, so Manage falls
        // back to the typed ID, which resolves when it prefixes one loaded
        // repeater.
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _showRepeaterPicker() async {
    final appState = context.read<AppStateProvider>();
    final repeater = await showRepeaterPicker(context);
    if (repeater == null || !mounted) return;

    final maxLen = appState.traceHopBytes * 2;
    final trimmed = repeater.hexId.length >= maxLen
        ? repeater.hexId.substring(0, maxLen).toUpperCase()
        : repeater.hexId.toUpperCase();
    _controller.text = trimmed;
    _pickedRepeater = repeater;
    appState.setTargetRepeaterId(trimmed);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    // Rebuild only when Trace-relevant state changes (not on GPS/noise/battery).
    context.select<AppStateProvider, _TargetedDeps>(_targetedDepsOf);
    final appState = context.read<AppStateProvider>();
    final colorScheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: appState.timerListenable,
      builder: (_, __) {
        final status = appState.sessionStatus;
        final rf = _renderFactsOf(appState);
        // A pending stop belongs to the button of the mode being stopped.
        final traceStopping = isTraceStopping(status, rf);
        final isTargetedRunning = appState.isTargetedModeRunning;
        final maxLen = appState.traceHopBytes * 2;

        // Sync controller when provider clears target (e.g. trace bytes changed)
        if (appState.targetRepeaterId == null && _controller.text.isNotEmpty) {
          _controller.clear();
        }

        // Determine if the start button should be enabled
        final prefs = appState.preferences;
        final isPowerSet = prefs.autoPowerSet ||
            prefs.powerLevelSet ||
            appState.deviceModel != null;
        final hexText = _controller.text.trim();
        final isValidHex = hexText.isNotEmpty &&
            hexText.length == maxLen &&
            RegExp(r'^[0-9a-fA-F]+$').hasMatch(hexText);
        final canStart = isValidHex &&
            !widget.isAnyModeRunning &&
            !isTargetedRunning &&
            !appState.isRepeaterAdminActive &&
            !appState.cooldownTimer.isRunning &&
            !appState.isAutoPingStarting &&
            appState.isConnected &&
            prefs.externalAntennaSet &&
            isPowerSet;

        // Which repeater Manage would open, and why it may not open now. The
        // inputs match the provider's own refusal, plus the Trace lane this
        // row owns.
        final manageTarget = resolveManageTarget(
          typedId: hexText,
          picked: _pickedRepeater,
          repeaters: appState.repeaters,
        );
        final manageBlock = manageBlockReason(
          isConnected: appState.isConnected,
          isAnyModeRunning: widget.isAnyModeRunning || isTargetedRunning,
          isPingInProgress: appState.isPingInProgress,
          isPingSending: appState.isPingSending,
          isRepeaterAdminActive: appState.isRepeaterAdminActive,
          isAutoReconnecting: appState.isAutoReconnecting,
          companionFirmwareSupported: companionSupportsRepeaterAdmin(
              appState.companionFirmwareVersionCode),
          scopeRadioBusy: appState.isScopeRadioBusy,
        );
        final manageHint = manageBlock ??
            (manageTarget == null ? kChooseFromListHint : 'Manage repeater');
        final canManage =
            manageBlock == null && manageTarget != null && !_isStarting;

        // `isTargetedRunning` stays true through a pending stop, so without
        // the guard this section kept taking taps while its own stop was
        // draining, which re-entered the disable and parked it until the 12s
        // backstop. The Active/Hybrid button has always led with this check.
        final isEnabled = (canStart || isTargetedRunning) &&
            !_isStarting &&
            !rf.isPendingDisable;
        final buttonColor = traceStopping
            ? Colors.orange
            : (isTargetedRunning || _isStarting)
                ? const Color(0xFF22C55E) // green-500 when running/starting
                : Colors.cyan;
        // `|| traceStopping` is the `showColor = enabled || isActive` idiom the
        // other three buttons use. Without it this section, which greys itself
        // while its own stop drains, could never show the stop: portrait dimmed
        // it to 50% and landscape (which renders no label at all) showed
        // nothing whatsoever.
        final effectiveColor = isEnabled || traceStopping
            ? buttonColor
            : colorScheme.onSurfaceVariant;

        // The pieces, shared by both layouts.
        final canEdit = !isTargetedRunning &&
            !(ServerConfig.isAlpha && widget.isAnyModeRunning);
        final canPick = canEdit && appState.repeaters.isNotEmpty;
        final hexField = TextField(
          controller: _controller,
          enabled: canEdit,
          textAlign: ServerConfig.isAlpha ? TextAlign.center : TextAlign.start,
          maxLength: maxLen,
          textCapitalization: TextCapitalization.characters,
          style: TextStyle(
            fontSize: 14,
            fontFamily: ServerConfig.isAlpha ? null : 'monospace',
            fontWeight: ServerConfig.isAlpha ? FontWeight.w700 : null,
            color: isTargetedRunning
                ? colorScheme.onSurfaceVariant
                : colorScheme.onSurface,
          ),
          decoration: InputDecoration(
            hintText: ServerConfig.isAlpha ? 'Select' :
                'e.g. ${maxLen == 2 ? '4E' : maxLen == 4 ? '4E7A' : maxLen == 8 ? '4E7A3B00' : '4E7A3B'}',
            hintStyle: TextStyle(
              fontSize: 12,
              color: colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
            ),
            counterText: '',
            isDense: true,
            contentPadding: ServerConfig.isAlpha ? EdgeInsets.zero :
                const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            border: widget.compact
                ? OutlineInputBorder(borderRadius: BorderRadius.circular(8))
                : InputBorder.none,
          ),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[0-9a-fA-F]')),
            _UpperCaseTextFormatter(),
          ],
          onChanged: (value) {
            appState.setTargetRepeaterId(value.trim().toUpperCase());
            // The picked repeater stops being the selection as soon as
            // the typed text no longer prefixes its key.
            final typed = value.trim().toUpperCase();
            if (_pickedRepeater != null &&
                !_pickedRepeater!.hexId.toUpperCase().startsWith(typed)) {
              _pickedRepeater = null;
            }
            setState(() {});
          },
        );
        final listButton = SizedBox(
          width: 32,
          height: 32,
          child: IconButton(
            icon: Icon(
              Icons.list,
              size: 18,
              color: canPick
                  ? (widget.compact ? effectiveColor : colorScheme.onSurface)
                  : colorScheme.onSurfaceVariant.withValues(alpha: 0.3),
            ),
            onPressed: canPick ? _showRepeaterPicker : null,
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            tooltip: 'Choose repeater',
          ),
        );
        Future<void> toggleTrace() async {
          HapticFeedback.lightImpact();
          if (!isTargetedRunning) {
            setState(() => _isStarting = true);
            appState.setTargetRepeaterId(_controller.text.trim().toUpperCase());
          }
          await appState.toggleAutoPing(AutoMode.targeted);
          if (mounted) setState(() => _isStarting = false);
        }

        if (ServerConfig.isAlpha) {
          final colors = _DriveColors(context);
          final trace = isTargetedRunning && !traceStopping
              ? 'Stop Trace'
              : widget.shortcuts && !_isStarting
                  ? 'Trace'
                  : traceSectionLabel(status, rf, isStarting: _isStarting);
          return Row(children: [
            if (!widget.shortcuts) ...[
              Expanded(flex: 10, child: Container(
                height: 46,
                decoration: BoxDecoration(
                  color: colors.neutral,
                  border: Border.all(color: colors.outline),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: LayoutBuilder(builder: (context, size) {
                  final narrow = size.maxWidth < 90;
                  Widget picker(IconData icon) => IconButton(
                    tooltip: 'Choose repeater',
                    style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        minimumSize: Size.zero, fixedSize: Size(narrow ? 24 : 29, 44)),
                    padding: EdgeInsets.zero,
                    icon: Icon(icon, size: 18),
                    onPressed: canPick ? _showRepeaterPicker : null,
                  );
                  return Row(children: [
                    if (!narrow) picker(Icons.list),
                    Expanded(child: hexField),
                    picker(Icons.expand_more),
                  ]);
                }),
              )),
              const SizedBox(width: 7),
            ],
            Expanded(flex: widget.shortcuts ? 9 : 11, child: _toolButton(
              colors, isTargetedRunning ? Icons.stop_circle : Icons.route, trace,
              isEnabled ? toggleTrace : null,
              accent: isTargetedRunning ? colors.green : colors.cyan,
            )),
            const SizedBox(width: 7),
            Expanded(flex: 9, child: Tooltip(
              message: manageHint,
              child: _toolButton(
                colors, Icons.admin_panel_settings_outlined, 'Admin',
                canManage ? () => showRepeaterAdminSheet(context,
                    RepeaterTarget.fromRepeater(manageTarget)) : null,
              ),
            )),
          ]);
        }

        BoxDecoration tinted(Color color, {required bool lit}) => BoxDecoration(
              color: color.withValues(alpha: lit ? 0.15 : 0.08),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: color.withValues(alpha: lit ? 0.5 : 0.25),
                width: lit ? 1.5 : 1,
              ),
            );

        if (widget.compact) {
          // Landscape: one tinted box, icon, field and list button, as before.
          return Container(
            decoration: tinted(effectiveColor, lit: isTargetedRunning),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    onTap: isEnabled ? toggleTrace : null,
                    behavior: HitTestBehavior.opaque,
                    child: Row(children: [
                      Icon(Icons.route, size: 18, color: effectiveColor),
                    ]),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(width: 80, child: hexField),
                const SizedBox(width: 6),
                listButton,
              ],
            ),
          );
        }

        // Portrait: three separate pieces. The repeater input (list button
        // and hex field) is one neutral group, then the Trace button in its
        // own tinted box, then Manage in its own.
        final manageColor =
            canManage ? Colors.cyan : colorScheme.onSurfaceVariant;
        return Row(
          children: [
            Expanded(
              flex: 5,
              child: Container(
                height: 44,
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                      color: colorScheme.outline.withValues(alpha: 0.5)),
                ),
                padding: const EdgeInsets.only(left: 4, right: 8),
                child: Row(
                  children: [
                    listButton,
                    const SizedBox(width: 2),
                    Expanded(child: hexField),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              flex: 4,
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: isEnabled ? toggleTrace : null,
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    height: 44,
                    decoration: tinted(effectiveColor, lit: isTargetedRunning),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.route, size: 18, color: effectiveColor),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            traceSectionLabel(status, rf,
                                isStarting: _isStarting),
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: isTargetedRunning
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              // Same `|| traceStopping` as effectiveColor
                              // above: the icon, border and fill went orange
                              // for the stop while the words stayed grey.
                              color: isEnabled || traceStopping
                                  ? colorScheme.onSurface
                                  : colorScheme.onSurfaceVariant
                                      .withValues(alpha: 0.5),
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            // Manage repeater button (repeater administrators)
            Tooltip(
              message: manageHint,
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: canManage
                      ? () {
                          HapticFeedback.lightImpact();
                          showRepeaterAdminSheet(context,
                              RepeaterTarget.fromRepeater(manageTarget));
                        }
                      : null,
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    width: 44,
                    height: 44,
                    decoration: tinted(manageColor, lit: false),
                    alignment: Alignment.center,
                    child: Icon(
                      Icons.admin_panel_settings_outlined,
                      size: 20,
                      color: canManage
                          ? manageColor
                          : colorScheme.onSurfaceVariant.withValues(alpha: 0.3),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Text formatter that converts input to uppercase
class _UpperCaseTextFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    return TextEditingValue(
      text: newValue.text.toUpperCase(),
      selection: newValue.selection,
    );
  }
}

/// Compact ping controls for minimized panel view
/// Shows 3 small horizontal pill buttons in a row
/// Active button expands to show context (e.g., "Listening 5s")
class CompactPingControls extends StatefulWidget {
  const CompactPingControls({super.key});

  @override
  State<CompactPingControls> createState() => _CompactPingControlsState();
}

/// Tracks which button should stay expanded during cooldown
enum _LastActiveButton { none, sendPing, activeMode, passiveMode, targeted }

class _CompactPingControlsState extends State<CompactPingControls> {
  // Static so it persists across widget rebuilds (e.g., expand/minimize panel)
  static _LastActiveButton _lastActiveButton = _LastActiveButton.none;

  @override
  Widget build(BuildContext context) {
    if (ServerConfig.isAlpha) return const WardrivingPanel(compact: true);
    // Rebuild only when control-relevant state changes (not on GPS/noise/battery).
    context.select<AppStateProvider, _ControlsDeps>(_controlsDepsOf);
    final appState = context.read<AppStateProvider>();
    return ListenableBuilder(
      listenable: appState.timerListenable,
      builder: (_, __) {
        if (appState.sessionStatus.activity == SessionActivity.listeningOnly) {
          return listeningControls(appState);
        }
        final status = appState.sessionStatus;
        final rf = _renderFactsOf(appState);
        // Which button owns a pending stop. Read from the shared table so the
        // colour, the caption and the word can never point at different
        // buttons: stopping Discovery lights up Discovery, not Active/Hybrid.
        final txStopping = isTxStopping(status, rf);
        final passiveStopping = isPassiveStopping(status, rf);
        final traceStopping = isTraceStopping(status, rf);
        final manualValidation = appState
            .manualPingValidation; // Manual ping validation (no distance check)
        final autoValidation = appState.autoModeValidation;
        final canPingManual =
            manualValidation == PingValidation.valid; // For Send Ping button
        final canStartAuto = autoValidation == PingValidation.valid;
        final isActiveModeRunning =
            appState.autoPingEnabled && appState.autoMode == AutoMode.active;
        final isPassiveModeRunning =
            appState.autoPingEnabled && appState.autoMode == AutoMode.passive;
        final isHybridModeRunning =
            appState.autoPingEnabled && appState.autoMode == AutoMode.hybrid;
        final isTxModeRunning = isActiveModeRunning || isHybridModeRunning;
        final isTargetedRunning = appState.isTargetedModeRunning;
        final hybridEnabled = appState.preferences.hybridModeEnabled;
        final isPendingDisable = appState.isPendingDisable;
        final isAutoStarting = appState.isAutoPingStarting;
        final cooldownActive = appState.cooldownTimer.isRunning;
        final manualCooldownActive = appState.manualPingCooldownTimer
            .isRunning; // Manual ping cooldown (15 seconds)
        final rxWindowActive = appState.rxWindowTimer.isRunning;
        final isPingSending = appState.isPingSending;
        final autoPingWaiting = appState.autoPingTimer.isRunning;
        final discoveryWindowActive = appState.discoveryWindowTimer.isRunning;

        // TX is blocked when offline mode is active and connected
        final txBlockedByOffline = appState.offlineMode && appState.isConnected;

        // Hide flood actions while the radio or regional policy prevents TX.
        final txNotAllowed = appState.isConnected && !appState.txAllowed;

        final prefs = appState.preferences;
        final isPowerSet = prefs.autoPowerSet ||
            prefs.powerLevelSet ||
            appState.deviceModel != null;

        // Determine which button is currently active (not during cooldown)
        final sendPingCurrentlyActive =
            (isPingSending || rxWindowActive || manualCooldownActive) &&
                !isTxModeRunning;
        final activeModeCurrentlyActive = txStopping || isTxModeRunning;
        final passiveModeCurrentlyActive = passiveStopping ||
            (isPassiveModeRunning &&
                (discoveryWindowActive || autoPingWaiting));

        // Track the last active button for cooldown
        if (sendPingCurrentlyActive) {
          _lastActiveButton = _LastActiveButton.sendPing;
        } else if (activeModeCurrentlyActive) {
          _lastActiveButton = _LastActiveButton.activeMode;
        } else if (passiveModeCurrentlyActive) {
          _lastActiveButton = _LastActiveButton.passiveMode;
        } else if (traceStopping || isTargetedRunning) {
          _lastActiveButton = _LastActiveButton.targeted;
        }
        // Reset when no cooldown and no activity
        if (!cooldownActive &&
            !manualCooldownActive &&
            !sendPingCurrentlyActive &&
            !activeModeCurrentlyActive &&
            !passiveModeCurrentlyActive &&
            !traceStopping &&
            !isTargetedRunning) {
          _lastActiveButton = _LastActiveButton.none;
        }

        // Determine which button should be expanded
        // During cooldown, the last active button stays expanded
        final sendPingExpanded = sendPingCurrentlyActive ||
            (manualCooldownActive &&
                _lastActiveButton == _LastActiveButton.sendPing) ||
            (cooldownActive && _lastActiveButton == _LastActiveButton.sendPing);
        final activeModeExpanded = activeModeCurrentlyActive ||
            (cooldownActive &&
                _lastActiveButton == _LastActiveButton.activeMode);
        final passiveModeExpanded = passiveModeCurrentlyActive ||
            (cooldownActive &&
                _lastActiveButton == _LastActiveButton.passiveMode);

        // Determine which buttons are colored (enabled or active)
        final sendPingEnabled = canPingManual &&
            // Grey Send Ping while an auto mode is starting so the single-ping icon
            // doesn't show until the first auto ping fires (matches active/passive
            // gating) (#389)
            !isAutoStarting &&
            !isTxModeRunning &&
            !isTargetedRunning &&
            !cooldownActive &&
            !manualCooldownActive &&
            !txBlockedByOffline &&
            !txNotAllowed &&
            !rxWindowActive &&
            !isPingSending &&
            !appState.isRepeaterAdminActive &&
            !discoveryWindowActive &&
            !isPendingDisable;
        final sendPingActive = (isPingSending || rxWindowActive) &&
            !isTxModeRunning &&
            !cooldownActive &&
            !manualCooldownActive;
        final sendPingShowColor = sendPingEnabled || sendPingActive;

        final activeModeEnabled = !isPendingDisable &&
            !isTargetedRunning &&
            !isAutoStarting &&
            ((isTxModeRunning ||
                    (canStartAuto &&
                        !isPassiveModeRunning &&
                        !cooldownActive &&
                        !isPingSending &&
                        !appState.isRepeaterAdminActive &&
                        !rxWindowActive)) &&
                !txBlockedByOffline &&
                !txNotAllowed);
        final activeModeActive = txStopping || isTxModeRunning;
        final activeModeShowColor = activeModeEnabled || activeModeActive;

        final passiveModeEnabled = !isPendingDisable &&
            (isPassiveModeRunning ||
                (appState.isConnected &&
                    !isTxModeRunning &&
                    !isTargetedRunning &&
                    !isAutoStarting &&
                    !isPingSending &&
                    !appState.isRepeaterAdminActive &&
                    !rxWindowActive &&
                    !cooldownActive &&
                    prefs.externalAntennaSet &&
                    isPowerSet));
        final passiveModeActive = passiveStopping ||
            (isPassiveModeRunning &&
                (discoveryWindowActive || autoPingWaiting));
        final passiveModeShowColor = passiveModeEnabled || passiveModeActive;

        // Trace Mode (only relevant when a repeater ID has been entered)
        final hasTargetRepeaterId = appState.targetRepeaterId != null &&
            appState.targetRepeaterId!.isNotEmpty;
        final showFlood = _showFloodActions(appState);
        final discoveryAlone = !showFlood && !hasTargetRepeaterId;
        final targetedCurrentlyActive = traceStopping || isTargetedRunning;
        final traceModeExpanded = targetedCurrentlyActive ||
            (cooldownActive && _lastActiveButton == _LastActiveButton.targeted);
        final traceModeEnabled = hasTargetRepeaterId &&
            !isTxModeRunning &&
            !isPassiveModeRunning &&
            !isPendingDisable &&
            !isAutoStarting &&
            !isPingSending &&
            !appState.isRepeaterAdminActive &&
            !rxWindowActive &&
            !cooldownActive &&
            !manualCooldownActive &&
            appState.isConnected &&
            prefs.externalAntennaSet &&
            isPowerSet;
        final traceModeActive = traceStopping || isTargetedRunning;
        final traceModeShowColor = traceModeEnabled || traceModeActive;

        // Check if any button is actively expanded (showing label)
        final anyExpanded = sendPingExpanded ||
            activeModeExpanded ||
            passiveModeExpanded ||
            traceModeExpanded;
        // Check if all buttons are disabled (no color) - used to split space equally in initial state
        final allDisabled = !sendPingShowColor &&
            !activeModeShowColor &&
            !passiveModeShowColor &&
            (!hasTargetRepeaterId || !traceModeShowColor);

        // Build the buttons
        final sendPingButton = CompactPingActionButton(
          icon: Icons.cell_tower,
          label:
              compactSendPingLabel(status, rf, showFullText: sendPingExpanded),
          color: const Color(0xFF0EA5E9), // sky-500
          enabled: sendPingEnabled,
          isActive: sendPingActive,
          isExpanded: sendPingExpanded,
          progress: rxWindowActive && !isTxModeRunning
              ? appState.rxWindowTimer.progress
              : manualCooldownActive &&
                      _lastActiveButton == _LastActiveButton.sendPing
                  ? appState.manualPingCooldownTimer.progress
                  : cooldownActive &&
                          _lastActiveButton == _LastActiveButton.sendPing
                      ? appState.cooldownTimer.progress
                      : null,
          onPressed: () => _sendPing(context, appState),
        );

        final activeModeButton = CompactPingActionButton(
          icon: hybridEnabled ? Icons.compare_arrows : Icons.sensors,
          label: compactActiveModeLabel(status, rf,
              showFullText: activeModeExpanded,
              isExpandedDuringCooldown: activeModeExpanded && cooldownActive),
          color: txStopping
              ? Colors.orange
              : isTxModeRunning
                  ? const Color(0xFF22C55E) // green-500
                  : const Color(0xFF6366F1), // indigo-500
          enabled: activeModeEnabled,
          isActive: activeModeActive,
          isExpanded: activeModeExpanded,
          progress: (rxWindowActive || discoveryWindowActive) && isTxModeRunning
              ? (discoveryWindowActive
                  ? appState.discoveryWindowTimer.progress
                  : appState.rxWindowTimer.progress)
              : autoPingWaiting && isTxModeRunning
                  ? appState.autoPingTimer.progress
                  : cooldownActive &&
                          _lastActiveButton == _LastActiveButton.activeMode
                      ? appState.cooldownTimer.progress
                      : null,
          showScopesBadge: showsScopesBadge(AutoMode.hybrid,
              isModeRunning: isHybridModeRunning,
              isScopeRequestActive: appState.isScopeRequestActive),
          onPressed: () => hybridEnabled
              ? _toggleHybridAuto(context, appState)
              : _toggleTxRxAuto(context, appState),
        );

        final passiveModeButton = CompactPingActionButton(
          icon: Icons.radar,
          label: discoveryAlone
              ? portraitPassiveModeLabel(status, rf)
              : compactPassiveModeLabel(status, rf,
                  showFullText: passiveModeExpanded,
                  isExpandedDuringCooldown:
                      passiveModeExpanded && cooldownActive),
          color: passiveStopping
              ? Colors.orange
              : isPassiveModeRunning
                  ? const Color(0xFF22C55E) // green-500
                  : const Color(0xFF6366F1), // indigo-500
          enabled: passiveModeEnabled,
          isActive: passiveModeActive,
          isExpanded: discoveryAlone || passiveModeExpanded,
          // While its own stop drains, the bar follows the window the label
          // counts, not the interval timer that is still running underneath.
          progress: passiveStopping
              ? (discoveryWindowActive
                  ? appState.discoveryWindowTimer.progress
                  : rxWindowActive
                      ? appState.rxWindowTimer.progress
                      : null)
              : discoveryWindowActive && isPassiveModeRunning
                  ? appState.discoveryWindowTimer.progress
                  : autoPingWaiting && isPassiveModeRunning
                      ? appState.autoPingTimer.progress
                      : cooldownActive &&
                              _lastActiveButton == _LastActiveButton.passiveMode
                          ? appState.cooldownTimer.progress
                          : null,
          showScopesBadge: showsScopesBadge(AutoMode.passive,
              isModeRunning: isPassiveModeRunning,
              isScopeRequestActive: appState.isScopeRequestActive),
          onPressed: () => _toggleRxAuto(context, appState),
        );

        // Build trace mode button (only used when hasTargetRepeaterId)
        final traceModeButton = CompactPingActionButton(
          icon: Icons.route,
          label: compactTraceModeLabel(status, rf,
              showFullText: traceModeExpanded,
              isExpandedDuringCooldown: traceModeExpanded && cooldownActive),
          color: traceStopping
              ? Colors.orange
              : isTargetedRunning
                  ? const Color(0xFF22C55E) // green-500
                  : const Color(0xFF06B6D4), // cyan-500
          enabled: !isPendingDisable && (traceModeEnabled || isTargetedRunning),
          isActive: traceModeActive,
          isExpanded: traceModeExpanded,
          progress: discoveryWindowActive && isTargetedRunning
              ? appState.discoveryWindowTimer.progress
              : autoPingWaiting && isTargetedRunning
                  ? appState.autoPingTimer.progress
                  : cooldownActive &&
                          _lastActiveButton == _LastActiveButton.targeted
                      ? appState.cooldownTimer.progress
                      : null,
          onPressed: () {
            HapticFeedback.lightImpact();
            appState.toggleAutoPing(AutoMode.targeted);
          },
        );

        // Layout logic:
        // - If button is expanded (including during cooldown): stays big
        // - If no button is expanded: all colored buttons share space equally
        // - Grey non-expanded buttons are icon-only
        return Row(
          children: [
            if (showFlood) ...[
              // Send Ping - expanded buttons stay big even when grey (cooldown)
              if (sendPingExpanded)
                Expanded(child: sendPingButton)
              else if (!anyExpanded && (sendPingShowColor || allDisabled))
                Expanded(child: sendPingButton)
              else
                sendPingButton,
              const SizedBox(width: 6),

              // Active Mode
              if (activeModeExpanded)
                Expanded(child: activeModeButton)
              else if (!anyExpanded && (activeModeShowColor || allDisabled))
                Expanded(child: activeModeButton)
              else
                activeModeButton,
              const SizedBox(width: 6),
            ],

            // Discovery Mode
            if (discoveryAlone || passiveModeExpanded)
              Expanded(child: passiveModeButton)
            else if (!anyExpanded && (passiveModeShowColor || allDisabled))
              Expanded(child: passiveModeButton)
            else
              passiveModeButton,

            // Trace Mode (only shown when a repeater ID has been entered)
            if (hasTargetRepeaterId) ...[
              const SizedBox(width: 6),
              if (traceModeExpanded)
                Expanded(child: traceModeButton)
              else if (!anyExpanded && (traceModeShowColor || allDisabled))
                Expanded(child: traceModeButton)
              else
                traceModeButton,
            ],
          ],
        );
      },
    );
  }

  Future<void> _sendPing(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.mediumImpact();

    final success = await appState.sendPing();

    if (success) {
      debugLog('[PING] Compact ping sent successfully');
    }
  }

  Future<void> _toggleTxRxAuto(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.lightImpact();
    await appState.toggleAutoPing(AutoMode.active);
  }

  Future<void> _toggleHybridAuto(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.lightImpact();
    await appState.toggleAutoPing(AutoMode.hybrid);
  }

  Future<void> _toggleRxAuto(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.lightImpact();
    await appState.toggleAutoPing(AutoMode.passive);
  }
}

/// Ping controls optimized for landscape side panel
/// Vertical stack of compact buttons
class LandscapePingControls extends StatelessWidget {
  final VoidCallback? onShowHelp;

  const LandscapePingControls({super.key, this.onShowHelp});

  @override
  Widget build(BuildContext context) {
    if (ServerConfig.isAlpha) return const WardrivingPanel(landscape: true);
    // Rebuild only when control-relevant state changes (not on GPS/noise/battery).
    context.select<AppStateProvider, _ControlsDeps>(_controlsDepsOf);
    final appState = context.read<AppStateProvider>();
    return ListenableBuilder(
      listenable: appState.timerListenable,
      builder: (_, __) {
        if (appState.sessionStatus.activity == SessionActivity.listeningOnly) {
          return listeningControls(appState);
        }
        final status = appState.sessionStatus;
        final rf = _renderFactsOf(appState);
        // Which button owns a pending stop. Read from the shared table so the
        // colour, the caption and the word can never point at different
        // buttons: stopping Discovery lights up Discovery, not Active/Hybrid.
        final txStopping = isTxStopping(status, rf);
        final passiveStopping = isPassiveStopping(status, rf);
        final manualValidation = appState
            .manualPingValidation; // Manual ping validation (no distance check)
        final autoValidation = appState.autoModeValidation;
        final canPingManual =
            manualValidation == PingValidation.valid; // For Send Ping button
        final canStartAuto = autoValidation == PingValidation.valid;
        final isActiveModeRunning =
            appState.autoPingEnabled && appState.autoMode == AutoMode.active;
        final isPassiveModeRunning =
            appState.autoPingEnabled && appState.autoMode == AutoMode.passive;
        final isHybridModeRunning =
            appState.autoPingEnabled && appState.autoMode == AutoMode.hybrid;
        final isTxModeRunning = isActiveModeRunning || isHybridModeRunning;
        final isTargetedRunning = appState.isTargetedModeRunning;
        final hybridEnabled = appState.preferences.hybridModeEnabled;
        final isPendingDisable = appState.isPendingDisable;
        final isAutoStarting = appState.isAutoPingStarting;
        final cooldownActive = appState.cooldownTimer.isRunning;
        final manualCooldownActive = appState.manualPingCooldownTimer
            .isRunning; // Manual ping cooldown (15 seconds)
        final rxWindowActive = appState.rxWindowTimer.isRunning;
        final isPingSending = appState.isPingSending;
        final autoPingWaiting = appState.autoPingTimer.isRunning;
        final discoveryWindowActive = appState.discoveryWindowTimer.isRunning;

        // TX is blocked when offline mode is active and connected
        final txBlockedByOffline = appState.offlineMode && appState.isConnected;

        // Hide flood actions while the radio or regional policy prevents TX.
        final txNotAllowed = appState.isConnected && !appState.txAllowed;

        final prefs = appState.preferences;
        final isPowerSet = prefs.autoPowerSet ||
            prefs.powerLevelSet ||
            appState.deviceModel != null;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Antenna selector (compact)
            _LandscapeAntennaSelector(
              externalAntenna: prefs.externalAntenna,
              externalAntennaSet: prefs.externalAntennaSet,
              onChanged: (value) => appState.updatePreferences(
                prefs.copyWith(
                    externalAntenna: value, externalAntennaSet: true),
              ),
            ),
            const SizedBox(height: 10),

            // Action buttons row (icon-only)
            Row(
              children: [
                if (_showFloodActions(appState)) ...[
                  // TX Ping button
                  Expanded(
                    child: LandscapePingIconButton(
                      icon: Icons.cell_tower,
                      tooltip: txNotAllowed
                          ? 'Flood unavailable (zone full)'
                          : 'Send Ping',
                      color: const Color(0xFF0EA5E9), // sky-500
                      enabled: canPingManual &&
                          // Grey Send Ping while an auto mode is starting so the
                          // single-ping icon doesn't show until the first auto ping
                          // fires (matches active/passive gating) (#389)
                          !isAutoStarting &&
                          !isTxModeRunning &&
                          !isTargetedRunning &&
                          !cooldownActive &&
                          !manualCooldownActive &&
                          !txBlockedByOffline &&
                          !txNotAllowed &&
                          !rxWindowActive &&
                          !isPingSending &&
                          !appState.isRepeaterAdminActive &&
                          !discoveryWindowActive &&
                          !isPendingDisable,
                      isActive:
                          (isPingSending || rxWindowActive) && !isTxModeRunning,
                      countdown: landscapeSendPingCountdown(status, rf),
                      onPressed: () => _sendPing(context, appState),
                    ),
                  ),
                  const SizedBox(width: 8),

                  // Active/Hybrid Mode button
                  Expanded(
                    child: LandscapePingIconButton(
                      icon:
                          hybridEnabled ? Icons.compare_arrows : Icons.sensors,
                      tooltip: txNotAllowed
                          ? 'Flood unavailable (zone full)'
                          : (hybridEnabled ? 'Hybrid Mode' : 'Active Mode'),
                      color: txStopping
                          ? Colors.orange
                          : isTxModeRunning
                              ? const Color(0xFF22C55E) // green-500
                              : const Color(0xFF6366F1), // indigo-500
                      enabled: !isPendingDisable &&
                          !isTargetedRunning &&
                          !isAutoStarting &&
                          ((isTxModeRunning ||
                                  (canStartAuto &&
                                      !isPassiveModeRunning &&
                                      !cooldownActive &&
                                      !isPingSending &&
                                      !appState.isRepeaterAdminActive &&
                                      !rxWindowActive)) &&
                              !txBlockedByOffline &&
                              !txNotAllowed),
                      isActive: txStopping || isTxModeRunning,
                      stopping: txStopping,
                      countdown: landscapeActiveModeCountdown(status, rf),
                      showScopesBadge: showsScopesBadge(AutoMode.hybrid,
                          isModeRunning: isHybridModeRunning,
                          isScopeRequestActive: appState.isScopeRequestActive),
                      onPressed: () => hybridEnabled
                          ? _toggleHybridAuto(context, appState)
                          : _toggleTxRxAuto(context, appState),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],

                // Discovery Mode button
                Expanded(
                  child: LandscapePingIconButton(
                    icon: Icons.radar,
                    tooltip: 'Discovery Mode',
                    color: passiveStopping
                        ? Colors.orange
                        : isPassiveModeRunning
                            ? const Color(0xFF22C55E) // green-500
                            : const Color(0xFF6366F1), // indigo-500
                    enabled: !isPendingDisable &&
                        (isPassiveModeRunning ||
                            (appState.isConnected &&
                                !isTxModeRunning &&
                                !isTargetedRunning &&
                                !isAutoStarting &&
                                !isPingSending &&
                                !appState.isRepeaterAdminActive &&
                                !rxWindowActive &&
                                !cooldownActive &&
                                prefs.externalAntennaSet &&
                                isPowerSet)),
                    isActive: passiveStopping ||
                        (isPassiveModeRunning &&
                            (discoveryWindowActive || autoPingWaiting)),
                    stopping: passiveStopping,
                    countdown: landscapePassiveModeCountdown(status, rf),
                    showScopesBadge: showsScopesBadge(AutoMode.passive,
                        isModeRunning: isPassiveModeRunning,
                        isScopeRequestActive: appState.isScopeRequestActive),
                    onPressed: () => _toggleRxAuto(context, appState),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),

            // Targeted Ping controls (Trace Mode)
            _TargetedPingSection(
              isAnyModeRunning: isActiveModeRunning ||
                  isPassiveModeRunning ||
                  isHybridModeRunning,
              compact: true,
            ),
          ],
        );
      },
    );
  }

  Future<void> _sendPing(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.mediumImpact();
    await appState.sendPing();
  }

  Future<void> _toggleTxRxAuto(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.lightImpact();
    await appState.toggleAutoPing(AutoMode.active);
  }

  Future<void> _toggleHybridAuto(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.lightImpact();
    await appState.toggleAutoPing(AutoMode.hybrid);
  }

  Future<void> _toggleRxAuto(
      BuildContext context, AppStateProvider appState) async {
    HapticFeedback.lightImpact();
    await appState.toggleAutoPing(AutoMode.passive);
  }
}

/// Compact antenna selector for landscape panel
class _LandscapeAntennaSelector extends StatelessWidget {
  final bool externalAntenna;
  final bool externalAntennaSet;
  final ValueChanged<bool> onChanged;

  const _LandscapeAntennaSelector({
    required this.externalAntenna,
    required this.externalAntennaSet,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    const notSetColor = Colors.orange;
    final colorScheme = Theme.of(context).colorScheme;
    final setColor = colorScheme.onSurfaceVariant;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Label row
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 4),
          child: Row(
            children: [
              Icon(
                Icons.settings_input_antenna,
                size: 12,
                color: externalAntennaSet ? setColor : notSetColor,
              ),
              const SizedBox(width: 4),
              Text(
                'Antenna',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w500,
                  color: externalAntennaSet
                      ? colorScheme.onSurfaceVariant
                      : notSetColor,
                ),
              ),
              if (!externalAntennaSet) ...[
                const SizedBox(width: 4),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                  decoration: BoxDecoration(
                    color: notSetColor.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: const Text(
                    'Required',
                    style: TextStyle(
                        fontSize: 8,
                        fontWeight: FontWeight.w600,
                        color: notSetColor),
                  ),
                ),
              ],
            ],
          ),
        ),
        // Toggle buttons
        Container(
          height: 32,
          decoration: BoxDecoration(
            color: colorScheme.onSurface.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(8),
            border:
                Border.all(color: colorScheme.outline.withValues(alpha: 0.2)),
          ),
          child: Row(
            children: [
              // Internal option
              Expanded(
                child: GestureDetector(
                  onTap: () => onChanged(false),
                  behavior: HitTestBehavior.opaque,
                  child: Container(
                    decoration: BoxDecoration(
                      color: (!externalAntenna && externalAntennaSet)
                          ? Colors.orange.withValues(alpha: 0.25)
                          : Colors.transparent,
                      borderRadius: const BorderRadius.horizontal(
                          left: Radius.circular(7)),
                    ),
                    alignment: Alignment.center,
                    // The quick guide's icon for this choice; scales down
                    // rather than overflow the narrow landscape panel.
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.directions_car,
                            size: 13,
                            color: (!externalAntenna && externalAntennaSet)
                                ? Colors.orange
                                : colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            'Internal',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight:
                                  (!externalAntenna && externalAntennaSet)
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                              color: (!externalAntenna && externalAntennaSet)
                                  ? Colors.orange
                                  : colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              // Divider
              Container(
                  width: 1,
                  height: 18,
                  color: colorScheme.outline.withValues(alpha: 0.3)),
              // External option
              Expanded(
                child: GestureDetector(
                  onTap: () => onChanged(true),
                  behavior: HitTestBehavior.opaque,
                  child: Container(
                    decoration: BoxDecoration(
                      color: (externalAntenna && externalAntennaSet)
                          ? Colors.orange.withValues(alpha: 0.25)
                          : Colors.transparent,
                      borderRadius: const BorderRadius.horizontal(
                          right: Radius.circular(7)),
                    ),
                    alignment: Alignment.center,
                    // The quick guide's icon for this choice; scales down
                    // rather than overflow the narrow landscape panel.
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.cell_tower,
                            size: 13,
                            color: (externalAntenna && externalAntennaSet)
                                ? Colors.orange
                                : colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            'External',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight:
                                  (externalAntenna && externalAntennaSet)
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                              color: (externalAntenna && externalAntennaSet)
                                  ? Colors.orange
                                  : colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Icon-only action button for landscape panel.
/// Public only so widget tests can render the real button.
@visibleForTesting
class LandscapePingIconButton extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final Color color;
  final bool enabled;
  final bool isActive;
  final int? countdown; // Optional countdown number to display
  // A stop is draining on this button. Portrait suppresses the running dot
  // whenever a subtitle ("Stopping") is showing; this widget has no subtitle,
  // so the caller says so directly.
  final bool stopping;
  final VoidCallback onPressed;
  final bool showScopesBadge; // Show "Scopes" badge while requesting

  const LandscapePingIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.color,
    required this.enabled,
    required this.onPressed,
    this.isActive = false,
    this.countdown,
    this.stopping = false,
    this.showScopesBadge = false,
  });

  @override
  State<LandscapePingIconButton> createState() =>
      _LandscapePingIconButtonState();
}

class _LandscapePingIconButtonState extends State<LandscapePingIconButton> {
  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    // Keep the button's color (not grey) whenever the countdown badge is shown,
    // mirroring portrait's `PingActionButton` showCooldown handling. Otherwise the
    // badge renders white text on grey (onSurfaceVariant) during cooldown.
    final showColor =
        widget.enabled || widget.isActive || widget.countdown != null;
    final effectiveColor =
        showColor ? widget.color : colorScheme.onSurfaceVariant;
    // Static active-state opacity (continuous pulse animation removed — see
    // PingActionButton; it kept the GPU rendering all session).
    final bgOpacity = widget.isActive ? 0.25 : 0.10;

    final button = Tooltip(
      message: widget.tooltip,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: widget.enabled ? widget.onPressed : null,
          borderRadius: BorderRadius.circular(12),
          child: Container(
            height: 48,
            decoration: BoxDecoration(
              color: effectiveColor.withValues(alpha: bgOpacity),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: effectiveColor.withValues(
                    alpha: widget.isActive ? 0.5 : 0.25),
                width: widget.isActive ? 1.5 : 1,
              ),
            ),
            child: Stack(
              alignment: Alignment.center,
              clipBehavior: Clip.none,
              children: [
                // Main icon
                Icon(
                  widget.icon,
                  size: 24,
                  color: showColor
                      ? effectiveColor
                      : colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
                ),
                // Countdown badge (bottom right)
                if (widget.countdown != null)
                  Positioned(
                    bottom: 4,
                    right: 4,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 4, vertical: 1),
                      decoration: BoxDecoration(
                        color: effectiveColor,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '${widget.countdown}',
                        style: const TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                // Active indicator dot (top right). Hidden during a stop for
                // the same reason portrait hides it: a green running dot on an
                // orange Stopping button says the mode is still going, and
                // with no countdown running (a stop parked during the GPS
                // fetch) nothing else would suppress it.
                if (widget.isActive &&
                    widget.countdown == null &&
                    !widget.stopping)
                  Positioned(
                    top: 4,
                    right: 4,
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: const Color(0xFF22C55E),
                        shape: BoxShape.circle,
                        border:
                            Border.all(color: colorScheme.surface, width: 1.5),
                      ),
                    ),
                  ),
                // Scopes badge while asking for scopes. Top-left, since the
                // active dot and countdown already own the right-hand
                // corners on this narrow icon-only button.
                if (widget.showScopesBadge)
                  const Positioned(
                    top: -4,
                    left: -4,
                    child: ScopesBadge(),
                  ),
              ],
            ),
          ),
        ),
      ),
    );

    return Semantics(
      label: scopesBadgeSemanticsLabel(widget.tooltip, widget.showScopesBadge),
      child: button,
    );
  }
}

/// Compact toggle button for landscape panel
/// Compact action button for minimized panel - horizontal pill layout
/// Supports expanding to show label when active.
/// Public only so widget tests can render the real button.
@visibleForTesting
class CompactPingActionButton extends StatefulWidget {
  final IconData icon;
  final String? label; // Label text (shown when expanded)
  final Color color;
  final bool enabled;
  final bool isActive;
  final bool isExpanded; // When true, show icon + label with wider width
  final VoidCallback onPressed;
  final double?
      progress; // 0.0 to 1.0 for progress bar fill, null = no progress bar
  final bool showScopesBadge; // Show "Scopes" badge while requesting

  const CompactPingActionButton({
    super.key,
    required this.icon,
    this.label,
    required this.color,
    required this.enabled,
    required this.onPressed,
    this.isActive = false,
    this.isExpanded = false,
    this.progress,
    this.showScopesBadge = false,
  });

  @override
  State<CompactPingActionButton> createState() =>
      _CompactPingActionButtonState();
}

class _CompactPingActionButtonState extends State<CompactPingActionButton> {
  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final showColor = widget.enabled || widget.isActive;
    final effectiveColor =
        showColor ? widget.color : colorScheme.onSurfaceVariant;
    // Show label if colored OR if expanded (shows countdown on grey button during cooldown)
    final hasLabel = widget.label != null && (showColor || widget.isExpanded);
    // Static active-state opacity (continuous pulse animation removed — see
    // PingActionButton; it kept the GPU rendering all session).
    final bgOpacity = widget.isActive ? 0.25 : 0.12;

    final button = Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: widget.enabled ? widget.onPressed : null,
        borderRadius: BorderRadius.circular(14),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeInOut,
          height: 32,
          decoration: BoxDecoration(
            color: effectiveColor.withValues(alpha: bgOpacity),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color:
                  effectiveColor.withValues(alpha: widget.isActive ? 0.5 : 0.3),
              width: widget.isActive ? 1.5 : 1,
            ),
          ),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // Progress fill (behind content)
              if (widget.progress != null && widget.progress! > 0)
                Positioned.fill(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(15),
                    child: FractionallySizedBox(
                      alignment: Alignment.centerLeft,
                      widthFactor: widget.progress!,
                      child: Container(
                        color: effectiveColor.withValues(alpha: 0.3),
                      ),
                    ),
                  ),
                ),
              // Existing button content
              Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: hasLabel ? 10 : 8,
                  vertical: 6,
                ),
                child: Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          widget.icon,
                          size: 18,
                          color: showColor
                              ? effectiveColor
                              : colorScheme.onSurfaceVariant
                                  .withValues(alpha: 0.5),
                        ),
                        // Animated label - show when label is provided
                        AnimatedSize(
                          duration: const Duration(milliseconds: 200),
                          curve: Curves.easeInOut,
                          child: hasLabel
                              ? Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const SizedBox(width: 5),
                                    // Read by the wrapper's Semantics.
                                    ExcludeSemantics(
                                      child: Text(
                                        widget.label!,
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: widget.isActive
                                              ? FontWeight.w600
                                              : FontWeight.w500,
                                          color: showColor
                                              ? effectiveColor
                                              : colorScheme.onSurfaceVariant
                                                  .withValues(alpha: 0.5),
                                        ),
                                      ),
                                    ),
                                  ],
                                )
                              : const SizedBox.shrink(),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              // Scopes badge while asking for scopes. Read through the
              // wrapper's label instead, so not read on its own.
              if (widget.showScopesBadge)
                const Positioned(
                  top: -6,
                  right: -6,
                  child: ExcludeSemantics(child: ScopesBadge()),
                ),
            ],
          ),
        ),
      ),
    );

    return Semantics(
      button: true,
      enabled: widget.enabled,
      label:
          scopesBadgeSemanticsLabel(widget.label ?? '', widget.showScopesBadge),
      child: button,
    );
  }
}

class _DriveColors {
  _DriveColors(BuildContext context)
      : dark = Theme.of(context).brightness == Brightness.dark,
        label = Theme.of(context).textTheme.labelLarge!;
  final TextStyle label;
  final bool dark;
  Color get panel => Color(dark ? 0xff1e293b : 0xfff8fafc);
  Color get neutral => Color(dark ? 0xff29364c : 0xffeaf0f6);
  Color get outline => Color(dark ? 0xff3b4d66 : 0xffcfdae6);
  Color get text => Color(dark ? 0xfff8fafc : 0xff0f172a);
  Color get secondary => Color(dark ? 0xffcbd5e1 : 0xff475569);
  Color get muted => Color(dark ? 0xffa0aec0 : 0xff748498);
  Color get green => Color(dark ? 0xff63e6ab : 0xff00764d);
  Color get purple => Color(dark ? 0xffb3adff : 0xff4f46e5);
  Color get cyan => Color(dark ? 0xff56dff5 : 0xff007e94);

  ButtonStyle tile({Color? accent, double height = 46}) => OutlinedButton.styleFrom(
    minimumSize: Size(0, height),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    padding: const EdgeInsets.symmetric(horizontal: 6),
    backgroundColor: accent?.withValues(alpha: dark ? .14 : .09) ?? neutral,
    disabledBackgroundColor: neutral,
    foregroundColor: accent ?? text,
    disabledForegroundColor: muted,
    side: BorderSide(color: accent?.withValues(alpha: .36) ?? outline),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
    textStyle: label.copyWith(fontWeight: FontWeight.w700, fontSize: 13, letterSpacing: 0),
  );
}

Widget _toolButton(_DriveColors colors, IconData icon, String label, VoidCallback? action,
    {Color? accent}) => OutlinedButton(
  style: colors.tile(accent: action == null ? null : accent),
  onPressed: action,
  child: FittedBox(fit: BoxFit.scaleDown, child: Row(mainAxisSize: MainAxisSize.min, children: [
    Icon(icon, size: 18),
    const SizedBox(width: 5),
    Text(label),
  ])),
);

bool _floodsPaused(AppStateProvider app) =>
    app.isConnected && !app.isTargetedModeRunning &&
    !app.listeningOnly && app.preferences.includeScopedFloods && !app.scopedFloodsActive;

/// The same drive, permission checks and Stop action survive rotation and minimization.
class WardrivingPanel extends StatelessWidget {
  const WardrivingPanel({super.key, this.compact = false, this.landscape = false,
    this.onToggleSize, this.onHide});
  final bool compact;
  final bool landscape;
  final VoidCallback? onToggleSize;
  final VoidCallback? onHide;

  @override
  Widget build(BuildContext context) {
    context.select<AppStateProvider, _ControlsDeps>(_controlsDepsOf);
    context.select<AppStateProvider, Object>((s) => (
      s.scopedFloodsActive, s.currentFloodScope, s.floodUnavailableReason,
      s.wardrivingManualReady, s.canChooseFloodScope, s.floodMember, s.zoneName,
      s.preferences.includeScopedFloods, s.floodRetryAvailable, s.regionalFloodScope,
      s.preferences.personalFloodScopes,
    ));
    final app = context.read<AppStateProvider>();
    final colors = _DriveColors(context);
    return ListenableBuilder(
      listenable: app.timerListenable,
      builder: (context, _) {
        final paused = _floodsPaused(app);
        final panel = Material(
          color: colors.panel,
          elevation: 1,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13),
              side: BorderSide(color: colors.outline)),
          child: Padding(
            padding: compact ? const EdgeInsets.symmetric(horizontal: 8, vertical: 7)
                : const EdgeInsets.fromLTRB(12, 9, 10, 11),
            child: _buttons(context, app, colors, paused),
          ),
        );
        final notice = paused ? _PauseNotice(app) : null;
        return Padding(
          padding: const EdgeInsets.all(8),
          child: LayoutBuilder(builder: (context, size) {
            if (landscape && size.maxWidth >= 650) {
              return Row(
                mainAxisAlignment: compact ? MainAxisAlignment.center : MainAxisAlignment.start,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  SizedBox(width: 342, child: panel),
                  if (notice != null) ...[
                    const SizedBox(width: 18),
                    Flexible(child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 402), child: notice)),
                  ],
                ],
              );
            }
            return Align(
              heightFactor: 1,
              alignment: landscape && !compact ? Alignment.bottomLeft : Alignment.bottomCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: landscape ? 352 : 480),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  if (notice != null) ...[notice, const SizedBox(height: 8)],
                  panel,
                ]),
              ),
            );
          }),
        );
      },
    );
  }

  Widget _buttons(BuildContext context, AppStateProvider app, _DriveColors colors, bool paused) {
    final trace = app.isTargetedModeRunning;
    final started = app.autoPingEnabled && !trace;
    final listeningOnly = !started && !trace && app.listeningOnly;
    final stopping = app.isPendingDisable;
    final canStart = app.isConnected && !app.isRepeaterAdminActive &&
        app.sessionStartAvailability(AutoMode.passive).allowed;
    final scope = app.isConnected && !trace && app.scopedFloodsActive ? app.currentFloodScope : null;
    final hint = !started && !canStart ? blockingHint(_hintFactsOf(app), app.pingValidation) : null;
    final listening = app.discoveryWindowTimer.isRunning || app.rxWindowTimer.isRunning;
    final deferred = started && !listening &&
        app.sessionStatus.activity == SessionActivity.deferred;
    final note = deferred
        ? (paused ? 'Recently mapped · Floods paused' : 'Recently mapped · Still listening')
        : paused
            ? (started ? 'Direct checks · Floods paused' : 'Floods paused')
            : scope != null
                ? 'Scoped floods · #$scope'
                : !started ? hint?.text
                : listening ? 'Listening for replies' : 'Direct checks';
    final running = started || (trace && compact);
    final setup = !started && !trace && app.isConnected && !app.preferences.externalAntennaSet;
    final enabled = !stopping && (running || (!trace && canStart));
    final accent = running ? colors.green : colors.purple;
    final detail = trace && !compact ? 'Trace in progress' : note;
    final drive = setup ? _AntennaSetup(app, colors, compact) : OutlinedButton(
      style: colors.tile(accent: enabled ? accent : null, height: compact ? 46 : 52),
      onPressed: enabled ? () {
        HapticFeedback.lightImpact();
        app.toggleAutoPing(trace ? AutoMode.targeted : AutoMode.passive);
      } : null,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (running)
            Icon(Icons.stop_circle, size: compact ? 20 : 26)
          else
            _RadioCar(enabled ? accent : colors.muted),
          SizedBox(width: compact ? 5 : 8),
          Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(stopping && running ? 'Stopping…'
                : trace && compact ? 'Stop Trace' : started ? (compact ? 'Stop' : 'Stop Wardriving') : 'Start Wardriving',
                style: TextStyle(fontSize: compact ? 13 : scope == null ? 17 : 16,
                    color: enabled ? (compact && running ? accent : colors.text) : colors.muted)),
            if (detail != null && (!compact || (!running && scope != null)))
              Text(detail, style: TextStyle(fontSize: scope == null ? 12 : 11,
                  fontWeight: FontWeight.w500, color: colors.secondary)),
          ]),
        ]),
      ),
    );
    Widget iconAction(String tooltip, IconData icon, VoidCallback? action, {VoidCallback? hold}) =>
        IconButton(tooltip: tooltip, icon: Icon(icon, size: 21, color: colors.secondary),
            style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                minimumSize: Size.zero, fixedSize: const Size(43, 46)),
            padding: EdgeInsets.zero, onPressed: action, onLongPress: hold);

    return Column(mainAxisSize: MainAxisSize.min, children: [
      Row(children: [
        if (listeningOnly)
          Expanded(child: listeningControls(app))
        else if (compact && started) ...[
          Expanded(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                _RadioCar(colors.green),
                const SizedBox(width: 8),
                Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Wardriving', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700,
                      letterSpacing: 0, color: colors.text)),
                  Text(note!, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500,
                      letterSpacing: 0, color: colors.secondary)),
                ]),
              ]),
            ),
          ),
          if (scope != null) ...[
            const SizedBox(width: 8),
            SizedBox(width: 46, child: _ManualFloodButton(app, compact: true)),
            const SizedBox(width: 8),
          ],
          SizedBox(width: 77, child: drive),
        ] else if (compact && !trace && scope == null) ...[
          Expanded(flex: 9, child: drive),
          const SizedBox(width: 7),
          const Expanded(flex: 10, child: _TargetedPingSection(isAnyModeRunning: false, shortcuts: true)),
        ] else ...[
          Expanded(flex: 5, child: drive),
          if (scope != null) ...[
            const SizedBox(width: 8),
            if (compact)
              SizedBox(width: 46, child: _ManualFloodButton(app, compact: true))
            else
              Expanded(flex: 2, child: _ManualFloodButton(app)),
          ],
        ],
        if (onToggleSize != null) ...[
          if (!compact)
            iconAction('Wardriving settings', Icons.tune, () => openWardrivingSettings(context)),
          iconAction(
              (compact ? 'Expand controls' : 'Minimize') +
                  (onHide == null ? '' : '. Hold to hide controls'),
              compact ? Icons.open_in_full : Icons.close_fullscreen,
              onToggleSize, hold: onHide),
        ],
      ]),
      if (!compact && !listeningOnly) ...[
        const SizedBox(height: 8),
        _TargetedPingSection(isAnyModeRunning: started),
      ],
    ]);
  }
}

class _AntennaSetup extends StatelessWidget {
  const _AntennaSetup(this.app, this.colors, this.compact);
  final AppStateProvider app;
  final _DriveColors colors;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final amber = colors.dark ? const Color(0xffffce75) : const Color(0xff925000);
    return OutlinedButton(
      onPressed: () => showAntennaPositionPicker(context, app),
      style: colors.tile(accent: amber, height: compact ? 46 : 52),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.settings_input_antenna, size: 22),
          const SizedBox(width: 8),
          Column(mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Set antenna position', style: TextStyle(fontSize: 16, color: colors.text)),
            const Text('Required before wardriving',
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500)),
          ]),
          const SizedBox(width: 8),
          const Icon(Icons.chevron_right, size: 18),
        ]),
      ),
    );
  }
}

class _RadioCar extends StatelessWidget {
  const _RadioCar(this.color);
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox.square(dimension: 26,
    child: Stack(alignment: Alignment.center, children: [
      Positioned(top: -1, child: Icon(Icons.wifi, size: 14, color: color)),
      Positioned(bottom: -2, child: Icon(Icons.directions_car, size: 22, color: color)),
    ]),
  );
}

class _PauseNotice extends StatelessWidget {
  const _PauseNotice(this.app);
  final AppStateProvider app;

  @override
  Widget build(BuildContext context) {
    final member = app.floodMember;
    final region = app.zoneName ?? member ?? 'this region';
    final reason = app.floodUnavailableReason;
    final name = app.regionalFloodScope ??
        (app.canChooseFloodScope && member != null ? app.preferences.personalFloodScopes[member] : null);
    final needsName = app.canChooseFloodScope && name == null && reason == null;
    final canResume = app.floodRetryAvailable && member != null && name != null && reason == null;
    final running = app.autoPingEnabled;
    final title = needsName ? 'Set a scope in $region'
        : canResume ? 'Floods available again'
        : reason == 'No flood slots available.' ? 'No flood slots in $region'
        : app.offlineMode ? 'Scoped floods need a connection'
        : app.floodDisabled ? 'Floods disabled in $region'
        : reason ?? 'Floods paused';
    const yellow = Color(0xffffce75);
    return Material(
      color: const Color(0xff162337),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13),
          side: const BorderSide(color: Color(0xff506176))),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(children: [
          const Icon(Icons.pause_circle_outline, color: yellow, size: 22),
          const SizedBox(width: 10),
          Expanded(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(height: 1.2, color: Colors.white,
                    fontWeight: FontWeight.w700, letterSpacing: 0, fontSize: 14)),
                Text(canResume ? 'Use #$name in $member.'
                    : running ? 'Direct checks continue.' : 'Direct checks only.',
                    maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(height: 1.25, color: Colors.white, letterSpacing: 0, fontSize: 12)),
              ])),
          if (needsName || canResume) ...[
            const SizedBox(width: 8),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: yellow, foregroundColor: const Color(0xff162337),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap, minimumSize: const Size(0, 44),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
                  textStyle: Theme.of(context).textTheme.labelLarge!.copyWith(fontSize: 13, fontWeight: FontWeight.w700, letterSpacing: 0)),
              onPressed: () {
                if (member == null || app.floodMember != member) return;
                if (needsName) {
                  openWardrivingSettings(context, advanced: true);
                } else if (app.floodRetryAvailable && app.floodUnavailableReason == null &&
                    (app.regionalFloodScope ?? app.preferences.personalFloodScopes[member]) == name) {
                  app.setScopedFloods(true, scope: name);
                }
              },
              child: Text(needsName ? 'Set Scope' : 'Resume floods'),
            ),
          ],
        ]),
      ),
    );
  }
}

class _ManualFloodButton extends StatelessWidget {
  const _ManualFloodButton(this.app, {this.compact = false});

  final AppStateProvider app;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cooldown = app.floodCooldownSeconds;
    final listen = app.discoveryWindowTimer.isRunning
        ? app.discoveryWindowTimer.remainingSec
        : app.rxWindowTimer.remainingSec;
    final label = app.isPingSending
            ? 'Sending…'
            : listen > 0
                ? 'Listening ${listen}s'
                : cooldown > 0 ? 'Ready in ${cooldown}s' : 'Send Ping';
    final ready = app.autoPingEnabled && app.scopedFloodsActive &&
        app.wardrivingManualReady && !app.isPendingDisable &&
        !app.isPingSending && listen == 0 && cooldown == 0;
    final colors = _DriveColors(context);
    return Tooltip(
      message: label,
      excludeFromSemantics: compact,
      child: OutlinedButton(
        style: colors.tile(accent: ready ? colors.cyan : null, height: compact ? 46 : 52),
        onPressed: ready ? () {
          HapticFeedback.mediumImpact();
          app.sendPing();
        } : null,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Stack(alignment: Alignment.center, children: [
            Icon(Icons.send, size: 19, semanticLabel: compact ? 'Send Ping' : null),
            if (compact && cooldown > 0 && app.scopedFloodsActive)
              SizedBox.square(dimension: 32,
                child: CircularProgressIndicator(value: 1 - cooldown / 15,
                    color: colors.cyan, backgroundColor: colors.outline, strokeWidth: 2)),
          ]),
          if (!compact)
            FittedBox(fit: BoxFit.scaleDown, child: Text(
                label,
                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12))),
        ]),
      ),
    );
  }
}
