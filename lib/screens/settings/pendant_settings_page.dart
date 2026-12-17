import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart' as fbp;
import 'package:provider/provider.dart';

import '../../providers/app_state_provider.dart';
import '../../services/pendant/pendant_bridge_service.dart';
import 'settings_section_card.dart';

/// Pair, inspect and forget the round pendant display.
class PendantSettingsPage extends StatefulWidget {
  const PendantSettingsPage({super.key});

  @override
  State<PendantSettingsPage> createState() => _PendantSettingsPageState();
}

class _PendantSettingsPageState extends State<PendantSettingsPage> {
  StreamSubscription<List<fbp.ScanResult>>? _scanSub;
  List<fbp.ScanResult> _results = const [];
  bool _scanning = false;

  late final PendantBridgeService _bridge =
      context.read<AppStateProvider>().pendantBridge;

  Future<void> _startScan() async {
    if (_bridge.scanBusy) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Bluetooth is busy looking for your radio. '
              'Try again in a moment.')));
      return;
    }
    setState(() {
      _scanning = true;
      _results = const [];
    });
    await _scanSub?.cancel();
    _scanSub = _bridge.scan().listen((r) {
      if (mounted) setState(() => _results = r);
    });
    await Future<void>.delayed(const Duration(seconds: 8));
    if (mounted) setState(() => _scanning = false);
  }

  Future<void> _pair(fbp.ScanResult r) async {
    await _bridge.stopScan();
    await _scanSub?.cancel();
    final name = r.device.platformName.isNotEmpty
        ? r.device.platformName
        : r.advertisementData.advName;
    await _bridge.pair(r.device.remoteId.str, name);
    if (mounted) setState(() => _results = const []);
  }

  @override
  void dispose() {
    _scanSub?.cancel();
    if (_scanning) unawaited(_bridge.stopScan());
    super.dispose();
  }

  String _stateLabel(PendantLinkState s) => switch (s) {
        PendantLinkState.notPaired => 'Not paired',
        PendantLinkState.disconnected => 'Disconnected',
        PendantLinkState.connecting => 'Waiting for pendant…',
        PendantLinkState.connected => 'Connected',
      };

  @override
  Widget build(BuildContext context) {
    if (!PendantBridgeService.isSupportedPlatform) {
      return Scaffold(
        appBar: AppBar(title: const Text('Pendant Display')),
        body: const Center(child: Text('The pendant is supported on Android.')),
      );
    }
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        title: const Text('Pendant Display', style: TextStyle(fontSize: 18)),
      ),
      body: ValueListenableBuilder<PendantInfo>(
        valueListenable: _bridge.info,
        builder: (context, info, _) => ListView(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
          children: [
            SettingsSectionCard(children: [
              ListTile(
                leading: Icon(
                  Icons.circle,
                  color: info.state == PendantLinkState.connected
                      ? Colors.green
                      : Colors.grey,
                  size: 14,
                ),
                title: Text(info.deviceName ?? 'No pendant paired'),
                subtitle: Text([
                  _stateLabel(info.state),
                  if (info.batteryPercent != null)
                    'Battery ${info.batteryPercent}%',
                  if (info.lastSentAt != null)
                    'Last update ${TimeOfDay.fromDateTime(info.lastSentAt!).format(context)}',
                  if (info.error != null) info.error!,
                ].join(' · ')),
              ),
              if (info.deviceId != null)
                ListTile(
                  leading: const Icon(Icons.link_off),
                  title: const Text('Forget pendant'),
                  onTap: () => _bridge.forget(),
                ),
            ]),
            SettingsSectionCard(children: [
              ListTile(
                leading: _scanning
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.bluetooth_searching),
                title: Text(info.deviceId == null
                    ? 'Find pendant'
                    : 'Find a different pendant'),
                subtitle: const Text(
                    'Turn the pendant on. Avoid scanning while the radio is connecting.'),
                onTap: _scanning ? null : _startScan,
              ),
              for (final r in _results)
                ListTile(
                  leading: const Icon(Icons.watch_outlined),
                  title: Text(r.device.platformName.isNotEmpty
                      ? r.device.platformName
                      : r.advertisementData.advName),
                  subtitle: Text('${r.device.remoteId.str} · ${r.rssi} dBm'),
                  trailing: const Icon(Icons.add_link),
                  onTap: () => _pair(r),
                ),
            ]),
          ],
        ),
      ),
    );
  }
}
