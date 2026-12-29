import 'package:flutter/material.dart';

import '../models/carpeater_report.dart';
import 'app_toast.dart';

/// A regional contribution is independent of any local pass-through setting.
class CarpeaterReportTile extends StatelessWidget {
  const CarpeaterReportTile(
      {super.key, required this.report, required this.onChange});

  final CarpeaterReport report;
  final Future<CarpeaterReport?> Function(CarpeaterReport report)? onChange;

  Future<void> _confirm(
      BuildContext context, String action, String label) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('$action?'),
        content: Text(report.withdrawn
            ? 'Report $label again in ${report.region}? Saved CARpeaters on this phone stay the same.'
            : 'Withdraw your report for $label in ${report.region}? '
                'It will stay withdrawn until you restore it. '
                'Saved CARpeaters on this phone stay filtered.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel')),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(report.withdrawn ? 'Restore' : 'Withdraw'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final result = await onChange?.call(report);
    if (!context.mounted) return;
    if (result == null) {
      AppToast.warning(context,
          'The server did not confirm this change. Reconnect to check your report.');
    } else if (!result.withdrawn) {
      AppToast.success(context, 'Report restored in ${result.region}.');
    } else if (result.remainsFiltered) {
      AppToast.info(context,
          'Report withdrawn. This radio is still filtered in ${result.region}.');
    } else {
      AppToast.success(context, 'Report withdrawn in ${result.region}.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final action =
        report.withdrawn ? 'Restore my report' : 'Withdraw my report';
    final label = '${report.key.substring(0, 8)}…${report.key.substring(56)}';
    return ListTile(
      title: Text('${report.region} · $label'),
      subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (report.withdrawn)
          Text(report.remainsFiltered
              ? 'Withdrawn · Still filtered'
              : 'Withdrawn'),
        TextButton(
          onPressed:
              onChange == null ? null : () => _confirm(context, action, label),
          child: Text(action),
        ),
      ]),
    );
  }
}
