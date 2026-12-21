import 'package:flutter/material.dart';

Future<bool> confirmLogUpload(BuildContext context) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Share debug logs?'),
      content: const Text(
        'The selected files can include precise GPS locations, times, phone details and radio identifiers. MeshMapper will receive these files for troubleshooting.',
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
