import 'package:flutter/material.dart';

/// Foreground colours on slate and light surfaces. Map data keeps its own palette.
abstract final class AlphaActions {
  static Color attention(BuildContext context) =>
      _dark(context) ? const Color(0xffffce75) : const Color(0xff925000);

  static Color positive(BuildContext context) =>
      _dark(context) ? const Color(0xff63e6ab) : const Color(0xff00764d);

  static Color action(BuildContext context) =>
      _dark(context) ? const Color(0xff83caff) : const Color(0xff0069ab);

  static Color tools(BuildContext context) =>
      _dark(context) ? const Color(0xffc8b5ff) : const Color(0xff6442a2);

  static bool _dark(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;
}
