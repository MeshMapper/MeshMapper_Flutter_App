import 'package:flutter/painting.dart';

/// The fill colours one GPS position marker is painted with.
///
/// Each marker has a contrasting outline and a [body] fill. The car's
/// windshield and the dog's ear use [shade], the boat's sail uses [light].
class GpsMarkerColors {
  /// Main fill.
  final Color body;

  /// Detail drawn on top of [body].
  final Color shade;

  /// Accent drawn beside [body].
  final Color light;

  const GpsMarkerColors({
    required this.body,
    required this.shade,
    required this.light,
  });

  /// Stored value of the default colour.
  static const String defaultChoice = 'default';

  // The details and the checkmark must stand out on the selected fill.
  Color get outline => body.computeLuminance() > .3
      ? const Color(0xFF0F172A)
      : const Color(0xFFFFFFFF);

  /// Material blue, the colour every style but Chomper has always used.
  static const blue = GpsMarkerColors(
    body: Color(0xFF2196F3),
    shade: Color(0xFF1565C0),
    light: Color(0xFF64B5F6),
  );

  /// Chomper's own default: cyan.
  static const cyan = GpsMarkerColors(
    body: Color(0xFF00BCD4),
    shade: Color(0xFF00838F),
    light: Color(0xFF4DD0E1),
  );

  /// A dark Material green. Darker than the pale green of a bidirectional
  /// coverage square (`#7EE094`), so the marker stands apart from the
  /// coverage under it by lightness as well as by its white outline. Like the
  /// blue, it does not change with Color Accessibility. It is the user's own pick,
  /// not a semantic colour, and the white outline separates it from the
  /// coverage under any palette.
  static const green = GpsMarkerColors(
    body: Color(0xFF388E3C),
    shade: Color(0xFF1B5E20),
    light: Color(0xFF81C784),
  );

  // The picker offers ten explicit colors. The original 'default' value
  // follows the shape until the user picks a swatch.
  static const palette = <String, GpsMarkerColors>{
    'blue': blue,
    'cyan': cyan,
    'green': green,
    'yellow': GpsMarkerColors(
      body: Color(0xFFFFD600),
      shade: Color(0xFF9A5800),
      light: Color(0xFFFFF59D),
    ),
    'orange': GpsMarkerColors(
      body: Color(0xFFFF8A00),
      shade: Color(0xFFAE3B00),
      light: Color(0xFFFFCC80),
    ),
    'red': GpsMarkerColors(
      body: Color(0xFFE53935),
      shade: Color(0xFF871C1C),
      light: Color(0xFFFF9D97),
    ),
    'purple': GpsMarkerColors(
      body: Color(0xFF8B5CF6),
      shade: Color(0xFF4C1D95),
      light: Color(0xFFC4B5FD),
    ),
    'pink': GpsMarkerColors(
      body: Color(0xFFFF5CA6),
      shade: Color(0xFF9D174D),
      light: Color(0xFFFBCFE8),
    ),
    'white': GpsMarkerColors(
      body: Color(0xFFFFFFFF),
      shade: Color(0xFF64748B),
      light: Color(0xFFCBD5E1),
    ),
    'black': GpsMarkerColors(
      body: Color(0xFF000000),
      shade: Color(0xFF64748B),
      light: Color(0xFF94A3B8),
    ),
  };

  static String normalize(String? choice) =>
      palette.containsKey(choice) ? choice! : defaultChoice;

  static String resolve(String style, String choice) =>
      palette.containsKey(choice)
          ? choice
          : style == 'chomper'
              ? 'cyan'
              : 'blue';

  static GpsMarkerColors forStyle(String style, String choice) =>
      palette[resolve(style, choice)]!;
}
