import CryptoKit
import DeviceCheck
import Foundation
import Security
#if canImport(Flutter)
import Flutter
import MarketplaceKit
import UIKit
#endif

protocol InstallationVault {
  func requireExistingMarker() throws
  func installation() throws -> String
  func read(_ name: String) throws -> Data?
  func save(_ name: String, data: Data, replacing: Bool) throws
  func retired() throws -> Data?
  func deleteRetired() throws
  func key(_ tag: String, create: Bool) throws -> SecKey?
}

protocol Attesting {
  var isSupported: Bool { get }
  func generateKey() async throws -> String
  func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data
  func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data
}

extension DCAppAttestService: Attesting {}

struct KeyInfo {
  let alias: String
  let jwk: [String: String]
  let thumbprint: String

  fileprivate init(alias: String, key: SecKey) throws {
    guard let pub = SecKeyCopyPublicKey(key),
          let point = SecKeyCopyExternalRepresentation(pub, nil) as Data?,
          point.count == 65, point.first == 4 else { throw InstallationFailure.unavailable }
    _ = try P256.Signing.PublicKey(x963Representation: point)
    self.alias = alias
    jwk = ["crv": "P-256", "kty": "EC", "x": point[1...32].installationB64,
           "y": point[33...64].installationB64]
    thumbprint = try JSONSerialization.data(withJSONObject: jwk, options: .sortedKeys)
      .installationHash.installationB64
  }
}

private struct AppleReservation: Decodable {
  let reserveApple: String?
}

private struct AppleRecord: Codable {
  let installation: String
  let development: Bool
  let id: String
  var hash: Data?
  var attestation: Data?
}

private struct SignedContext {
  let installation: String
  let site: String
  let purpose: String
  let provider: String
  let expires: Int
  let appleAlias: String?
  let requestAlias: String
  let snapshot: Data
  let revision: UInt64
  let initial: Bool
  var previousSigned = false
}

/// One owner for every engine in this process. Storage and SecKey operations
/// never suspend. Apple calls also take the FIFO lease across suspension.
actor InstallationKeys {
  private let vault: InstallationVault
  private let attest: Attesting
  private let development: Bool
  private let official: Bool
  private let now: () -> Int
  private var revisions = [String: UInt64]()
  private var signing = [Data: SignedContext]()
  private var pendingApple = [String: AppleRecord]()
  private var occupied = false
  private var waiters = [CheckedContinuation<Void, Never>]()

  init(vault: InstallationVault, attest: Attesting, development: Bool, official: Bool,
       now: @escaping () -> Int = { Int(Date().timeIntervalSince1970) }) {
    self.vault = vault
    self.attest = attest
    self.development = development
    self.official = official
    self.now = now
  }

  func handle(_ method: String, arguments: Any?) async throws -> Any {
    if method == "readRetiredDevKey" || method == "deleteRetiredDevKey" {
      try requireInstallation(arguments == nil)
      let data = try vault.retired()
      let old = data.flatMap { String(data: $0, encoding: .utf8) }
      if data != nil && old == nil { throw InstallationFailure.unavailable }
      if method == "deleteRetiredDevKey" {
        if data != nil { try vault.deleteRetired() }
        return ["status": "committed"]
      }
      guard let old else { return ["status": "absent"] }
      return ["status": "present", "nonblank": !installationBlank(old)] as InstallationFields
    }

    guard let args = arguments as? InstallationFields else { throw InstallationFailure.denied }
    let site = try InstallationSite(args.text("audience"))
    try requireInstallation(try site.environment == args.text("environment"))
    if method == "readInstallationState" || method == "replaceInstallationState" {
      return try state(site, args, replace: method == "replaceInstallationState")
    }
    let alias = try args.text("alias")
    let kind = try site.kind(alias)
    let base: Set<String> = ["audience","environment","alias"]
    switch method {
    case "readRequestKey":
      try args.fields(base)
      try requireInstallation(kind == "request")
      return ["alias": alias, "jwk": try key(alias, reading: site).info.jwk] as InstallationFields
    case "createRequestKey", "createRecordingKey":
      try args.fields(base)
      try requireInstallation(kind == (method == "createRequestKey" ? "request" : "recording"))
      let info = try kind == "request"
        ? createRequestKey(audience: site.audience, alias: alias)
        : key(alias, createFor: site).info
      return ["alias": alias, "jwk": info.jwk] as InstallationFields
    case "sign":
      try args.fields(base.union(["bytes","purpose"]))
      guard kind != "apple", let bytes = args["bytes"] as? Data, (1...8192).contains(bytes.count)
      else { throw InstallationFailure.denied }
      return try sign(alias, site: site, local: kind == "recording", purpose: args.text("purpose"), bytes: bytes)
    case "createAppleKey":
      try args.fields(base)
      try requireInstallation(kind == "apple")
      let record = try await createAppleKey(alias: alias, site: site)
      return ["alias": alias, "apple_key_id": record.id]
    case "appleEvidence":
      try args.fields(base.union(["hash","initial"]), optional: ["apple_key_id"])
      guard kind == "apple", let hash = args["hash"] as? Data, let flag = args["initial"] as? NSNumber,
            CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw InstallationFailure.denied }
      let expected = args["apple_key_id"] == nil ? nil : try args.text("apple_key_id")
      return try await appleEvidence(alias: alias, hash: hash, initial: flag.boolValue, expected: expected)
    default: throw InstallationFailure.denied
    }
  }

  // Dev accepts both App Attest environments. Keep the first identity and its
  // recovery witness in place. Only a validated key from the other environment
  // permits a separate enrollment. TestFlight and App Store share one identity.
  private func checkpoint(_ site: InstallationSite) throws
    -> (account: String, bytes: Data?, state: InstallationFields?) {
    let marker = try vault.installation()
    let base = "state.\(site.environment).\(marker)"
    let separate = base + (development ? ".development" : ".production")
    let split = official && site.environment == "dev"
    let scoped = split ? try vault.read(separate) : nil
    guard let bytes = try scoped ?? vault.read(base) else { return (base, nil, nil) }
    let state = try site.validateRecord(bytes)
    if split, let state, let isDevelopment = try usesDevelopmentKey(state, site: site, marker: marker),
       isDevelopment != development {
      try requireInstallation(scoped == nil)
      return (separate, nil, nil)
    }
    return (scoped == nil ? base : separate, bytes, state)
  }

  private func usesDevelopmentKey(_ state: InstallationFields, site: InstallationSite,
                                  marker: String) throws -> Bool? {
    if let alias = state["apple_key_alias"] as? String {
      guard let saved = try storedAppleRecord(alias, installation: marker),
            saved.id == state["apple_key_id"] as? String else { throw InstallationFailure.denied }
      return saved.development
    }
    // Keychain may have committed the key just before the app stopped, while
    // the coordinator still has only its reserved alias in the journal.
    guard state["provider"] as? String == "app_attest", state["install_id"] == nil,
          let op = state["pending_operation"] as? InstallationFields, op["action"] as? String == "create",
          let journal = state["journal"] as? String else { return nil }
    let fields = try JSONDecoder().decode(AppleReservation.self, from: Data(journal.utf8))
    guard let alias = fields.reserveApple else { return nil }
    try requireInstallation(try site.kind(alias) == "apple")
    return try storedAppleRecord(alias, installation: marker)?.development
  }

  private func state(_ site: InstallationSite, _ args: InstallationFields, replace: Bool) throws -> [String:String] {
    let scope: Set<String> = ["audience","environment"]
    try args.fields(replace ? scope.union(["expected_record","record"]) : scope)
    let (name, existing, _) = try checkpoint(site)
    if !replace {
      guard let existing else { return ["status": "absent"] }
      return ["status": "present", "record": String(decoding: existing, as: UTF8.self)]
    }
    let expected = args["expected_record"] is NSNull ? nil : Data(try args.text("expected_record").utf8)
    guard existing == expected else { return ["status": "conflict"] }
    let replacement = Data(try args.text("record").utf8)
    if let record = try site.validateRecord(replacement), let apple = record["apple_key_alias"] as? String {
      let saved = try appleRecord(apple, installation: vault.installation())
      try requireInstallation(try saved?.id == record.text("apple_key_id"))
    }
    try vault.save(name, data: replacement, replacing: existing != nil)
    revisions[site.environment, default: 0] &+= 1
    return ["status": "committed"]
  }

  private func current(_ site: InstallationSite) throws -> InstallationFields? {
    try checkpoint(site).state
  }

  func createRequestKey(audience: String, alias: String? = nil) throws -> KeyInfo {
    let site = try InstallationSite(audience)
    if let alias {
      try requireInstallation(try site.kind(alias) == "request")
      return try key(alias, createFor: site).info
    }
    var random = Data(count: 16)
    let status = random.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
    guard status == errSecSuccess else { throw InstallationFailure.unavailable }
    let alias = "net.meshmapper.app.installation.v1.\(site.environment).request.\(random.installationB64)"
    return try key(alias, createFor: site).info
  }

  // A durable witness distinguishes key loss from a creation interrupted after
  // the system stored the key. Never regenerate a confirmed alias in place.
  private func key(_ alias: String, createFor site: InstallationSite? = nil,
                   reading: InstallationSite? = nil) throws -> (info: KeyInfo, key: SecKey) {
    let marker = try vault.installation()
    let tag = marker + "." + alias
    let witness = try vault.read(alias)
    var privateKey = try vault.key(tag, create: false)
    if privateKey == nil, let site, witness == nil {
      if let state = try current(site), state["request_key_alias"] as? String == alias {
        try requireInstallation(state["install_id"] == nil && state["request_id"] == nil &&
          state["approval_id"] == nil && state["apple_key_alias"] == nil)
      }
      privateKey = try vault.key(tag, create: true)
    }
    if privateKey == nil, let reading, let state = try current(reading),
       state["request_key_alias"] as? String == alias,
       state["install_id"] != nil || state["request_id"] != nil {
      throw InstallationFailure.missing
    }
    guard let privateKey else { throw InstallationFailure.denied }
    let info = try KeyInfo(alias: alias, key: privateKey)
    let expected = Data((marker + "." + info.thumbprint).utf8)
    if let witness {
      try requireInstallation(witness == expected)
    } else {
      try requireInstallation(site != nil)
      try vault.save(alias, data: expected, replacing: false)
    }
    return (info, privateKey)
  }

  private func sign(_ alias: String, site: InstallationSite, local: Bool, purpose: String,
                    bytes: Data) throws -> Data {
    let (info, privateKey) = try key(alias)
    let hash = bytes.installationHash
    var context: SignedContext?
    if purpose == "request_proof" {
      guard !local, let state = try current(site), state["install_id"] != nil,
            state["request_key_alias"] as? String == alias else { throw InstallationFailure.denied }
      try site.validateProof(bytes, jwk: info.jwk)
    } else {
      let value = try site.control(bytes)
      switch purpose {
      case "recording_open", "recording_final":
        // The final has no audience. Bind its opening digest to this alias
        // durably so even after a restart it cannot cross keys or sites.
        let id = try value.text("recording_id", length: 16)
        let name = "opening.\(alias).\(id)"
        let saved = try vault.read(name)
        if purpose == "recording_open" {
          try site.validateOpening(value, local: local, thumbprint: info.thumbprint)
          if let saved { try requireInstallation(saved == hash) }
          else {
            if local {
              try requireInstallation(try current(site)?["install_id"] == nil)
            } else {
              guard let state = try current(site), state["install_id"] != nil,
                    state["request_key_alias"] as? String == alias else { throw InstallationFailure.denied }
            }
            try vault.save(name, data: hash, replacing: false)
          }
        } else {
          try value.fields(["protocol","action","recording_id","opening_hash","chunks_hash","chunk_count"])
          try requireInstallation(try value.text("action") == "final" &&
            saved?.installationB64 == value.text("opening_hash", length: 32))
          _ = try value.text("chunks_hash", length: 32)
          _ = try value.number("chunk_count", min: 1, max: 8192)
          let finalName = "final.\(alias).\(id)"
          if let prior = try vault.read(finalName) { try requireInstallation(prior == hash) }
          else { try vault.save(finalName, data: hash, replacing: false) }
        }
      case "enrollment", "rotation_previous", "first_binding":
        try site.validateChallenge(value, now: now())
        let thumbprint = try value.text("request_key_thumbprint")
        let action = try value.text("purpose")
        let marker = try vault.installation()
        if purpose == "first_binding" {
          guard local, action == "first_binding", let state = try current(site),
                state["install_id"] as? String == value["install_id_or_empty"] as? String,
                state["provider"] as? String == value["provider"] as? String,
                try state.number("generation") == value.number("generation"),
                try key(state.text("request_key_alias")).info.thumbprint == thumbprint
          else { throw InstallationFailure.denied }
        } else if purpose == "rotation_previous" {
          guard !local, action == "rotate", thumbprint != info.thumbprint,
                var pending = signing[hash], pending.installation == marker
          else { throw InstallationFailure.denied }
          let state = try boundState(pending, site: site)
          try requireInstallation(try state.text("request_key_alias") == alias && state["install_id"] != nil)
          pending.previousSigned = true
          context = pending
        } else {
          try requireInstallation(!local && action != "first_binding" && thumbprint == info.thumbprint)
          context = try exchange(site, marker: marker, alias: alias, value: value)
        }
      default: throw InstallationFailure.denied
      }
    }
    var error: Unmanaged<CFError>?
    guard let der = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256,
                                          bytes as CFData, &error) as Data? else {
      throw installationError(error?.takeRetainedValue())
    }
    let raw = try P256.Signing.ECDSASignature(derRepresentation: der).rawRepresentation
    if let context {
      signing = signing.filter { $0.value.expires > now() }
      if signing.count >= 32 && signing[hash] == nil { throw InstallationFailure.unavailable }
      signing[hash] = context
    }
    return raw
  }

  // Pin the complete checkpoint, including both key roles, before the first
  // Apple call. A rotate recovery uses the proposed key but keeps the old
  // key current until the server confirms the new generation.
  private func exchange(_ site: InstallationSite, marker: String, alias: String,
                        value: InstallationFields) throws -> SignedContext {
    let purpose = try value.text("purpose")
    let provider = try value.text("provider")
    let saved = try checkpoint(site)
    guard let bytes = saved.bytes, let state = saved.state,
          let original = state["pending_operation"] as? InstallationFields,
          (state["install_id"] as? String ?? "") == value["install_id_or_empty"] as? String
    else { throw InstallationFailure.denied }
    let recovering = purpose == "recover"
    let operation: InstallationFields
    if recovering {
      guard let recovery = state["recovery_operation"] as? InstallationFields,
            recovery["prior_approval_id"] as? String ==
              (original["approval_id"] ?? original["request_id"]) as? String else { throw InstallationFailure.denied }
      operation = recovery
    } else {
      try requireInstallation(state["recovery_operation"] == nil)
      operation = original
    }
    let canonical = try JSONSerialization.data(withJSONObject: operation, options: [.sortedKeys, .withoutEscapingSlashes])
    try requireInstallation(try value.text("operation_hash") == canonical.installationHash.installationB64)
    let role = try original.text("action")
    let generation = try state.number("generation")
    let challenged = try value.number("generation")
    let currentAlias = try state.text("request_key_alias")
    try requireInstallation(challenged >= generation)
    if let reference = original["approval_id"] as? String {
      try requireInstallation(reference == (state["approval_id"] ?? state["request_id"]) as? String)
    }
    if let reference = original["request_id"] as? String {
      try requireInstallation(reference == state["request_id"] as? String)
    }
    var initial = false
    switch role {
    case "create":
      try requireInstallation(try (purpose == "enroll" || recovering) && generation == 0 &&
        alias == currentAlias && provider == "app_attest" && provider == state.text("provider"))
      initial = !recovering
    case "refresh":
      // A server-side revoke and restore advances generation without rotating K.
      try requireInstallation(try (purpose == "renew" || recovering) && generation > 0 &&
        challenged >= generation && alias == currentAlias && provider == state.text("provider") &&
        (original["approval_id"] != nil) == (provider == "portal"))
    case "authorize", "reauthorize", "replace", "collect":
      let purposes = ["authorize": "portal_consent", "reauthorize": "portal_reauth",
                      "replace": "portal_replace", "collect": "collect"]
      try requireInstallation((purpose == purposes[role] || recovering) && alias == currentAlias &&
        provider == "portal" && (role != "reauthorize" || (generation > 0) == (original["approval_id"] != nil)))
    case "rotate":
      try requireInstallation(try (purpose == "rotate" || recovering) && generation > 0 &&
        state.text("proposed_request_key_alias") == alias)
      // Recovery proves the proposed key against the original operation ID.
      // A committed rotation may already have retired the previous key.
      if !recovering {
        try requireInstallation(try key(currentAlias).info.thumbprint == original.text("old_key_thumbprint"))
      }
      if provider == "app_attest" {
        try requireInstallation(original["approval_id"] == nil)
        initial = !recovering && original["apple_attestation"] != nil
      } else {
        try requireInstallation(try state.text("provider") == "portal" &&
          state.text("approval_id") == original.text("approval_id"))
      }
    default: throw InstallationFailure.denied
    }
    let apple = state["apple_key_alias"] as? String
    if provider == "app_attest" {
      guard let apple else { throw InstallationFailure.denied }
      try requireInstallation(try appleSite(site, alias: apple) == marker)
    }
    // Preserve the generation actually signed, even when restoration
    // advanced it beyond the last confirmed installation snapshot.
    let witness = "operation." + saved.account
    let inputs = try [marker, currentAlias, alias, provider, value.text("requested_scope"),
      value.text("install_id_or_empty"), apple ?? "", original.text("op_id")]
    let digest = try (JSONSerialization.data(withJSONObject: original, options: .sortedKeys) + JSONEncoder().encode(inputs)).installationHash.installationB64
    let previous = try vault.read(witness)
    let prefix = digest + "."
    if recovering {
      guard let previous, let saved = String(data: previous, encoding: .utf8), saved.hasPrefix(prefix),
            let signed = Int(saved.dropFirst(prefix.count)) else { throw InstallationFailure.denied }
      let advance = signed > 0 && ["rotate", "authorize", "replace"].contains(role)
      try requireInstallation(challenged == signed || (advance && challenged == signed + 1))
    } else {
      let data = Data((prefix + String(challenged)).utf8)
      if let previous, String(decoding: previous, as: UTF8.self).hasPrefix(prefix) {
        try requireInstallation(data == previous)
      } else {
        try vault.save(witness, data: data, replacing: previous != nil)
      }
    }
    return try SignedContext(installation: marker, site: site.audience, purpose: purpose,
      provider: provider, expires: value.number("expires_at"), appleAlias: apple, requestAlias: alias,
      snapshot: bytes.installationHash, revision: revisions[site.environment, default: 0], initial: initial)
  }

  private func boundState(_ signed: SignedContext, site: InstallationSite) throws -> InstallationFields {
    guard signed.revision == revisions[site.environment, default: 0],
          try vault.installation() == signed.installation else { throw InstallationFailure.denied }
    let saved = try checkpoint(site)
    guard saved.bytes?.installationHash == signed.snapshot, let state = saved.state,
          (state["proposed_request_key_alias"] ?? state["request_key_alias"]) as? String == signed.requestAlias
    else { throw InstallationFailure.denied }
    return state
  }

  private func acquire() async {
    if !occupied { occupied = true; return }
    await withCheckedContinuation { waiters.append($0) }
  }

  private func release() {
    if waiters.isEmpty { occupied = false } else { waiters.removeFirst().resume() }
  }

  private func storedAppleRecord(_ alias: String, installation: String) throws -> AppleRecord? {
    guard let data = try vault.read(alias) else { return nil }
    guard let saved = try? JSONDecoder().decode(AppleRecord.self, from: data)
    else { throw InstallationFailure.unavailable }
    try requireInstallation(saved.installation == installation && validAppleID(saved.id) &&
      (saved.hash == nil) == (saved.attestation == nil))
    return saved
  }

  private func appleRecord(_ alias: String, installation: String) throws -> AppleRecord? {
    let stored = try storedAppleRecord(alias, installation: installation)
    guard let record = pendingApple[alias] ?? stored else { return nil }
    try requireInstallation(record.installation == installation && record.development == development &&
      validAppleID(record.id) && (record.hash == nil) == (record.attestation == nil))
    if pendingApple[alias] != nil {
      if let stored {
        try requireInstallation(stored.id == record.id && stored.installation == installation &&
          (stored.hash == nil || stored.hash == record.hash))
      }
      try saveApple(record, alias: alias, replacing: stored != nil)
    }
    return record
  }

  private func saveApple(_ value: AppleRecord, alias: String, replacing: Bool) throws {
    // An Apple operation may succeed before Keychain acknowledges the write.
    // Retry just the save while this process still has the one-time result.
    pendingApple[alias] = value
    try vault.save(alias, data: JSONEncoder().encode(value), replacing: replacing)
    pendingApple[alias] = nil
  }

  // The two definitive answers: this build is not the official app, or the
  // device reports that it has no App Attest. Both hold for every attempt.
  private func appleSite(_ site: InstallationSite, alias: String) throws -> String {
    guard official else { throw InstallationFailure.unsupported }
    try requireInstallation(!development || site.environment == "dev")
    let marker = try vault.installation()
    guard attest.isSupported else { throw InstallationFailure.unsupported }
    if let existing = try current(site)?["apple_key_alias"] as? String {
      try requireInstallation(alias == existing)
    }
    return marker
  }

  private func createAppleKey(alias: String, site: InstallationSite) async throws -> AppleRecord {
    await acquire()
    defer { release() }
    let marker = try appleSite(site, alias: alias)
    let confirmed = try current(site)?["apple_key_id"] as? String
    if let saved = try appleRecord(alias, installation: marker) {
      try requireInstallation(confirmed == nil || confirmed == saved.id)
      return saved
    }
    try requireInstallation(confirmed == nil)
    let id = try await attest.generateKey()
    guard validAppleID(id) else { throw InstallationFailure.unavailable }
    let record = AppleRecord(installation: marker, development: development, id: id)
    try saveApple(record, alias: alias, replacing: false)
    try requireInstallation(try marker == appleSite(site, alias: alias))
    return record
  }

  func appleEvidence(alias: String, hash: Data, initial: Bool, expected: String? = nil) async throws -> Data {
    await acquire()
    defer { release() }
    guard hash.count == 32, let signed = signing[hash], signed.provider == "app_attest",
          signed.expires > now(), signed.purpose != "rotate" || signed.previousSigned
    else { throw InstallationFailure.denied }
    let site = try InstallationSite(signed.site)
    try requireInstallation(try site.kind(alias) == "apple" && signed.installation == appleSite(site, alias: alias))
    let state = try boundState(signed, site: site)
    guard signed.appleAlias == alias, state["apple_key_alias"] as? String == alias,
          var record = try appleRecord(alias, installation: signed.installation),
          state["apple_key_id"] as? String == record.id, expected == nil || expected == record.id
    else { throw InstallationFailure.denied }
    let data: Data
    if initial {
      try requireInstallation(signed.initial)
      if let cached = record.attestation {
        try requireInstallation(record.hash == hash)
        return cached
      }
      data = try await attest.attestKey(record.id, clientDataHash: hash)
      guard !data.isEmpty else { throw InstallationFailure.unavailable }
      record.hash = hash
      record.attestation = data
      try saveApple(record, alias: alias, replacing: true)
    } else {
      guard record.hash != nil, !signed.initial || record.hash == hash
      else { throw InstallationFailure.denied }
      data = try await attest.generateAssertion(record.id, clientDataHash: hash)
    }
    _ = try boundState(signed, site: site)
    try requireInstallation(try signed.expires > now() &&
      appleRecord(alias, installation: signed.installation)?.id == record.id)
    guard !data.isEmpty else { throw InstallationFailure.unavailable }
    return data
  }
}

extension InstallationFailure {
  /// The code the channel reports for an error. "unsupported" is never derived
  /// from one, not even from an App Attest error that claims it: only the
  /// checks in appleSite name it, from the device flag and the build identity.
  init(reporting error: Error) {
    if let known = error as? InstallationFailure { self = known }
    else if let device = error as? DCError {
      switch device.code {
      case .invalidKey, .invalidInput: self = .denied
      default: self = .unavailable
      }
    } else { self = .unavailable }
  }
}

#if canImport(Flutter)
extension InstallationKeys {
  private static let shared: InstallationKeys? = {
    let bundle = Bundle.main
    #if targetEnvironment(simulator)
    let simulator = true
    #else
    let simulator = false
    #endif
    guard let identifier = bundle.bundleIdentifier,
          let group = bundle.object(forInfoDictionaryKey: "InstallationAccessGroup") as? String,
          let config = try? InstallationConfiguration(bundle: identifier, group: group,
            mode: bundle.object(forInfoDictionaryKey: "AppAttestEnvironment") as? String, simulator: simulator),
          let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { return nil }
    return InstallationKeys(vault: KeychainInstallationVault(group: config.group, directory: directory),
                            attest: DCAppAttestService.shared, development: config.development,
                            official: config.official)
  }()

  private func requireExistingMarker() throws {
    try vault.requireExistingMarker()
  }

  @MainActor
  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "net.meshmapper.app/installation", binaryMessenger: messenger)
    // The distributor can change across launches. This hint is independent
    // of the installation keys and never enters the signed App Attest proof.
    let distribution = Task.detached { () -> String? in
      guard #available(iOS 17.4, *), let source = try? await AppDistributor.current else { return nil }
      switch source {
      case .testFlight: return "testflight"
      case .appStore: return "app_store"
      default: return nil
      }
    }
    channel.setMethodCallHandler { call, result in
      Task { @MainActor in
        do {
          if call.method == "appleDistribution" {
            result(await distribution.value)
            return
          }
          guard let shared else { throw InstallationFailure.unavailable }
          // After first unlock the device can lock again during a drive.
          // The protected marker remains readable then, even in background.
          if !UIApplication.shared.isProtectedDataAvailable {
            try await shared.requireExistingMarker()
          }
          let arguments = (call.arguments as? InstallationFields)?.mapValues {
            ($0 as? FlutterStandardTypedData)?.data ?? $0
          }
          if call.arguments != nil && arguments == nil { throw InstallationFailure.denied }
          let reply = try await shared.handle(call.method, arguments: arguments)
          if let data = reply as? Data { result(FlutterStandardTypedData(bytes: data)) }
          else { result(reply) }
        } catch {
          let failure = InstallationFailure(reporting: error)
          result(FlutterError(code: failure.rawValue, message: nil, details: nil))
        }
      }
    }
  }
}
#endif
