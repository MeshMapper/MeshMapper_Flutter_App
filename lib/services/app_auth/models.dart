import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

const appAuthProtocol = 'mm-app-v1';

String authBase64Url(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

Uint8List authDecodeBase64Url(String value, {int? length}) {
  if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(value)) {
    throw const FormatException('Invalid authorization encoding');
  }
  final bytes = base64Url.decode(base64Url.normalize(value));
  if (authBase64Url(bytes) != value ||
      (length != null && bytes.length != length)) {
    throw const FormatException('Invalid authorization encoding');
  }
  return bytes;
}

String authDigest(List<int> bytes) =>
    authBase64Url(sha256.convert(bytes).bytes);

/// The protocol's restricted canonical encoding for flat signed controls.
Uint8List authControlBytes(Map<String, Object?> fields) {
  if (fields.isEmpty) {
    throw const FormatException('Empty authorization control');
  }
  final sorted = fields.keys.toList()..sort();
  final canonical = <String, Object>{};
  for (final key in sorted) {
    final value = fields[key];
    if (!RegExp(r'^[a-z_]+$').hasMatch(key) ||
        !(value is String && utf8.decode(utf8.encode(value)) == value ||
            value is int && value >= 0 && value <= 9007199254740991)) {
      throw const FormatException('Invalid authorization control');
    }
    canonical[key] = value!;
  }
  return Uint8List.fromList(utf8.encode(jsonEncode(canonical)));
}

String _string(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! String) {
    throw const FormatException('Invalid authorization field');
  }
  return value;
}

String _encoded(Map<String, Object?> json, String key, int length) {
  final value = _string(json, key);
  authDecodeBase64Url(value, length: length);
  return value;
}

int _integer(Map<String, Object?> json, String key, {int min = 0, int? max}) {
  final value = json[key];
  if (value is! int || value < min || value > (max ?? 9007199254740991)) {
    throw const FormatException('Invalid authorization integer');
  }
  return value;
}

void _fields(Map<String, Object?> json, Set<String> required,
    [Set<String> optional = const {}]) {
  if (!required.every(json.containsKey) ||
      json.keys.any(
          (field) => !required.contains(field) && !optional.contains(field))) {
    throw const FormatException('Unexpected authorization fields');
  }
}

class PublicJwk {
  const PublicJwk._(this.x, this.y);

  final String x;
  final String y;

  factory PublicJwk.fromJson(Map<String, Object?> json) {
    _fields(json, {'crv', 'kty', 'x', 'y'});
    if (json['crv'] != 'P-256' || json['kty'] != 'EC') {
      throw const FormatException('Expected a public P-256 key');
    }
    // The native key provider and server validate the generated curve point.
    return PublicJwk._(_encoded(json, 'x', 32), _encoded(json, 'y', 32));
  }

  Map<String, Object> toJson() => {'crv': 'P-256', 'kty': 'EC', 'x': x, 'y': y};

  String get thumbprint => authDigest(authControlBytes(toJson()));
}

enum AuthProvider {
  android('android_key_attestation'),
  apple('app_attest'),
  portal('portal');

  const AuthProvider(this.wire);
  final String wire;
}

enum AuthPurpose {
  enroll('enroll', 'create', {}),
  renew('renew', 'refresh', {}, {'approval_id'}),
  recover('recover', 'recover', {'original_op_id'}, {'prior_approval_id'}),
  rotate('rotate', 'rotate', {'old_key_thumbprint'},
      {'approval_id', 'consent_id', 'apple_attestation'}),
  portalConsent('portal_consent', 'authorize', {'consent_id'}),
  portalReauth('portal_reauth', 'reauthorize', {'consent_id'},
      {'request_id', 'approval_id'}),
  portalReplace('portal_replace', 'replace', {'approval_id', 'consent_id'}),
  collect('collect', 'collect', {'request_id'}),
  firstBinding('first_binding', 'bind',
      {'recording_id', 'manifest_hash', 'recording_key_thumbprint'});

  const AuthPurpose(this.wire, this.action, this.inputs,
      [this.optional = const {}]);
  final String wire;
  final String action;
  final Set<String> inputs;
  final Set<String> optional;
}

enum AuthPlatform { android, ios, other }

/// Display advice only. No Keystore error changes eligibility for uploads.
enum AndroidKeyRetry { later, connectivity, update, support, firstFailure }

/// The exact flat operation that is hashed into the challenge controls.
class AuthOperation {
  AuthOperation._(
      this.purpose, this.environment, this.platform, this.id, this._json);

  final AuthPurpose purpose;
  final String environment;
  final AuthPlatform platform;
  final String id;
  final Map<String, Object> _json;

  factory AuthOperation.fromJson(Map<String, Object?> json) {
    final purpose = AuthPurpose.values.firstWhere(
        (entry) => entry.action == json['action'],
        orElse: () =>
            throw const FormatException('Unknown authorization action'));
    _fields(
        json,
        {'action', 'environment', 'platform', 'op_id', ...purpose.inputs},
        purpose.optional);
    final environment = _string(json, 'environment');
    if (environment != 'dev' && environment != 'live') {
      throw const FormatException('Unknown authorization environment');
    }
    final platform = AuthPlatform.values.firstWhere(
        (entry) => entry.name == json['platform'],
        orElse: () =>
            throw const FormatException('Unknown authorization platform'));
    for (final field in {...purpose.inputs, ...purpose.optional}) {
      if (!json.containsKey(field)) continue;
      if (field == 'apple_attestation') {
        if (platform != AuthPlatform.ios || json[field] != 'initial') {
          throw const FormatException('Invalid App Attest operation');
        }
      } else {
        final digest = field.endsWith('thumbprint') || field == 'manifest_hash';
        _encoded(json, field, digest ? 32 : 16);
      }
    }
    final hasApproval = json.containsKey('approval_id');
    final hasConsent = json.containsKey('consent_id');
    if (purpose == AuthPurpose.portalReauth &&
            hasApproval == json.containsKey('request_id') ||
        purpose == AuthPurpose.rotate &&
            (hasApproval != hasConsent ||
                (hasApproval && json.containsKey('apple_attestation')))) {
      throw const FormatException('Mismatched authorization references');
    }
    return AuthOperation._(
      purpose,
      environment,
      platform,
      _encoded(json, 'op_id', 16),
      Map<String, Object>.unmodifiable(json.cast<String, Object>()),
    );
  }

  Map<String, Object> toJson() => _json;
  Uint8List get bytes => authControlBytes(_json);
}

enum AuthScope {
  mapping('mapping'),
  deviceReport('device.report'),
  repeaterMine('repeater.mine'),
  repeaterNeighbours('repeater.neighbours'),
  repeaterClaim('repeater.claim'),
  repeaterUnclaim('repeater.unclaim'),
  debugUpload('debug.upload'),
  regionRead('region.read');

  const AuthScope(this.wire);
  final String wire;

  static List<AuthScope> parse(String encoded, {bool regional = false}) {
    final allowed =
        regional ? [regionRead] : values.where((scope) => scope != regionRead);
    final parts = encoded.split(' ');
    final scopes =
        allowed.where((scope) => parts.contains(scope.wire)).toList();
    if (scopes.isEmpty ||
        scopes.map((scope) => scope.wire).join(' ') != encoded) {
      throw const FormatException('Invalid authorization scopes');
    }
    return List.unmodifiable(scopes);
  }
}

class AuthChallenge {
  AuthChallenge._(this.audience, this.purpose, this.provider, this.expiresAt,
      this.generation, this.installIdOrEmpty, this.requestedScopes, this._json);

  final String audience;
  final AuthPurpose purpose;
  final AuthProvider provider;
  final int expiresAt;
  final int generation;
  final String installIdOrEmpty;
  final List<AuthScope> requestedScopes;
  final Map<String, Object> _json;

  String get nonce => _json['nonce']! as String;
  String get challengeId => _json['challenge_id']! as String;

  factory AuthChallenge.fromJson(Map<String, Object?> json) {
    _fields(json, {
      'protocol',
      'audience',
      'purpose',
      'provider',
      'requested_scope',
      'install_id_or_empty',
      'challenge_id',
      'nonce',
      'expires_at',
      'generation',
    });
    if (json['protocol'] != appAuthProtocol) {
      throw const FormatException('Unknown authorization protocol');
    }
    final audience = _string(json, 'audience');
    final origin = Uri.tryParse(audience);
    if (origin == null ||
        origin.scheme != 'https' ||
        origin.host.isEmpty ||
        audience != 'https://${origin.host}') {
      throw const FormatException('Invalid authorization audience');
    }
    final purpose = AuthPurpose.values.firstWhere(
        (entry) => entry.wire == json['purpose'],
        orElse: () => throw const FormatException('Unknown challenge purpose'));
    final provider = AuthProvider.values.firstWhere(
        (entry) => entry.wire == json['provider'],
        orElse: () =>
            throw const FormatException('Unknown challenge provider'));
    _encoded(json, 'challenge_id', 16);
    _encoded(json, 'nonce', 32);
    final installId = _string(json, 'install_id_or_empty');
    final generation = _integer(json, 'generation');
    if (installId.isNotEmpty) authDecodeBase64Url(installId, length: 16);
    if ((generation == 0) != installId.isEmpty) {
      throw const FormatException('Invalid challenge generation');
    }
    final scopes = AuthScope.parse(_string(json, 'requested_scope'));
    if (purpose == AuthPurpose.firstBinding &&
        (scopes.length != 1 || scopes.first != AuthScope.mapping)) {
      throw const FormatException('Invalid first binding scope');
    }
    return AuthChallenge._(
      audience,
      purpose,
      provider,
      _integer(json, 'expires_at', min: 1),
      generation,
      installId,
      scopes,
      Map<String, Object>.unmodifiable(json.cast<String, Object>()),
    );
  }

  Map<String, Object> toJson() => _json;

  Map<String, Object> _context(AuthOperation operation) {
    if (operation.purpose != purpose ||
        provider == AuthProvider.android &&
            operation.platform != AuthPlatform.android ||
        provider == AuthProvider.apple &&
            operation.platform != AuthPlatform.ios) {
      throw const FormatException('Operation does not match its challenge');
    }
    final fields = operation.toJson();
    final portal = provider == AuthProvider.portal;
    final needsPortal = purpose == AuthPurpose.portalConsent ||
        purpose == AuthPurpose.portalReauth ||
        purpose == AuthPurpose.portalReplace ||
        purpose == AuthPurpose.collect;
    final hasApproval = fields.containsKey('approval_id');
    if ((!portal && needsPortal) ||
        (purpose == AuthPurpose.enroll &&
            (portal || installIdOrEmpty.isNotEmpty)) ||
        (purpose == AuthPurpose.portalReauth &&
            hasApproval != installIdOrEmpty.isNotEmpty) ||
        ((purpose == AuthPurpose.renew || purpose == AuthPurpose.rotate) &&
            (installIdOrEmpty.isEmpty || hasApproval != portal)) ||
        (purpose == AuthPurpose.firstBinding && installIdOrEmpty.isEmpty) ||
        (fields.containsKey('prior_approval_id') && !portal) ||
        (fields.containsKey('apple_attestation') &&
            provider != AuthProvider.apple)) {
      throw const FormatException('Operation does not match its challenge');
    }
    return {..._json, 'operation_hash': authDigest(operation.bytes)};
  }

  Uint8List challengeBytes(AuthOperation operation) =>
      authControlBytes(_context(operation));

  Uint8List evidenceBytes(AuthOperation operation, PublicJwk requestKey) =>
      authControlBytes({
        ..._context(operation),
        'request_key_thumbprint': requestKey.thumbprint
      });
}

/// A write grant is short-lived. Storage should retain its absolute deadline,
/// never infer a fresh lifetime from a previous grant after a restart.
class AuthGrant {
  AuthGrant._(this.installId, this.generation, this.accessToken, this.expiresIn,
      this.scopes, this.evidenceDueAt, this.approvalId);

  final String installId;
  final int generation;
  final String accessToken;
  final int expiresIn;
  final List<AuthScope> scopes;
  final int? evidenceDueAt;
  final String? approvalId;

  factory AuthGrant.fromJson(Map<String, Object?> json) {
    _fields(json, {
      'install_id',
      'generation',
      'access_token',
      'expires_in',
      'scopes',
      'evidence_due_at',
    }, {
      'approval_id'
    });
    return AuthGrant._(
      _encoded(json, 'install_id', 16),
      _integer(json, 'generation', min: 1),
      _encoded(json, 'access_token', 32),
      _integer(json, 'expires_in', min: 1, max: 3600),
      AuthScope.parse(_string(json, 'scopes')),
      json['evidence_due_at'] == null
          ? null
          : _integer(json, 'evidence_due_at', min: 1),
      json.containsKey('approval_id')
          ? _encoded(json, 'approval_id', 16)
          : null,
    );
  }
}

enum AuthStatus {
  approvalPending(202, 'approval_pending'),
  signInRequired(401, 'account_sign_in_required'),
  grantExpired(401, 'grant_expired'),
  sessionExpired(401, 'session_expired'),
  sessionRevoked(401, 'session_revoked'),
  consentWithdrawn(403, 'upload_consent_withdrawn'),
  approvalDeclined(403, 'approval_declined'),
  accountSuspended(403, 'account_suspended'),
  installRevoked(403, 'install_revoked'),
  radioRevoked(403, 'radio_revoked'),
  proofInvalid(403, 'proof_invalid'),
  buildBlocked(403, 'build_blocked'),
  updateRequired(403, 'update_required'),
  verificationUnsupported(403, 'verification_unsupported'),
  operationConflict(409, 'operation_conflict'),
  rateLimited(429, 'rate_limited'),
  verificationUnavailable(503, 'verification_unavailable'),

  /// Decided on the phone and never sent by the server: the platform itself
  /// reports that this device or build cannot produce an attestation.
  deviceUnsupported(null, ''),

  /// Two local failures creating a challenged key, before any enrollment.
  androidKeyFailed(null, ''),
  unknown(null, '');

  const AuthStatus(this.httpStatus, this.reason);
  final int? httpStatus;
  final String reason;
}

class AuthStatusReply {
  const AuthStatusReply._(this.status, this.requestId, this.subReason);

  final AuthStatus status;
  final String? requestId;
  final String? subReason;

  factory AuthStatusReply.fromJson(int httpStatus, Map<String, Object?> json) {
    final status = AuthStatus.values.firstWhere(
        (entry) =>
            entry.httpStatus == httpStatus && entry.reason == json['reason'],
        orElse: () => AuthStatus.unknown);
    if (status == AuthStatus.approvalPending) {
      _fields(json, {'reason', 'request_id'});
      return AuthStatusReply._(status, _encoded(json, 'request_id', 16), null);
    }
    if (json['success'] != false) {
      throw const FormatException('Invalid authorization denial');
    }
    final subReason = json['sub_reason'];
    return AuthStatusReply._(
        status, null, subReason is String ? subReason : null);
  }
}

sealed class AuthReply {
  const AuthReply();

  factory AuthReply.fromJson(int httpStatus, Map<String, Object?> json) =>
      httpStatus == 200
          ? GrantReply(AuthGrant.fromJson(json))
          : StatusReply(AuthStatusReply.fromJson(httpStatus, json));
}

final class GrantReply extends AuthReply {
  const GrantReply(this.grant);
  final AuthGrant grant;
}

final class StatusReply extends AuthReply {
  const StatusReply(this.reply);
  final AuthStatusReply reply;
}

/// Session fields are decoded separately from optional tag allocation and from
/// endpoint-specific data that existing API clients still read.
class AppSessionReply {
  const AppSessionReply._(
      this.expiresAt, this.txAllowed, this.resumeCounter, this.issuedTags);

  final int expiresAt;
  final bool txAllowed;
  final int? resumeCounter;
  final IssuedTags? issuedTags;

  factory AppSessionReply.fromJson(Map<String, Object?> json) {
    final allowed = json['tx_allowed'];
    if (json['success'] != true || allowed is! bool) {
      throw const FormatException('Invalid app session response');
    }
    return AppSessionReply._(
      _integer(json, 'expires_at', min: 1),
      allowed,
      json.containsKey('resume_counter')
          ? _integer(json, 'resume_counter', max: 2047)
          : null,
      json.containsKey('issued_through') ? IssuedTags.fromJson(json) : null,
    );
  }
}

/// A v2 installation block has a marker plus the canonical seven-byte
/// payload. Only old replies and persisted queues carry the text prefix.
final _issuedToken = RegExp(r'^(?:MM:)?(2[A-Za-z0-9_-]{9}[AQgw])$');

List<String> compactIssuedTags(List<dynamic> values) {
  final seen = <String>{};
  for (final value in values) {
    final tag =
        value is String ? _issuedToken.firstMatch(value)?.group(1) : null;
    if (tag == null || !seen.add(tag)) {
      throw const FormatException('Invalid or repeated radio tag');
    }
    authDecodeBase64Url(tag.substring(1), length: 7);
  }
  return List<String>.unmodifiable(seen);
}

class IssuedTags {
  IssuedTags._(this.firstCounter, this.issuedThrough, this.tags);

  final int? firstCounter;
  final int issuedThrough;
  final List<String> tags;

  factory IssuedTags.fromJson(Map<String, Object?> json) {
    final limit = _integer(json, 'issued_through', max: 2047);
    final tags = json['tags'];
    if (!json.containsKey('tags') && !json.containsKey('first_counter')) {
      return IssuedTags._(null, limit, const []);
    }
    if (tags is! List || tags.length > 64) {
      throw const FormatException('Invalid issued tag block');
    }
    if (tags.isEmpty &&
        limit == 2047 &&
        json.containsKey('first_counter') &&
        json['first_counter'] == null) {
      return IssuedTags._(null, limit, const []);
    }
    final first = _integer(json, 'first_counter', min: 1, max: 2047);
    if (tags.isEmpty || first + tags.length - 1 != limit) {
      throw const FormatException('Invalid issued tag counters');
    }
    return IssuedTags._(first, limit, compactIssuedTags(tags));
  }
}

final _jsonTokens = RegExp(r'"(?:[^"\\]|\\.)*"|[{}:]', dotAll: true);
final _memberColon = RegExp(r'\s*:');

Map<String, Object?> authJsonObject(String text) {
  final decoded = (jsonDecode(text) as Map).cast<String, Object?>();
  // Dart's JSON decoder collapses duplicate names. Scan the already-validated
  // source and compare the decoded names within each object before signing.
  final objectNames = <Set<String>>[];
  for (final token in _jsonTokens.allMatches(text)) {
    final value = token[0]!;
    if (value == '{') {
      objectNames.add({});
    } else if (value == '}') {
      objectNames.removeLast();
    } else if (value.startsWith('"') &&
        _memberColon.matchAsPrefix(text, token.end) != null) {
      if (!objectNames.last.add(jsonDecode(value) as String)) {
        throw const FormatException('Duplicate signed JSON member');
      }
    }
  }
  return decoded;
}
