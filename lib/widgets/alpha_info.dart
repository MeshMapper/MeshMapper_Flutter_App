import 'package:flutter/material.dart';

Future<void> showAlphaInfo(
  BuildContext context, {
  required String title,
  required String message,
}) =>
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        icon: const Icon(Icons.info_outline),
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Got it'),
          ),
        ],
      ),
    );

class AlphaInfoButton extends StatelessWidget {
  const AlphaInfoButton({
    super.key,
    required this.title,
    required this.message,
    this.tooltip,
  });

  final String title;
  final String message;
  final String? tooltip;

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: tooltip ?? title,
        icon: const Icon(Icons.info_outline, size: 20),
        onPressed: () => showAlphaInfo(context, title: title, message: message),
      );
}
