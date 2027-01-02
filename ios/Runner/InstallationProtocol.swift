import CryptoKit
import Foundation

typealias InstallationFields = [String: Any]

enum InstallationFailure: String, Error {
  case unavailable, unsupported, denied, locked, missing
}

func requireInstallation(_ condition: Bool) throws {
  guard condition else { throw InstallationFailure.denied }
}

extension Data {
  var installationB64: String {
    base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  var installationHash: Data { Data(SHA256.hash(data: self)) }
}

private func decode(_ value: String) throws -> Data {
  let padded = value.replacingOccurrences(of: "-", with: "+")
    .replacingOccurrences(of: "_", with: "/") + String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)
  guard !value.isEmpty, let bytes = Data(base64Encoded: padded), bytes.installationB64 == value
  else { throw InstallationFailure.denied }
  return bytes
}

func validAppleID(_ value: String) -> Bool {
  guard let bytes = Data(base64Encoded: value) else { return false }
  return bytes.count == 32 && bytes.base64EncodedString() == value
}

// Match Dart String.trim, including the zero width no-break space.
func installationBlank(_ value: String) -> Bool {
  value.unicodeScalars.allSatisfy { $0.properties.isWhitespace || $0.value == 0xfeff }
}

struct InstallationSite {
  let audience: String
  let environment: String

  init(_ audience: String) throws {
    switch audience {
    case "https://meshmapper.net": environment = "live"
    case "https://dev.meshmapper.net": environment = "dev"
    default: throw InstallationFailure.denied
    }
    self.audience = audience
  }

  func kind(_ alias: String) throws -> String {
    let prefix = "net.meshmapper.app.installation.v1.\(environment)."
    let parts = alias.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
    guard alias.hasPrefix(prefix), parts.count == 2, ["request", "recording", "apple"].contains(parts[0]),
          try decode(String(parts[1])).count == 16 else { throw InstallationFailure.denied }
    return String(parts[0])
  }
}

extension Dictionary where Key == String, Value == Any {
  func fields(_ required: Set<String>, optional: Set<String> = []) throws {
    let names = Set(keys)
    try requireInstallation(required.isSubset(of: names) && names.isSubset(of: required.union(optional)))
  }

  func text(_ name: String, length: Int? = nil) throws -> String {
    guard let value = self[name] as? String else { throw InstallationFailure.denied }
    if let length { try requireInstallation(try decode(value).count == length) }
    return value
  }

  func number(_ name: String, min: Int = 0, max: Int = 9007199254740991) throws -> Int {
    guard let value = self[name] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
          ["q", "i", "s", "l"].contains(String(cString: value.objCType)),
          (min...max).contains(value.intValue) else { throw InstallationFailure.denied }
    return value.intValue
  }
}

/// Foundation resolves duplicate object names and accepts trailing commas.
/// Check the original tokens too, including escaped names in nested objects.
private func object(_ bytes: Data, canonical: Bool = false) throws -> InstallationFields {
  guard bytes.first == 123 || (!canonical && !bytes.starts(with: [239,187,191])),
        !bytes.contains(0), let text = String(data: bytes, encoding: .utf8),
        let value = try? JSONSerialization.jsonObject(with: bytes) as? InstallationFields
  else { throw InstallationFailure.denied }
  if canonical {
    let encoded = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    try requireInstallation(encoded == bytes)
    return value
  }
  var seen = [Set<String>]()
  let tokens = try NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*"\s*:?|[{}]|,\s*[}\]]"#)
  let input = text as NSString
  for match in tokens.matches(in: text, range: NSRange(location: 0, length: input.length)) {
    let token = input.substring(with: match.range)
    if token == "{" {
      seen.append([])
    } else if token == "}" {
      try requireInstallation(seen.popLast() != nil)
    } else if token.hasPrefix(",") {
      throw InstallationFailure.denied
    } else if token.hasSuffix(":") {
      guard !seen.isEmpty,
            let key = try? JSONDecoder().decode(String.self, from: Data(token.dropLast().utf8)),
            seen[seen.count - 1].insert(key).inserted else { throw InstallationFailure.denied }
    }
  }
  try requireInstallation(seen.isEmpty)
  return value
}

private let operationInputs: [String: (Set<String>, Set<String>)] = [
  "create": ([], []), "refresh": ([], ["approval_id"]),
  "recover": (["original_op_id"], ["prior_approval_id"]),
  "rotate": (["old_key_thumbprint"], ["approval_id", "consent_id", "apple_attestation"]),
  "authorize": (["consent_id"], []), "reauthorize": (["consent_id"], ["approval_id", "request_id"]),
  "replace": (["approval_id", "consent_id"], []), "collect": (["request_id"], []),
  "bind": (["recording_id", "manifest_hash", "recording_key_thumbprint"], []),
]

extension InstallationSite {
  /// Validate both the stored and proposed v1 records before a compare-and-replace.
  func validateRecord(_ data: Data) throws -> InstallationFields? {
    try requireInstallation(data.count <= 196608)
    let envelope = try object(data)
    try envelope.fields(["version", "environment", "audience", "installation"])
    try requireInstallation(try envelope.number("version") == 1 &&
      envelope["environment"] as? String == environment && envelope["audience"] as? String == audience)
    if envelope["installation"] is NSNull { return nil }
    guard let state = envelope["installation"] as? InstallationFields else { throw InstallationFailure.denied }
    try state.fields(["request_key_alias", "provider", "generation"],
                     optional: ["install_id", "request_id", "approval_id", "apple_key_alias",
                                "apple_key_id", "pending_operation", "proposed_request_key_alias",
                                "recovery_operation", "journal"])
    if state["journal"] != nil { _ = try state.text("journal") }
    try requireInstallation(try kind(state.text("request_key_alias")) == "request" &&
      ["portal", "app_attest"].contains(state.text("provider")) &&
      (state.number("generation") > 0) == (state["install_id"] != nil))
    for id in ["install_id", "request_id", "approval_id"] where state[id] != nil {
      _ = try state.text(id, length: 16)
    }
    if state["apple_key_alias"] != nil || state["apple_key_id"] != nil {
      try requireInstallation(try kind(state.text("apple_key_alias")) == "apple" &&
        validAppleID(state.text("apple_key_id")))
    }
    for name in ["pending_operation", "recovery_operation"] {
      guard let pending = state[name] else { continue }
      guard let op = pending as? InstallationFields, let action = op["action"] as? String,
            let (required, optional) = operationInputs[action],
            op["environment"] as? String == environment, op["platform"] as? String == "ios"
      else { throw InstallationFailure.denied }
      try op.fields(required.union(["environment","platform","action","op_id"]), optional: optional)
      for name in required.union(optional).union(["op_id"]) where op[name] != nil {
        if name == "apple_attestation" {
          try requireInstallation(op[name] as? String == "initial")
        } else {
          _ = try op.text(name, length: name.hasSuffix("thumbprint") || name == "manifest_hash" ? 32 : 16)
        }
      }
      let approval = op["approval_id"] != nil
      if action == "reauthorize" { try requireInstallation(approval != (op["request_id"] != nil)) }
      if action == "rotate" {
        try requireInstallation(approval == (op["consent_id"] != nil) && (!approval || op["apple_attestation"] == nil))
      }
    }
    let op = state["pending_operation"] as? InstallationFields
    if state["proposed_request_key_alias"] != nil {
      let proposed = try state.text("proposed_request_key_alias")
      try requireInstallation(try kind(proposed) == "request" && proposed != state.text("request_key_alias")
        && state["install_id"] != nil && op?["action"] as? String == "rotate")
    }
    if let recovery = state["recovery_operation"] as? InstallationFields {
      guard let op, op["action"] as? String != "recover", recovery["action"] as? String == "recover",
            try recovery.text("original_op_id") == op.text("op_id"),
            try recovery.text("op_id") != op.text("op_id"),
            op["action"] as? String != "rotate" || state["proposed_request_key_alias"] != nil
      else { throw InstallationFailure.denied }
    }
    return state
  }

  func control(_ data: Data) throws -> InstallationFields {
    let value = try object(data, canonical: true)
    try requireInstallation(value["protocol"] as? String == "mm-app-v1")
    return value
  }

  func validateChallenge(_ value: InstallationFields, now: Int) throws {
    try value.fields(["protocol", "audience", "purpose", "provider", "requested_scope", "challenge_id",
                      "nonce", "expires_at", "generation", "install_id_or_empty", "operation_hash",
                      "request_key_thumbprint"])
    try requireInstallation(try value.text("audience") == audience && value.number("expires_at") > now)
    _ = try value.text("challenge_id", length: 16)
    for name in ["nonce", "operation_hash", "request_key_thumbprint"] { _ = try value.text(name, length: 32) }
    let install = try value.text("install_id_or_empty")
    if !install.isEmpty { _ = try value.text("install_id_or_empty", length: 16) }
    try requireInstallation(try (value.number("generation") == 0) == install.isEmpty)
    let scopes = try value.text("requested_scope")
    let allowed = ["mapping","device.report","repeater.mine","repeater.neighbours",
                   "repeater.claim","repeater.unclaim","debug.upload"]
    let requested = Set(scopes.components(separatedBy: " "))
    try requireInstallation(!scopes.isEmpty && allowed.filter(requested.contains).joined(separator: " ") == scopes)
    let provider = try value.text("provider")
    try requireInstallation(provider == "app_attest" || provider == "portal")
    switch try value.text("purpose") {
    case "enroll": try requireInstallation(provider == "app_attest" && install.isEmpty)
    case "rotate", "renew": try requireInstallation(!install.isEmpty)
    case "recover": break
    case "first_binding": try requireInstallation(!install.isEmpty && scopes == "mapping")
    case "portal_consent", "portal_reauth", "portal_replace", "collect":
      try requireInstallation(provider == "portal")
    default: throw InstallationFailure.denied
    }
  }

  func validateProof(_ bytes: Data, jwk: [String: String]) throws {
    let parts = String(decoding: bytes, as: UTF8.self).components(separatedBy: ".")
    try requireInstallation(parts.count == 2)
    let header = try object(decode(parts[0]))
    let claims = try object(decode(parts[1]))
    try header.fields(["typ", "alg", "jwk"])
    try claims.fields(["htu","htm","iat","jti","ath","query_hash","body_hash","op_id"])
    try requireInstallation(header["typ"] as? String == "dpop+jwt" && header["alg"] as? String == "ES256"
      && header["jwk"] as? [String:String] == jwk && claims["htm"] as? String == "POST")
    let paths = ["/wardrive-api.php/devices", "/wardrive-api.php/auth",
                 "/wardrive-api.php/wardrive", "/wardrive-api.php/repeater",
                 "/debug/submitdebug.php/support-ticket", "/debug/submitdebug.php/request-upload",
                 "/debug/submitdebug.php/upload/", "/debug/submitdebug.php/upload-complete"]
    let target = try claims.text("htu")
    try requireInstallation(paths.contains { audience + $0 == target })
    let query = try claims.text("query_hash", length: 32)
    try requireInstallation((query != Data().installationHash.installationB64) == target.hasSuffix("/upload/"))
    _ = try claims.number("iat", min: 1)
    for name in ["ath","body_hash"] { _ = try claims.text(name, length: 32) }
    for name in ["op_id","jti"] { _ = try claims.text(name, length: 16) }
  }

  func validateOpening(_ value: InstallationFields, local: Bool, thumbprint: String) throws {
    let limits = ["who": 80, "model": 100, "power": 32, "radio_freq": 40]
    try value.fields(["protocol","action","kind","audience","environment","recording_id","started_at",
                      "public_key","ver","thumbprint"], optional: Set(limits.keys).union(["power_dbm"]))
    try requireInstallation(try value.text("action") == "open" && value.text("audience") == audience &&
      value.text("environment") == environment && value.text("kind") == (local ? "local" : "registered")
      && value.text("thumbprint") == thumbprint)
    _ = try value.text("recording_id", length: 16)
    _ = try value.number("started_at", min: 1)
    let version = try value.text("ver")
    let radio = try value.text("public_key")
    try requireInstallation(!installationBlank(version) && version.utf8.count <= 40 &&
      radio.utf8.count == 64 && radio.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) })
    for (field, limit) in limits where value[field] != nil {
      let string = try value.text(field)
      try requireInstallation(string.utf8.count <= limit)
      if field == "radio_freq" {
        try requireInstallation(string.range(of: #"^[0-9][0-9.,]{0,39}\z"#, options: .regularExpression) != nil)
      }
    }
    if let dbm = value["power_dbm"] as? String {
      try requireInstallation((-30 ... -1).contains { String($0) == dbm })
    } else if value["power_dbm"] != nil {
      _ = try value.number("power_dbm", max: 50)
    }
  }
}
