import 'package:flutter/material.dart';

import '../../utils/ping_symbol.dart';
import 'settings_section_card.dart';

/// Returns true only when the mapper requests the Advanced page.
class WardrivingUpgradePage extends StatelessWidget {
  const WardrivingUpgradePage({required this.floodsOn, super.key});

  final bool floodsOn;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
          toolbarHeight: 40,
          title: const Text('Wardriving', style: TextStyle(fontSize: 18))),
      body: ListView(padding: const EdgeInsets.all(12), children: [
        SettingsSectionCard(children: [
          Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text('One button to start',
                  style: Theme.of(context)
                      .textTheme
                      .titleLarge
                      ?.copyWith(fontWeight: FontWeight.bold))),
          ListTile(
            leading: Icon(PingSymbol.discovery.icon,
                color: PingSymbol.discovery.accent(context)),
            title: const Text('Start Wardriving'),
            subtitle: const Text(
                'Listen for traffic and send direct checks to nearby repeaters. Your drives and points are still here.'),
          ),
          const ListTile(
            leading: Icon(Icons.travel_explore),
            title: Text('Automatic scope checks'),
            subtitle: Text(
                'These use local airtime, even if you had scope checks off before.'),
          ),
          ListTile(
            leading: const Icon(Icons.tune),
            title: Text(floodsOn
                ? 'Scoped floods selected'
                : 'Scoped floods start off'),
            subtitle: const Text(
                'Include Scoped Floods replaces Hybrid in Advanced. Flood-only Active has been retired.'),
          ),
          ListTile(
            leading: Icon(PingSymbol.trace.icon,
                color: PingSymbol.trace.accent(context)),
            title: const Text('Trace Mode'),
            subtitle: const Text('Still on the map, beside Admin.'),
          ),
          Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    FilledButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: const Text('Back to map')),
                    TextButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: const Text('View advanced settings')),
                  ])),
        ]),
      ]),
    );
  }
}
