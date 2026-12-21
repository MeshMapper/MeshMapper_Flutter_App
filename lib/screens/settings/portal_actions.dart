import 'package:flutter/material.dart';

import '../../providers/app_state_provider.dart';
import '../../utils/debug_logger_io.dart';
import '../../widgets/app_toast.dart';

Future<void> startPortalSignIn(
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

/// Rounded up: telling someone to wait "0 minutes" is worse than telling
/// them to wait a beat longer than they have to.
String formatPortalBackoff(Duration backoff) {
  if (backoff.inSeconds < 60) return '${backoff.inSeconds + 1} seconds';
  final minutes = (backoff.inSeconds / 60).ceil();
  return minutes == 1 ? '1 minute' : '$minutes minutes';
}
