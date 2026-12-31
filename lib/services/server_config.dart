import 'package:flutter/foundation.dart';

import 'app_auth/legacy_web_key_stub.dart'
    if (dart.library.js_interop) 'app_auth/legacy_web_key.dart';

/// Each environment has a fixed origin and its own credential and data scope.
enum ServerEnvironment {
  live(ServerConfig.liveDomain),
  dev(ServerConfig.devDomain);

  const ServerEnvironment(this.domain);

  final String domain;
  String get audience => 'https://$domain';
  String? get recordTag => this == live ? null : domain;

  static ServerEnvironment fromAudience(String audience) =>
      values.firstWhere((server) => server.audience == audience,
          orElse: () => throw const FormatException('Unknown server audience'));
}

/// The one place that knows which MeshMapper server the app talks to.
///
/// Every API address the app builds derives from the selected base domain. See
/// `docs/APP_API.md` in the Server repo for the released HTTP contract.
class ServerConfig {
  ServerConfig._();

  /// The live site's base domain. The only place it is written.
  static const String liveDomain = 'meshmapper.net';

  /// The dev server's base domain. Fixed: it is never typed or stored.
  static const String devDomain = 'dev.$liveDomain';

  /// Both sites use the same public mailbox for driver-initiated reviews.
  static const String supportEmail = 'support@$liveDomain';

  /// Public documentation shared by both sites, opened only on request.
  static const String privacyPolicyUrl = 'https://wiki.$liveDomain/privacy/';

  // The build selects the server before Hive, plugins or background workers
  // start. Only the internal build can honor a saved developer choice.
  static const buildType = String.fromEnvironment('MESH_MAPPER_BUILD',
      defaultValue: kReleaseMode && !kIsWeb ? 'prod' : 'dev');
  static const buildTargetMarker = 'MM-BUILD-TARGET:$buildType';
  static const bool isAlpha = buildType == 'alpha';
  static const bool dynamicCoverage =
      isAlpha && bool.fromEnvironment('DYNAMIC_COVERAGE');
  static const bool serverLocked = buildType != 'dev';
  static const _initial =
      isAlpha ? ServerEnvironment.dev : ServerEnvironment.live;

  static ServerEnvironment _environment = _initial;
  static ServerEnvironment get environment => _environment;

  // Test-only stand-ins for the browser's build key (see [apiKey]).
  static String? _liveKeyForTest;
  static String? _devKeyForTest;

  /// Bumped on every change of server, so a listener can tell one happened.
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static bool get isDev => environment == ServerEnvironment.dev;
  static String get baseDomain => environment.domain;

  /// Main site, no trailing slash.
  static String get siteUrl => 'https://$baseDomain';

  /// App API door on the main site: `/wardrive-api.php/<leg>`.
  static String wardriveApiUrl(String leg) => '$siteUrl/wardrive-api.php/$leg';

  /// Host of a region's (or group's) own site, from its code.
  static String regionHost(String code) => '${code.toLowerCase()}.$baseDomain';

  /// A region's site, no trailing slash.
  static String regionUrl(String code) => 'https://${regionHost(code)}';

  /// Host of the account portal.
  static String get portalHost => 'portal.$baseDomain';

  static String get portalUrl => 'https://$portalHost';

  /// Debug-log upload and bug-report door.
  static String get debugSubmitUrl => '$siteUrl/debug/submitdebug.php';

  static const String verificationHelpUrl =
      'https://wiki.$liveDomain/app_verification/';

  /// First-run guide on the main site.
  static String get onboardingUrl => '$siteUrl/?onboarding';

  /// The retained browser client's Live App key. Android and iOS builds have
  /// none: they never import the browser define and sign every protected
  /// request per installation instead, so this is empty there unless a test
  /// sets a stand-in. Dev never has a key.
  static String get apiKey => isDev
      ? _devKeyForTest ?? ''
      : _liveKeyForTest ?? (kIsWeb ? legacyWebApiKey : '');

  /// Preserve existing Live names and Dev's existing namespace.
  static String get storageSuffix => isDev ? '@$devDomain' : '';

  static String scoped(String key) => '$key$storageSuffix';

  static String? get recordTag => environment.recordTag;

  /// A missing or null legacy tag means Live. Any other value must match
  /// the exact stored Dev domain to qualify for upload.
  static bool ownsRecord(Object? tag) => tag == recordTag;

  static void use(ServerEnvironment value) {
    if (serverLocked || _environment == value) return;
    _environment = value;
    revision.value++;
  }

  static void useLive() => use(ServerEnvironment.live);
  static void useDev() => use(ServerEnvironment.dev);

  @visibleForTesting
  static set buildKeyForTest(String? key) => _liveKeyForTest = key;

  @visibleForTesting
  static set devKeyForTest(String? key) => _devKeyForTest = key;

  @visibleForTesting
  static void resetForTest() {
    _environment = _initial;
    _liveKeyForTest = null;
    _devKeyForTest = null;
  }
}
