import CryptoKit
import DeviceCheck
import Foundation
import Security
#if canImport(Flutter)
import Flutter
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
  var previousSigned = false
}

/// One owner for every engine in this process. Storage and SecKey operations
/// never suspend. Apple calls also take the FIFO lease across suspension.
actor InstallationKeys {
  private let vault: InstallationVault
  private let attest: Attesting
  private let development: Bool
  private let now: () -> Int
  private var signing = [Data: SignedContext]()
  private var pendingApple = [String: AppleRecord]()
  private var occupied = false
  private var waiters = [CheckedContinuation<Void, Never>]()

  init(vault: InstallationVault, attest: Attesting, development: Bool,
       now: @escaping () -> Int = { Int(Date().timeIntervalSince1970) }) {
    self.vault = vault
    self.attest = attest
    self.development = development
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
      try args.fields(base.union(["hash","initial"]))
      guard kind == "apple", let hash = args["hash"] as? Data, let flag = args["initial"] as? NSNumber,
            CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw InstallationFailure.denied }
      return try await appleEvidence(alias: alias, hash: hash, initial: flag.boolValue)
    default: throw InstallationFailure.denied
    }
  }

  private func account(_ site: InstallationSite) throws -> String {
    "state.\(site.environment).\(try vault.installation())"
  }

  private func state(_ site: InstallationSite, _ args: InstallationFields, replace: Bool) throws -> [String:String] {
    let scope: Set<String> = ["audience","environment"]
    try args.fields(replace ? scope.union(["expected_record","record"]) : scope)
    let name = try account(site)
    let existing = try vault.read(name)
    if let existing { _ = try site.validateRecord(existing) }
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
    return ["status": "committed"]
  }

  private func current(_ site: InstallationSite) throws -> InstallationFields? {
    guard let bytes = try vault.read(account(site)) else { return nil }
    return try site.validateRecord(bytes)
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
  private func key(_ alias: String, createFor site: InstallationSite? = nil) throws -> (info: KeyInfo, key: SecKey) {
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
      try requireInstallation(!local)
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
          else { try vault.save(name, data: hash, replacing: false) }
        } else {
          try value.fields(["protocol","action","recording_id","opening_hash","chunks_hash","chunk_count"])
          try requireInstallation(try value.text("action") == "final" &&
            saved?.installationB64 == value.text("opening_hash", length: 32))
          _ = try value.text("chunks_hash", length: 32)
          _ = try value.number("chunk_count", min: 1, max: 8192)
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
          if let state = try current(site) {
            try requireInstallation(try state.text("request_key_alias") == alias)
          }
          pending.previousSigned = true
          context = pending
        } else {
          try requireInstallation(!local && action != "first_binding" && thumbprint == info.thumbprint)
          context = try SignedContext(installation: marker, site: site.audience, purpose: action,
                                      provider: value.text("provider"), expires: value.number("expires_at"),
                                      appleAlias: current(site)?["apple_key_alias"] as? String)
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

  private func acquire() async {
    if !occupied { occupied = true; return }
    await withCheckedContinuation { waiters.append($0) }
  }

  private func release() {
    if waiters.isEmpty { occupied = false } else { waiters.removeFirst().resume() }
  }

  private func appleRecord(_ alias: String, installation: String) throws -> AppleRecord? {
    var stored: AppleRecord?
    if let data = try vault.read(alias) {
      guard let saved = try? JSONDecoder().decode(AppleRecord.self, from: data)
      else { throw InstallationFailure.unavailable }
      stored = saved
    }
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

  private func appleSite(_ site: InstallationSite, alias: String) throws -> String {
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

  func appleEvidence(alias: String, hash: Data, initial: Bool) async throws -> Data {
    await acquire()
    defer { release() }
    guard hash.count == 32, let signed = signing[hash], signed.provider == "app_attest",
          signed.expires > now(), signed.purpose != "rotate" || signed.previousSigned
    else { throw InstallationFailure.denied }
    let site = try InstallationSite(signed.site)
    try requireInstallation(try site.kind(alias) == "apple" && signed.installation == appleSite(site, alias: alias))
    guard signed.appleAlias == alias, let state = try current(site),
          state["apple_key_alias"] as? String == alias,
          var record = try appleRecord(alias, installation: signed.installation),
          state["apple_key_id"] as? String == record.id
    else { throw InstallationFailure.denied }
    let data: Data
    if initial {
      try requireInstallation(signed.purpose == "enroll" || signed.purpose == "rotate")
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
      guard record.hash != nil, signed.purpose != "enroll" || record.hash == hash
      else { throw InstallationFailure.denied }
      data = try await attest.generateAssertion(record.id, clientDataHash: hash)
    }
    try requireInstallation(try signed.expires > now() && signed.installation == appleSite(site, alias: alias)
      && current(site)?["apple_key_id"] as? String == record.id)
    guard !data.isEmpty else { throw InstallationFailure.unavailable }
    return data
  }
}

#if canImport(Flutter)
extension InstallationKeys {
  private static let shared: InstallationKeys? = {
    let bundle = Bundle.main
    guard bundle.bundleIdentifier == "net.meshmapper.app",
          let group = bundle.object(forInfoDictionaryKey: "InstallationAccessGroup") as? String,
          group.range(of: #"^[A-Z0-9]{10}\.net\.meshmapper\.app\z"#, options: .regularExpression) != nil,
          let mode = bundle.object(forInfoDictionaryKey: "AppAttestEnvironment") as? String,
          mode == "production" || mode == "development",
          let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { return nil }
    return InstallationKeys(vault: KeychainInstallationVault(group: group, directory: directory),
                            attest: DCAppAttestService.shared, development: mode == "development")
  }()

  private func requireExistingMarker() throws {
    try vault.requireExistingMarker()
  }

  @MainActor
  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "net.meshmapper.app/installation", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      Task { @MainActor in
        do {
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
          let failure: InstallationFailure
          if let known = error as? InstallationFailure { failure = known }
          else if let device = error as? DCError {
            switch device.code {
            case .featureUnsupported: failure = .unsupported
            case .invalidKey, .invalidInput: failure = .denied
            default: failure = .unavailable
            }
          } else { failure = .unavailable }
          result(FlutterError(code: failure.rawValue, message: nil, details: nil))
        }
      }
    }
  }
}
#endif
