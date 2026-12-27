import 'package:flutter/material.dart';

import '../services/server_config.dart';

Future<bool> confirmLogUpload(BuildContext context) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Share debug logs?'),
      content: Text(
        'The selected files can include precise GPS locations, times, phone details and radio identifiers. '
        '${ServerConfig.isDev ? 'MeshMapper Development' : 'MeshMapper'} will receive these files for troubleshooting.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Share logs'),
        ),
      ],
    ),
  );
  return confirmed == true;
}
