import CryptoKit
import DeviceCheck
import Security
import XCTest
@testable import Runner

private final class MemoryVault: InstallationVault {
  var records = [String: Data]()
  var keys = [String: SecKey]()
  var legacy: Data?
  var locked = false
  var failWrites = false
  var marker = "first"

  func requireExistingMarker() throws { _ = try installation() }

  func installation() throws -> String {
    if locked { throw InstallationFailure.locked }
    return marker
  }

  func read(_ name: String) throws -> Data? {
    if locked { throw InstallationFailure.locked }
    return records[name]
  }

  func save(_ name: String, data: Data, replacing: Bool) throws {
    if failWrites || (records[name] != nil) != replacing { throw InstallationFailure.unavailable }
    records[name] = data
  }

  func retired() throws -> Data? {
    if locked { throw InstallationFailure.locked }
    return legacy
  }

  func deleteRetired() throws {
    if failWrites { throw InstallationFailure.unavailable }
    legacy = nil
  }

  func key(_ tag: String, create: Bool) throws -> SecKey? {
    if !create { return keys[tag] }
    XCTAssertNil(keys[tag])
    // Ephemeral software key. No device key, Keychain or provisioning access.
    let parameters: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
    ]
    keys[tag] = SecKeyCreateRandomKey(parameters as CFDictionary, nil)
    return keys[tag]
  }
}

private final class MockAttest: Attesting {
  var isSupported = true
  var generated = 0
  var attested = 0
  var counter = 0
  var failOnce = false
  var onAttest: (() async throws -> Void)?
  var onAssertion: (() async throws -> Void)?
  var busy = false
  var expectedHash = Data()
  var refusal: Error?
  var id: String { Data(repeating: UInt8(generated), count: 32).base64EncodedString() }

  func generateKey() async throws -> String {
    if let refusal { throw refusal }
    generated += 1
    try await Task.sleep(nanoseconds: 1_000_000)
    return id
  }

  func attestKey(_ keyId: String, clientDataHash hash: Data) async throws -> Data {
    XCTAssertEqual(keyId, id)
    XCTAssertEqual(hash, expectedHash)
    try await onAttest?()
    attested += 1
    if failOnce {
      failOnce = false
      throw InstallationFailure.unavailable
    }
    return Data([7])
  }

  func generateAssertion(_ keyId: String, clientDataHash hash: Data) async throws -> Data {
    XCTAssertEqual(keyId, id)
    XCTAssertEqual(hash, expectedHash)
    XCTAssertFalse(busy)
    busy = true
    try await Task.sleep(nanoseconds: 2_000_000)
    busy = false
    try await onAssertion?()
    counter += 1
    return Data([UInt8(counter)])
  }
}

private typealias Fields = [String: Any]
private let origin = "https://dev.meshmapper.net"
private let live = "https://meshmapper.net"
private let request = "net.meshmapper.app.installation.v1.dev.request.AAAAAAAAAAAAAAAAAAAAAA"
private let next = "net.meshmapper.app.installation.v1.dev.request.AAAAAAAAAAAAAAAAAAAAAQ"
private let apple = "net.meshmapper.app.installation.v1.dev.apple.AAAAAAAAAAAAAAAAAAAAAA"
private let recording = "net.meshmapper.app.installation.v1.dev.recording.AAAAAAAAAAAAAAAAAAAAAA"
private let id = "HiBDzj2t6FF2PRnsBq4kyA"
private let nonce = "w2tMyAjhbzEncnGveD1VFRrnknyqiJPfmoJf6Y7HLmA"

private func encoded(_ data: Data) -> String {
  data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

private func digest(_ data: Data) -> String { encoded(Data(SHA256.hash(data: data))) }
private func json(_ value: Fields) throws -> Data {
  try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
}

final class InstallationKeysTests: XCTestCase {
  private let vault = MemoryVault()
  private let service = MockAttest()
  private var now = 100
  private lazy var bridge = makeBridge()

  private func makeBridge(development: Bool = false) -> InstallationKeys {
    InstallationKeys(vault: vault, attest: service, development: development, official: true, now: { [unowned self] in self.now })
  }

  private func invoke(_ method: String, _ values: Fields = [:], on peer: InstallationKeys? = nil)
    async throws -> Any {
    var args: Fields = ["audience": origin, "environment": "dev"]
    args.merge(values) { _, new in new }
    return try await (peer ?? bridge).handle(method, arguments: method.contains("Retired") ? nil : args)
  }

  private func failure(_ error: InstallationFailure = .denied, _ operation: () async throws -> Any,
                       file: StaticString = #filePath, line: UInt = #line) async {
    do {
      _ = try await operation()
      XCTFail("Unexpected success", file: file, line: line)
    } catch let actual {
      XCTAssertEqual(actual as? InstallationFailure, error, file: file, line: line)
    }
  }

  private func result(_ method: String, _ values: Fields = [:], on peer: InstallationKeys? = nil)
    async throws -> Fields {
    let reply = try await invoke(method, values, on: peer)
    return try XCTUnwrap(reply as? Fields)
  }

  func testLockedAndRetiredKeyMigration() async throws {
    vault.locked = true
    await failure(.locked) { try await self.invoke("readRetiredDevKey") }
    await failure(.locked) { try await self.invoke("deleteRetiredDevKey") }
    await failure(.locked) { try await self.invoke("readInstallationState") }
    await failure(.locked) { try await self.invoke("createRequestKey", ["alias": request]) }
    XCTAssertTrue(vault.keys.isEmpty)
    vault.locked = false
    let absent = try await result("readRetiredDevKey")
    XCTAssertEqual(absent["status"] as? String, "absent")
    vault.legacy = Data([255])
    await failure(.unavailable) { try await self.invoke("readRetiredDevKey") }
    for text in [" \t\u{feff}\u{00a0}", "synthetic"] {
      vault.legacy = Data(text.utf8)
      let info = try await result("readRetiredDevKey")
      XCTAssertEqual(info.count, 2)
      XCTAssertEqual(info["nonblank"] as? Bool, text == "synthetic")
    }
    vault.failWrites = true
    await failure(.unavailable) { try await self.invoke("deleteRetiredDevKey") }
    XCTAssertNotNil(vault.legacy)
    vault.failWrites = false
    _ = try await invoke("deleteRetiredDevKey")
    let retry = try await result("deleteRetiredDevKey", on: makeBridge())
    XCTAssertEqual(retry["status"] as? String, "committed")
    XCTAssertNil(vault.legacy)
  }

  private func state(_ info: Any) throws -> String {
    String(decoding: try json(["version": 1, "environment": "dev", "audience": origin,
                               "installation": info]), as: UTF8.self)
  }

  func testDurableStateConflictRestartAndReinstall() async throws {
    let empty = try state(NSNull())
    let install = try state(["request_key_alias": request, "provider": "app_attest", "generation": 0])
    let first: Fields = ["expected_record": NSNull(), "record": empty]
    let write: Fields = ["expected_record": empty, "record": install]
    await failure { try await self.invoke("readInstallationState", ["audience": live]) }
    _ = try await invoke("replaceInstallationState", first)
    let stale = try await result("replaceInstallationState", first, on: makeBridge())
    XCTAssertEqual(stale["status"] as? String, "conflict")
    vault.failWrites = true
    await failure(.unavailable) { try await self.invoke("replaceInstallationState", write) }
    vault.failWrites = false
    let original = try await result("readInstallationState", on: makeBridge())
    XCTAssertEqual(original["record"] as? String, empty)
    for invalid in [empty.replacingOccurrences(of: "version\":1", with: "version\":2"),
                    try state(["extra": 1]), empty.replacingOccurrences(of: origin, with: live),
                    "{\"version\":1," + String(empty.dropFirst())] {
      await failure { try await self.invoke("replaceInstallationState",
                                           ["expected_record": empty, "record": invalid]) }
    }
    _ = try await invoke("replaceInstallationState", write)
    let lost = try await result("readInstallationState", on: makeBridge())
    XCTAssertEqual(lost["record"] as? String, install)
    let other = try await result("readInstallationState", ["environment": "live", "audience": live])
    XCTAssertEqual(other["status"] as? String, "absent")
    vault.marker = "second"
    let restored = try await result("readInstallationState", on: makeBridge())
    XCTAssertEqual(restored["status"] as? String, "absent")
  }

  private func create(_ alias: String) async throws -> Fields {
    let method = alias == recording ? "createRecordingKey" : "createRequestKey"
    let info = try await result(method, ["alias": alias])
    return try XCTUnwrap(info["jwk"] as? Fields)
  }

  private func sign(_ bytes: Data, _ purpose: String = "enrollment", _ alias: String = request)
    async throws -> Data {
    let reply = try await invoke("sign", ["alias": alias, "bytes": bytes, "purpose": purpose])
    return try XCTUnwrap(reply as? Data)
  }

  private let createOp: Fields = ["action": "create", "environment": "dev", "platform": "ios", "op_id": id]

  private func context(_ jwk: Fields, _ purpose: String = "enroll", operation: Fields? = nil,
                       generation: Int? = nil, provider: String = "app_attest") throws -> Data {
    try json(["audience": origin, "purpose": purpose, "generation": generation ?? (purpose == "enroll" ? 0 : 1),
              "install_id_or_empty": purpose == "enroll" || generation == 0 ? "" : id, "requested_scope": "mapping",
              "protocol": "mm-app-v1", "provider": provider, "challenge_id": id,
              "nonce": nonce, "expires_at": 150, "operation_hash": digest(try json(operation ?? createOp)),
              "request_key_thumbprint": digest(try json(jwk))])
  }

  func testLookupAndPersonalRecoveryAfterRestore() async throws {
    await failure { try await self.invoke("readRequestKey", ["alias": request]) }
    XCTAssertTrue(vault.keys.isEmpty)
    let jwk = try await create(request)
    let read = try await result("readRequestKey", ["alias": request])
    XCTAssertEqual(Set(read.keys), ["alias", "jwk"])
    XCTAssertEqual(try json(XCTUnwrap(read["jwk"] as? Fields)), try json(jwk))
    var original = createOp
    original["action"] = "reauthorize"
    original["approval_id"] = id
    original["consent_id"] = id
    var active: Fields = ["install_id": id, "generation": 1, "provider": "portal", "journal": "{}",
      "request_key_alias": request, "approval_id": id, "pending_operation": original]
    let prior = try state(active)
    _ = try await invoke("replaceInstallationState", ["record": prior, "expected_record": NSNull()])
    let bytes = try context(jwk, "portal_reauth", operation: original, generation: 3, provider: "portal")
    _ = try await sign(bytes)
    let recovery: Fields = ["action": "recover", "environment": "dev", "platform": "ios",
      "op_id": "_7DBsfVuAYvKCrhMYCQ2Mg", "original_op_id": id, "prior_approval_id": id]
    active["recovery_operation"] = recovery
    _ = try await invoke("replaceInstallationState", ["record": state(active), "expected_record": prior])
    bridge = makeBridge()
    for generation in [1, 4] {
      let wrong = try context(jwk, "recover", operation: recovery, generation: generation, provider: "portal")
      await failure { try await self.sign(wrong) }
    }
    _ = try await sign(context(jwk, "recover", operation: recovery, generation: 3, provider: "portal"))
  }

  func testKeyScopeAndNativeSignatures() async throws {
    await failure { try await self.invoke("createRequestKey", ["alias": request, "jwk": [:]]) }
    await failure { try await self.invoke("createRequestKey", ["alias": recording]) }
    await failure { try await self.invoke("createRequestKey", ["alias": request, "audience": live]) }
    let jwk = try await create(request)
    bridge = makeBridge()
    let reopened = try await create(request)
    XCTAssertEqual(try json(jwk), try json(reopened))
    let message = try context(jwk)
    await failure { try await self.sign(message) }
    let other = try await create(next)
    let rotated = try context(other, "rotate")
    await failure { try await self.sign(rotated, "enrollment", next) }
    await failure { try await self.sign(rotated, "rotation_previous") }
    _ = try await invoke("createAppleKey", ["alias": apple])
    try await saveAppleState()
    let raw = try await sign(message)
    XCTAssertEqual(raw.count, 64)
    let der = try P256.Signing.ECDSASignature(rawRepresentation: raw).derRepresentation
    let pub = try XCTUnwrap(SecKeyCopyPublicKey(XCTUnwrap(vault.keys["first." + request])))
    XCTAssertTrue(SecKeyVerifySignature(pub, .ecdsaSignatureMessageX962SHA256, message as CFData,
                                       der as CFData, nil))
    await failure { try await self.sign(self.context(other)) }
    await failure { try await self.sign(self.context(other), "enrollment", next) }
    await failure { try await self.sign(message, "rotation_previous") }
    await failure { try await self.sign(self.context(jwk, operation: ["action": "create"])) }
    await failure { try await self.sign(self.context(jwk, "renew")) }
    await failure { try await self.sign(Data([239,187,191]) + message) }
    await failure { try await self.sign(message + Data([32])) }
    vault.keys.removeAll()
    await failure { try await self.create(request) }
  }

  func testMissingCommittedKeyNeverRecreated() async throws {
    _ = try await create(request)
    let liveState = try state(["request_key_alias": request, "provider": "app_attest",
                               "generation": 1, "install_id": id])
    _ = try await invoke("replaceInstallationState", ["record": liveState, "expected_record": NSNull()])
    vault.keys.removeAll()
    await failure(.missing) { try await self.invoke("readRequestKey", ["alias": request]) }
    vault.records[request] = nil
    bridge = makeBridge()
    await failure { try await self.create(request) }
    XCTAssertTrue(vault.keys.isEmpty)
  }

  func testOpeningFinalAndFirstBinding() async throws {
    let jwk = try await create(request)
    let local = try await create(recording)
    var opening: Fields = ["protocol": "mm-app-v1", "action": "open", "kind": "local",
      "audience": origin, "environment": "dev", "recording_id": id, "started_at": 1,
      "ver": "APP-1.4.2", "public_key": String(repeating: "A", count: 64),
      "thumbprint": digest(try json(local)), "who": "Écho", "power_dbm": "-30"]
    let bytes = try json(opening)
    await failure { try await self.sign(bytes, "recording_open") }
    for (field, value) in ["extra": 1, "who": String(repeating: "é", count: 41),
                           "started_at": 0, "radio_freq": ".1", "power_dbm": "-31",
                           "thumbprint": nonce, "audience": live] as Fields {
      opening[field] = value
      let invalid = try json(opening)
      await failure { try await self.sign(invalid, "recording_open", recording) }
      opening = try JSONSerialization.jsonObject(with: bytes) as! Fields
    }
    _ = try await sign(bytes, "recording_open", recording)
    bridge = makeBridge()
    var final: Fields = ["protocol": "mm-app-v1", "action": "final", "recording_id": id,
                         "opening_hash": digest(bytes), "chunk_count": 8192, "chunks_hash": nonce]
    _ = try await sign(json(final), "recording_final", recording)
    await failure { try await self.sign(json(final), "recording_final", request) }
    for count in [0,8193,1] {
      final["chunk_count"] = count
      await failure { try await self.sign(json(final), "recording_final", recording) }
    }
    opening["kind"] = "registered"
    opening["thumbprint"] = digest(try json(jwk))
    let registered = try json(opening)
    await failure { try await self.sign(registered, "recording_open") }
    let binding = try context(jwk, "first_binding")
    await failure { try await self.sign(binding, "first_binding", recording) }
    let install = try state(["request_key_alias": request, "provider": "app_attest",
                             "generation": 1, "install_id": id])
    _ = try await invoke("replaceInstallationState", ["expected_record": NSNull(), "record": install])
    var freshLocal = try JSONSerialization.jsonObject(with: bytes) as! Fields
    freshLocal["recording_id"] = "_7DBsfVuAYvKCrhMYCQ2Mg"
    await failure { try await self.sign(json(freshLocal), "recording_open", recording) }
    _ = try await sign(bytes, "recording_open", recording)
    final["chunk_count"] = 8192
    _ = try await sign(json(final), "recording_final", recording)
    _ = try await sign(registered, "recording_open")
    let other = try await create(next)
    opening["thumbprint"] = digest(try json(other))
    let notCurrent = try json(opening)
    await failure { try await self.sign(notCurrent, "recording_open", next) }
    _ = try await sign(binding, "first_binding", recording)
    await failure { try await self.sign(binding, "first_binding", request) }
    await failure { try await self.sign(self.context(local, "first_binding"), "first_binding", recording) }

    let updated = try state(["request_key_alias": next, "provider": "app_attest", "generation": 2, "install_id": id])
    _ = try await invoke("replaceInstallationState", ["expected_record": install, "record": updated])
    bridge = makeBridge()
    opening["recording_id"] = "_7DBsfVuAYvKCrhMYCQ2Mg"
    opening["thumbprint"] = digest(try json(jwk))
    await failure { try await self.sign(json(opening), "recording_open") }
    _ = try await sign(registered, "recording_open")
    final["opening_hash"] = digest(registered)
    final["chunk_count"] = 1
    _ = try await sign(json(final), "recording_final")
  }

  func testPostAllowlistAndStrictJSON() async throws {
    let jwk = try await create(request)
    let other = try await create(next)
    let header = try json(["typ": "dpop+jwt", "alg": "ES256", "jwk": jwk])
    let empty = digest(Data())
    var claims: Fields = ["iat": 1, "htu": origin + "/wardrive-api.php/auth", "htm": "POST",
                          "ath": nonce, "query_hash": empty, "body_hash": nonce, "jti": id, "op_id": id]
    func proof(_ header: Data, _ body: Data) -> Data {
      Data((encoded(header) + "." + encoded(body)).utf8)
    }
    await failure { try await self.sign(proof(header, json(claims)), "request_proof") }
    let install = try state(["request_key_alias": request, "provider": "app_attest",
                             "generation": 1, "install_id": id])
    _ = try await invoke("replaceInstallationState", ["record": install, "expected_record": NSNull()])
    for path in ["/wardrive-api.php/auth", "/wardrive-api.php/devices", "/wardrive-api.php/wardrive",
                 "/wardrive-api.php/repeater", "/debug/submitdebug.php/request-upload",
                 "/debug/submitdebug.php/support-ticket", "/debug/submitdebug.php/upload/",
                 "/debug/submitdebug.php/upload-complete"] {
      claims["htu"] = origin + path
      claims["query_hash"] = path.hasSuffix("/") ? nonce : empty
      _ = try await sign(proof(header, json(claims)), "request_proof")
    }
    let good = try json(claims)
    for invalid in [Data([239,187,191]) + good, Data("{\"h\\u0074m\":\"POST\",".utf8) + good.dropFirst(),
                    Data("{\"iat\":1,".utf8) + good.dropFirst()] {
      await failure { try await self.sign(proof(header, invalid), "request_proof") }
    }
    let nested = String(decoding: header, as: UTF8.self)
      .replacingOccurrences(of: #""kty":"EC""#, with: #""kty":"EC","k\u0074y":"EC""#)
    await failure { try await self.sign(proof(Data(nested.utf8), good), "request_proof") }
    let foreign = try json(["typ": "dpop+jwt", "alg": "ES256", "jwk": other])
    await failure { try await self.sign(proof(foreign, good), "request_proof") }
    for (field, value) in ["htu": origin + "/wardrive-api.php/status", "htm": "GET",
                           "query_hash": nonce, "iat": true, "jti": nonce] as Fields {
      let body = try json(claims.merging([field: value]) { _, new in new })
      await failure { try await self.sign(proof(header, body), "request_proof") }
    }
  }

  func testDeveloperToTestFlightAndBack() async throws {
    try await checkBuildSwitch(fromDevelopment: true)
  }

  func testTestFlightToDeveloperAndBack() async throws {
    try await checkBuildSwitch(fromDevelopment: false)
  }

  private func checkBuildSwitch(fromDevelopment: Bool) async throws {
    // Start with a pre-upgrade Dev checkpoint, including an outstanding revocation.
    bridge = makeBridge(development: fromDevelopment)
    let original = try await create(request)
    _ = try await invoke("createAppleKey", ["alias": apple])
    let previous = try state(["request_key_alias": request, "provider": "app_attest",
      "install_id": id, "generation": 4, "apple_key_alias": apple, "apple_key_id": service.id,
      "journal": #"{"hold":"installRevoked"}"#])
    vault.records["state.dev.first"] = Data(previous.utf8)

    bridge = makeBridge(development: !fromDevelopment)
    let empty = try await result("readInstallationState")
    XCTAssertEqual(empty["status"] as? String, "absent")
    let stale = try await result("replaceInstallationState", ["expected_record": previous, "record": previous])
    XCTAssertEqual(stale["status"] as? String, "conflict")
    await failure { try await self.invoke("createAppleKey", ["alias": apple]) }

    let alias = String(apple.dropLast()) + "Q"
    let pending = try state(["request_key_alias": next, "provider": "app_attest",
                             "generation": 0, "pending_operation": createOp])
    let first = try await result("replaceInstallationState", ["expected_record": NSNull(), "record": pending])
    XCTAssertEqual(first["status"] as? String, "committed")
    let other = try await create(next)
    _ = try await invoke("createAppleKey", ["alias": alias])
    try await saveAppleState(["request_key_alias": next, "apple_key_alias": alias])
    let challenge = try context(other)
    _ = try await sign(challenge, "enrollment", next)
    service.expectedHash = Data(SHA256.hash(data: challenge))
    _ = try await invoke("appleEvidence", ["alias": alias, "hash": service.expectedHash, "initial": true])
    let second = try await result("readInstallationState")

    bridge = makeBridge(development: fromDevelopment)
    let restored = try await result("readInstallationState")
    XCTAssertEqual(restored["record"] as? String, previous)
    let reopened = try await create(request)
    XCTAssertEqual(try json(original), try json(reopened))
    let saved = try await result("replaceInstallationState", ["expected_record": previous, "record": previous])
    XCTAssertEqual(saved["status"] as? String, "committed")

    bridge = makeBridge(development: !fromDevelopment)
    let resumed = try await result("readInstallationState")
    XCTAssertEqual(resumed["record"] as? String, second["record"] as? String)
    _ = try await sign(challenge, "enrollment", next)
    XCTAssertEqual(service.generated, 2)
  }

  func testSwitchAfterAppleKeySavedBeforeCheckpoint() async throws {
    bridge = makeBridge(development: true)
    let journal = try json(["reserveApple": apple])
    let pending = try state(["request_key_alias": request, "provider": "app_attest",
      "generation": 0, "pending_operation": createOp, "journal": String(decoding: journal, as: UTF8.self)])
    _ = try await invoke("replaceInstallationState", ["expected_record": NSNull(), "record": pending])
    _ = try await invoke("createAppleKey", ["alias": apple])

    let fresh = try await result("readInstallationState", on: makeBridge())
    XCTAssertEqual(fresh["status"] as? String, "absent")
    bridge = makeBridge(development: true)
    let resumed = try await result("readInstallationState")
    XCTAssertEqual(resumed["record"] as? String, pending)
    try await saveAppleState()
  }

  func testSwitchDoesNotOverwritePendingRecovery() async throws {
    let first = try await create(request)
    _ = try await invoke("createAppleKey", ["alias": apple])
    try await saveAppleState()
    _ = try await sign(context(first))
    let recovery: Fields = ["action": "recover", "environment": "dev", "platform": "ios",
                            "op_id": "_7DBsfVuAYvKCrhMYCQ2Mg", "original_op_id": id]
    try await saveAppleState(["recovery_operation": recovery])

    bridge = makeBridge(development: true)
    let alias = String(apple.dropLast()) + "Q"
    let other = try await create(next)
    _ = try await invoke("createAppleKey", ["alias": alias])
    try await saveAppleState(["request_key_alias": next, "apple_key_alias": alias])
    _ = try await sign(context(other), "enrollment", next)

    bridge = makeBridge()
    _ = try await sign(context(first, "recover", operation: recovery, generation: 0))
  }

  func testSecondEnvironmentCannotResetAfterAppleKeyLoss() async throws {
    _ = try await invoke("createAppleKey", ["alias": apple])
    try await saveAppleState()
    let alias = String(apple.dropLast()) + "Q"
    bridge = makeBridge(development: true)
    _ = try await invoke("createAppleKey", ["alias": alias])
    try await saveAppleState(["request_key_alias": next, "apple_key_alias": alias])
    vault.records[alias] = nil
    bridge = makeBridge(development: true)
    await failure { try await self.invoke("readInstallationState") }
    await failure { try await self.invoke("createAppleKey", ["alias": alias]) }
    let original = try await result("readInstallationState", on: makeBridge())
    XCTAssertEqual(original["status"] as? String, "present")
  }

  func testBuildSwitchRequiresIntactAppleBinding() async throws {
    bridge = makeBridge(development: true)
    _ = try await invoke("createAppleKey", ["alias": apple])
    try await saveAppleState()
    let saved = try XCTUnwrap(vault.records[apple])
    bridge = makeBridge()
    var wrong = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? Fields)
    wrong["id"] = Data(repeating: 9, count: 32).base64EncodedString()
    vault.records[apple] = try json(wrong)
    await failure { try await self.invoke("readInstallationState") }
    vault.records[apple] = nil
    await failure { try await self.invoke("readInstallationState") }
    vault.records[apple] = Data("broken".utf8)
    await failure(.unavailable) { try await self.invoke("readInstallationState") }
    vault.records[apple] = saved
    vault.locked = true
    await failure(.locked) { try await self.invoke("readInstallationState") }
  }

  func testAppleRetryRotationAndConcurrentAssertions() async throws {
    let peer = bridge
    async let a = result("createAppleKey", ["alias": apple], on: peer)
    async let b = result("createAppleKey", ["alias": apple], on: peer)
    let responses = try await [a,b]
    XCTAssertEqual(responses.compactMap { $0["apple_key_id"] as? String }, [service.id, service.id])
    XCTAssertEqual(service.generated, 1)
    let bytes = try await context(create(request))
    try await saveAppleState()
    let hash = Data(SHA256.hash(data: bytes))
    service.expectedHash = hash
    let initial: Fields = ["alias": apple, "hash": hash, "initial": true, "apple_key_id": service.id]
    await failure { try await self.invoke("appleEvidence", initial) }
    _ = try await sign(bytes)
    service.failOnce = true
    await failure(.unavailable) { try await self.invoke("appleEvidence", initial) }
    _ = try await invoke("appleEvidence", initial)
    bridge = makeBridge()
    _ = try await sign(bytes)
    _ = try await invoke("appleEvidence", initial)
    XCTAssertEqual(service.attested, 2)
    _ = try await invoke("appleEvidence", ["alias": apple, "hash": hash, "initial": false])
    let old = try await create(request)
    let lostCreate: Fields = ["action": "recover", "environment": "dev", "platform": "ios",
                              "op_id": "_7DBsfVuAYvKCrhMYCQ2Mg", "original_op_id": id]
    try await saveAppleState(["recovery_operation": lostCreate])
    bridge = makeBridge()
    let recovered = try context(old, "recover", operation: lostCreate, generation: 0)
    _ = try await sign(recovered)
    service.expectedHash = Data(SHA256.hash(data: recovered))
    _ = try await invoke("appleEvidence", ["alias": apple, "hash": service.expectedHash, "initial": false])
    var renewal = createOp
    renewal["action"] = "refresh"
    try await saveAppleState(["install_id": id, "generation": 1, "pending_operation": renewal])
    let renew = try context(old, "renew", operation: renewal)
    _ = try await sign(renew)
    service.expectedHash = Data(SHA256.hash(data: renew))
    let renewed: Fields = ["alias": apple, "hash": service.expectedHash, "initial": false, "apple_key_id": service.id]
    _ = try await invoke("appleEvidence", renewed)
    let proposed = try await create(next)
    var rotate = createOp
    rotate["action"] = "rotate"
    rotate["old_key_thumbprint"] = digest(try json(old))
    var active: Fields = ["install_id": id, "generation": 1, "pending_operation": rotate,
                          "proposed_request_key_alias": next]
    try await saveAppleState(active)
    let rotated = try context(proposed, "rotate", operation: rotate, generation: 3)
    await failure { try await self.sign(self.context(old, "rotate", operation: rotate)) }
    _ = try await sign(rotated, "enrollment", next)
    _ = try await sign(rotated, "rotation_previous")
    service.expectedHash = Data(SHA256.hash(data: rotated))
    let args: Fields = ["alias": apple, "hash": service.expectedHash, "initial": false]
    let oldPeer = bridge
    async let one = invoke("appleEvidence", args, on: oldPeer)
    async let two = invoke("appleEvidence", args, on: oldPeer)
    _ = try await [one, two]
    XCTAssertEqual(service.counter, 5)
    XCTAssertEqual(service.generated, 1)
    // Rotation committed, its reply was lost, and only the retired K disappeared.
    XCTAssertNotNil(vault.keys.removeValue(forKey: "first." + request))
    bridge = makeBridge()
    await failure { try await self.sign(rotated, "enrollment", next) }
    let recovery: Fields = ["action": "recover", "environment": "dev", "platform": "ios",
                            "op_id": "_7DBsfVuAYvKCrhMYCQ2Mg", "original_op_id": id]
    active["recovery_operation"] = recovery
    try await saveAppleState(active)
    bridge = makeBridge()
    let recover = try context(proposed, "recover", operation: recovery, generation: 4)
    await failure { try await self.sign(self.context(old, "recover", operation: recovery, generation: 4)) }
    let substitute = String(next.dropLast()) + "g"
    let unrelated = try await create(substitute)
    let substituted = try context(unrelated, "recover", operation: recovery, generation: 4)
    await failure { try await self.sign(substituted, "enrollment", substitute) }
    for generation in [1, 2, 5] {
      let wrong = try context(proposed, "recover", operation: recovery, generation: generation)
      await failure { try await self.sign(wrong, "enrollment", next) }
    }
    _ = try await sign(recover, "enrollment", next)
    service.expectedHash = Data(SHA256.hash(data: recover))
    let resume: Fields = ["alias": apple, "hash": service.expectedHash, "initial": false]
    _ = try await invoke("appleEvidence", resume)
    XCTAssertEqual(service.counter, 6)
    now = 150
    await failure { try await self.invoke("appleEvidence", resume) }
    now = 100
    service.onAssertion = { [unowned self] in try await self.saveAppleState(["request_key_alias": next]) }
    await failure { try await self.invoke("appleEvidence", resume) }
    try await saveAppleState(active)
    XCTAssertNotNil(vault.keys.removeValue(forKey: "first." + next))
    bridge = makeBridge()
    await failure { try await self.sign(recover, "enrollment", next) }
    await failure { try await self.invoke("appleEvidence", resume) }
    vault.marker = "second"
    await failure { try await self.invoke("appleEvidence", initial) }
    await failure { try await self.invoke("createAppleKey", ["alias": apple]) }
    let fresh = apple.dropLast() + "Q"
    _ = try await invoke("createAppleKey", ["alias": String(fresh)])
    XCTAssertEqual(service.generated, 2)
  }

  func testApplePersistenceFailureAndAliasSubstitution() async throws {
    let bytes = try await context(create(request))
    service.expectedHash = Data(SHA256.hash(data: bytes))
    let args: Fields = ["alias": apple, "hash": service.expectedHash, "initial": true]
    let replacement = String(apple.dropLast()) + "Q"
    _ = try await invoke("createAppleKey", ["alias": replacement])
    _ = try await invoke("createAppleKey", ["alias": apple])
    try await saveAppleState()
    _ = try await sign(bytes)
    await failure { try await self.invoke("appleEvidence", args.merging(["alias": replacement]) { _, b in b }) }
    vault.failWrites = true
    await failure(.unavailable) { try await self.invoke("appleEvidence", args) }
    vault.failWrites = false
    _ = try await invoke("appleEvidence", args)
    XCTAssertEqual(service.attested, 1)
    vault.records[apple] = nil
    bridge = makeBridge()
    await failure { try await self.invoke("createAppleKey", ["alias": apple]) }
    XCTAssertEqual(service.generated, 2)
  }

  private func saveAppleState(_ extra: Fields = [:]) async throws {
    let defaults: Fields = ["request_key_alias": request, "provider": "app_attest", "pending_operation": createOp,
                            "generation": 0, "apple_key_alias": apple, "apple_key_id": service.id]
    let record = try state(defaults.merging(extra) { _, b in b })
    let previous = try await result("readInstallationState")
    let response = try await result("replaceInstallationState",
                                    ["record": record, "expected_record": previous["record"] ?? NSNull()])
    XCTAssertEqual(response["status"] as? String, "committed")
  }

  func testIdentityChangeDuringAttestation() async throws {
    let bytes = try await context(create(request))
    _ = try await create(next)
    _ = try await invoke("createAppleKey", ["alias": apple])
    try await saveAppleState()
    _ = try await sign(bytes)
    service.expectedHash = Data(SHA256.hash(data: bytes))
    let initial: Fields = ["alias": apple, "hash": service.expectedHash, "initial": true]
    let wrong = Data(repeating: 9, count: 32).base64EncodedString()
    await failure { try await self.invoke("appleEvidence", initial.merging(["apple_key_id": wrong]) { _, b in b }) }
    XCTAssertEqual(service.attested, 0)
    service.onAttest = { [unowned self] in try await self.saveAppleState(["request_key_alias": next]) }
    await failure { try await self.invoke("appleEvidence", initial) }
    XCTAssertEqual(service.attested, 1)
  }

  func testStorageEligibilityIsIndependentOfOfficialBuild() async throws {
    for (bundle, group, simulator) in [("net.meshmapper.app", "net.meshmapper.app", true),
                                      ("org.example.personal", "SYNTHETIC0.org.example.personal", false)] {
      let config = try InstallationConfiguration(bundle: bundle, group: group, mode: "production", simulator: simulator)
      XCTAssertEqual(config.group, simulator ? nil : group)
      let peer = InstallationKeys(vault: vault, attest: service, development: false, official: config.official)
      let deletion = try await result("deleteRetiredDevKey", on: peer)
      XCTAssertEqual(deletion["status"] as? String, "committed")
      let fresh = try await result("readInstallationState", on: peer)
      XCTAssertEqual(fresh["status"] as? String, "absent")
      _ = try await result("createRecordingKey", ["alias": recording], on: peer)
      await failure(.unsupported) { try await self.invoke("createAppleKey", ["alias": apple], on: peer) }
      let debug = InstallationKeys(vault: vault, attest: service, development: true, official: config.official)
      let liveAlias = apple.replacingOccurrences(of: ".dev.", with: ".live.")
      await failure(.unsupported) {
        try await self.invoke("createAppleKey", ["alias": liveAlias, "environment": "live", "audience": live], on: debug)
      }
    }
    XCTAssertEqual(service.generated, 0)
    XCTAssertTrue(try InstallationConfiguration(bundle: "net.meshmapper.app",
      group: "SYNTHETIC0.net.meshmapper.app", mode: "production", simulator: false).official)
    XCTAssertThrowsError(try InstallationConfiguration(bundle: "org.example.personal",
      group: "SYNTHETIC0.net.meshmapper.app", mode: "production", simulator: false))
    XCTAssertThrowsError(try InstallationConfiguration(bundle: "net.meshmapper.app",
      group: "net.meshmapper.app", mode: "production", simulator: false))
  }

  func testUnsignedSimulatorDoesNotMigrateAnAmbiguousGroup() throws {
    var api = KeychainInstallationVault(group: nil, directory: FileManager.default.temporaryDirectory)
    api.lookup = { item, _ in
      XCTAssertNil((item as NSDictionary)[kSecAttrAccessGroup])
      return errSecItemNotFound
    }
    XCTAssertNil(try api.retired())
    api.lookup = { _, result in
      result?.pointee = [kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                         kSecValueData: Data([65])] as CFDictionary
      return errSecSuccess
    }
    api.remove = { _ in
      XCTFail("Refuse an unscoped migration delete")
      return errSecSuccess
    }
    XCTAssertThrowsError(try api.retired())
    XCTAssertThrowsError(try api.deleteRetired())
  }

  func testPersonalRotationAndApprovalProofDoNotUseApple() async throws {
    bridge = InstallationKeys(vault: vault, attest: service, development: false, official: false, now: { 100 })
    let old = try await create(request)
    let proposed = try await create(next)
    var change = createOp
    change["action"] = "rotate"
    change["old_key_thumbprint"] = digest(try json(old))
    change["approval_id"] = id
    change["consent_id"] = "_7DBsfVuAYvKCrhMYCQ2Mg"
    let active = try state(["install_id": id, "generation": 1, "provider": "portal",
      "request_key_alias": request, "approval_id": id, "pending_operation": change,
      "proposed_request_key_alias": next])
    _ = try await invoke("replaceInstallationState", ["record": active, "expected_record": NSNull()])
    let bytes = try context(proposed, "rotate", operation: change, provider: "portal")
    _ = try await sign(bytes, "enrollment", next)
    _ = try await sign(bytes, "rotation_previous")
    await failure { try await self.sign(bytes, "rotation_previous", next) }
    XCTAssertEqual(service.generated, 0)
  }

  func testAuthoritativeKeychainOutcomes() throws {
    let group = "SYNTHETIC0.net.meshmapper.app"
    var api = KeychainInstallationVault(group: group, directory: FileManager.default.temporaryDirectory)
    var status = errSecInteractionNotAllowed
    var deleted = false
    var reads = 0
    func checkLegacy(_ item: CFDictionary) {
      let args = item as NSDictionary
      XCTAssertEqual(args[kSecAttrService] as? String, "flutter_secure_storage_service")
      XCTAssertEqual(args[kSecAttrAccount] as? String, "developer_server_api_key")
      XCTAssertEqual(args[kSecAttrAccessGroup] as? String, group)
      XCTAssertEqual(args[kSecAttrSynchronizable] as? Bool, false)
    }
    api.lookup = { item, _ in
      checkLegacy(item)
      reads += 1
      return status
    }
    api.remove = { item in
      checkLegacy(item)
      deleted = true
      return errSecInteractionNotAllowed
    }
    XCTAssertThrowsError(try api.retired()) { XCTAssertEqual($0 as? InstallationFailure, .locked) }
    XCTAssertEqual(reads, 1)
    status = errSecItemNotFound
    XCTAssertNil(try api.retired())
    status = errSecDecode
    XCTAssertThrowsError(try api.retired()) { XCTAssertEqual($0 as? InstallationFailure, .unavailable) }
    status = errSecSuccess
    XCTAssertThrowsError(try api.retired())
    let synthetic = Data("synthetic".utf8)
    api.lookup = { item, result in
      checkLegacy(item)
      result?.pointee = [kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                         kSecValueData: synthetic] as CFDictionary
      return errSecSuccess
    }
    XCTAssertEqual(try api.retired(), synthetic)
    XCTAssertThrowsError(try api.deleteRetired())
    XCTAssertTrue(deleted)
    var updated = false
    api.update = { query, _ in
      let args = query as NSDictionary
      XCTAssertEqual(args[kSecAttrService] as? String, "net.meshmapper.app.installation.v1")
      updated = true
      return errSecItemNotFound
    }
    api.add = { _, _ in
      XCTFail("Unexpected add after update failure")
      return errSecSuccess
    }
    XCTAssertThrowsError(try api.save("synthetic", data: Data([1]), replacing: true))
    XCTAssertTrue(updated)
  }

  func testMarkerExclusionRestartAndCorruption() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = KeychainInstallationVault(group: "synthetic", directory: directory)
    XCTAssertThrowsError(try source.requireExistingMarker()) {
      XCTAssertEqual($0 as? InstallationFailure, .locked)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    let marker = try source.installation()
    XCTAssertNoThrow(try source.requireExistingMarker())
    XCTAssertEqual(try source.installation(), marker)
    let folder = directory.appendingPathComponent("Installation")
    XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    let file = folder.appendingPathComponent("marker")
    try Data([1]).write(to: file)
    XCTAssertThrowsError(try source.installation())
    XCTAssertEqual(try Data(contentsOf: file), Data([1]))
    try FileManager.default.removeItem(at: folder)
    XCTAssertNotEqual(try source.installation(), marker)
  }

  func testOnlyTheFlagAndTheBuildIdentityAreReportedAsUnsupported() async throws {
    // The capability flag of the device.
    service.isSupported = false
    await failure(.unsupported) { try await self.invoke("createAppleKey", ["alias": apple]) }
    service.isSupported = true
    // A build that is not the official app can never attest as it.
    let personal = InstallationKeys(vault: vault, attest: service, development: false, official: false)
    await failure(.unsupported) { try await self.invoke("createAppleKey", ["alias": apple], on: personal) }
    XCTAssertEqual(service.generated, 0)
    // An error from App Attest is a failed attempt, whatever it claims.
    for code in [DCError.featureUnsupported, .serverUnavailable, .unknownSystemFailure] {
      XCTAssertEqual(InstallationFailure(reporting: DCError(code)), .unavailable)
      service.refusal = DCError(code)
      do {
        _ = try await invoke("createAppleKey", ["alias": apple])
        XCTFail("Unexpected success")
      } catch {
        XCTAssertEqual(InstallationFailure(reporting: error), .unavailable)
      }
    }
    service.refusal = nil
    for code in [DCError.invalidKey, .invalidInput] {
      XCTAssertEqual(InstallationFailure(reporting: DCError(code)), .denied)
    }
    let keychain = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))
    XCTAssertEqual(InstallationFailure(reporting: keychain), .unavailable)
    XCTAssertEqual(InstallationFailure(reporting: CancellationError()), .unavailable)
    for known in [InstallationFailure.unsupported, .denied, .locked, .missing, .unavailable] {
      XCTAssertEqual(InstallationFailure(reporting: known), known)
    }
    // The same device attests once App Attest answers.
    _ = try await invoke("createAppleKey", ["alias": apple])
    XCTAssertEqual(service.generated, 1)
  }

  func testUnsupportedAndDevelopmentCannotDowngrade() async throws {
    service.isSupported = false
    await failure(.unsupported) { try await self.invoke("createAppleKey", ["alias": apple]) }
    service.isSupported = true
    let dev = makeBridge(development: true)
    let liveAlias = apple.replacingOccurrences(of: ".dev.", with: ".live.")
    let args: Fields = ["alias": liveAlias, "environment": "live", "audience": live]
    await failure { try await self.invoke("createAppleKey", args, on: dev) }
    XCTAssertEqual(service.generated, 0)
    _ = try await invoke("createAppleKey", args)
    XCTAssertEqual(service.generated, 1)
  }
}
