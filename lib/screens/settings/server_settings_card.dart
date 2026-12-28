import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/app_state_provider.dart';
import '../../services/server_config.dart';
import '../../services/server_settings_store.dart';
import '../../widgets/app_toast.dart';
import 'settings_section_card.dart';

/// Developer Tools selector for the two fixed servers.
class ServerSettingsCard extends StatefulWidget {
  const ServerSettingsCard({super.key});

  @override
  State<ServerSettingsCard> createState() => _ServerSettingsCardState();
}

class _ServerSettingsCardState extends State<ServerSettingsCard> {
  bool _dev = false;
  ServerSettings? _seededFrom;
  bool _busy = false;
  String? _testResult;

  void _seed(ServerSettings stored) {
    _dev = stored.dev;
    _seededFrom = stored;
    _testResult = null;
  }

  void _select(bool dev) => setState(() {
        _dev = dev;
        _testResult = null;
      });

  Future<void> _save(AppStateProvider appState) async {
    FocusScope.of(context).unfocus();
    setState(() => _busy = true);
    final error = await appState.setServer(ServerSettings(dev: _dev));
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (error == null) _seed(appState.serverSettings);
    });
    if (error != null) {
      AppToast.error(context, error);
    } else if (appState.devServerActive) {
      AppToast.warning(context, 'Now on Dev (${appState.serverName})');
    } else {
      AppToast.success(context, 'Now on Live (${appState.serverName})');
    }
  }

  Future<void> _test(AppStateProvider appState) async {
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _testResult = null;
    });
    final result = await appState.testServer();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _testResult = result;
    });
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    final stored = appState.serverSettings;
    // Seeded from what is stored, and again whenever THAT changes (a save,
    // the load at launch, developer mode going off). Typing never changes
    // what is stored, so it is never overwritten.
    if (!identical(stored, _seededFrom)) _seed(stored);

    final devActive = appState.devServerActive;
    final blocked = appState.serverChangeBlockedReason;
    final switching = _dev != devActive;
    final canSave = !_busy && blocked == null;

    return SettingsSectionCard(title: 'Server', children: [
      _ServerOption(
        icon: Icons.cloud_done,
        color: Colors.green,
        title: 'Live',
        host: ServerConfig.liveDomain,
        selected: !_dev,
        active: !devActive,
        onTap: _busy ? null : () => _select(false),
      ),
      _ServerOption(
        icon: Icons.science,
        color: Colors.deepOrange,
        title: 'Dev',
        host: ServerConfig.devDomain,
        selected: _dev,
        active: devActive,
        onTap: _busy ? null : () => _select(true),
      ),
      if (_dev)
        TextButton(
          onPressed: _busy ? null : () => _test(appState),
          child: const Text('Check Dev status'),
        ),
      if (_dev && _testResult != null)
        _Note(
          icon: _testResult!.startsWith('Working')
              ? Icons.check_circle
              : Icons.error_outline,
          color:
              _testResult!.startsWith('Working') ? Colors.green : Colors.orange,
          text: _testResult!,
        ),
      if (blocked != null && switching)
        _Note(icon: Icons.lock, color: Colors.amber, text: blocked),
      if (switching)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: canSave ? () => _save(appState) : null,
              child: _busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(_dev ? 'Switch to Dev' : 'Switch to Live'),
            ),
          ),
        )
      else
        const SizedBox(height: 4),
    ]);
  }
}

/// One of the two servers, as a row that can be picked. The server the app
/// is on right now carries an "IN USE" tag, which only moves after a save.
class _ServerOption extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String title;
  final String host;
  final bool selected;
  final bool active;
  final VoidCallback? onTap;

  const _ServerOption({
    required this.icon,
    required this.color,
    required this.title,
    required this.host,
    required this.selected,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      leading: Icon(icon, color: selected || active ? color : null),
      title: Row(
        children: [
          Text(title),
          if (active) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(4),
              ),
              child: const Text(
                'IN USE',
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
      subtitle: Text(host),
      trailing: Icon(
        selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
        color: selected ? scheme.primary : null,
      ),
      onTap: onTap,
    );
  }
}

/// A short line under the options: a test result or why a switch is refused.
class _Note extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String text;

  const _Note({required this.icon, required this.color, required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(text, style: TextStyle(fontSize: 12, color: color)),
          ),
        ],
      ),
    );
  }
}

/// The map keeps this warning visible offline and with controls minimized.
/// Alpha always maps on Dev, even when Developer Mode is off.
class DevServerBanner extends StatelessWidget {
  final String serverName;

  final VoidCallback? onUpdate;

  const DevServerBanner({super.key, required this.serverName, this.onUpdate});

  // Landscape has no app bar to clear the system status area.
  static double reservedHeight(BuildContext context) =>
      28 + (ServerConfig.isAlpha ? MediaQuery.paddingOf(context).top : 0.0);

  @override
  Widget build(BuildContext context) {
    final inset = MediaQuery.paddingOf(context);
    final top = ServerConfig.isAlpha ? inset.top : 0.0;
    const style = TextStyle(
      color: Colors.white,
      fontSize: 13,
      fontWeight: FontWeight.bold,
      letterSpacing: 0.3,
    );
    return Container(
      width: double.infinity,
      height: ServerConfig.isAlpha ? reservedHeight(context) : null,
      color: ServerConfig.isAlpha ? const Color(0xFFC62828) : Colors.deepOrange,
      padding: EdgeInsets.fromLTRB(inset.left + 12, top, inset.right + 12, 0),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              container: true,
              liveRegion: true,
              excludeSemantics: true,
              label: ServerConfig.isAlpha
                  ? 'Alpha. Development server only. Your drives will not update the live map.'
                  : 'Dev server $serverName. Nothing recorded now goes to the live map.',
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(Icons.science, size: 16, color: Colors.white),
                    const SizedBox(width: 6),
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          ServerConfig.isAlpha
                              ? 'ALPHA · DEV SERVER ONLY'
                              : 'DEV SERVER  $serverName',
                          maxLines: 1,
                          style: style,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (ServerConfig.isAlpha && onUpdate != null) ...[
            const SizedBox(width: 6),
            Semantics(
              button: true,
              child: InkWell(
                onTap: onUpdate,
                child: const SizedBox(
                  width: 80,
                  height: 28,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('Update ↑',
                        semanticsLabel: 'Download the latest MeshMapper Alpha',
                        style: style),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
