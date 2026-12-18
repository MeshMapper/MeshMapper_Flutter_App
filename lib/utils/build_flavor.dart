/// True only in a build made with `--dart-define=PERSONAL_CLIENT=true`, the
/// switch for builds people sign themselves. Store builds never set it.
const bool personalClientBuild = bool.fromEnvironment('PERSONAL_CLIENT');

/// Names the build flavour inside the compiled app. The compiler folds the
/// define above to true or false and keeps no trace of its name, so the
/// release check (`tool/check_app_artifacts.py scan`) reads this text in the
/// built artifact instead: an official build must contain the official text
/// and no build may contain the personal one. Only the selected text is
/// compiled in. It is logged at startup so every build keeps it.
const String buildFlavorMarker = personalClientBuild
    ? 'MM-BUILD-FLAVOR:personal'
    : 'MM-BUILD-FLAVOR:official';
