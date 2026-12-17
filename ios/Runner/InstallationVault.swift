import CryptoKit
import Foundation
import Security

func installationError(_ error: CFError?) -> InstallationFailure {
  guard let error else { return .unavailable }
  return installationStatus(OSStatus(clamping: CFErrorGetCode(error)))
}

private func installationStatus(_ status: OSStatus) -> InstallationFailure {
  switch status {
  case errSecInteractionNotAllowed, errSecInteractionRequired: return .locked
  default: return .unavailable
  }
}

/// Storage belongs to the running app, including personal builds. Only a
/// simulator without an identifier prefix uses the platform default group.
struct InstallationConfiguration {
  let group: String?
  let development: Bool
  let official: Bool

  init(bundle: String, group: String, mode: String?, simulator: Bool) throws {
    guard bundle.range(of: #"^[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+\z"#, options: .regularExpression) != nil
    else { throw InstallationFailure.unavailable }
    if simulator && group == bundle {
      self.group = nil
    } else {
      guard group.range(of: #"^[A-Z0-9]{10}\."#, options: .regularExpression) != nil,
            group.dropFirst(11) == bundle else { throw InstallationFailure.unavailable }
      self.group = group
    }
    development = mode == "development"
    official = !simulator && bundle == "net.meshmapper.app" && (development || mode == "production")
  }
}

struct KeychainInstallationVault: InstallationVault {
  let group: String?
  let directory: URL
  var lookup = SecItemCopyMatching
  var remove = SecItemDelete
  var update = SecItemUpdate
  var add = SecItemAdd
  private let service = "net.meshmapper.app.installation.v1"

  // Keep the marker outside backups and caches. Only a confirmed missing
  // file starts a new namespace. Never remove surviving records on restore.
  func requireExistingMarker() throws {
    _ = try marker(create: false)
  }

  func installation() throws -> String { try marker(create: true) }

  private func marker(create: Bool) throws -> String {
    do {
      var folder = directory.appendingPathComponent("Installation", isDirectory: true)
      let path = folder.appendingPathComponent("marker")
      let data: Data
      do {
        data = try Data(contentsOf: path)
      } catch CocoaError.fileReadNoSuchFile {
        guard create else { throw InstallationFailure.locked }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        var random = Data(count: 32)
        let status = random.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw InstallationFailure.unavailable }
        try random.write(to: path, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        data = random
      }
      guard data.count == 32, try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
      else { throw InstallationFailure.unavailable }
      return data.installationB64
    } catch let failure as InstallationFailure {
      throw failure
    } catch CocoaError.fileReadNoPermission, CocoaError.fileWriteNoPermission {
      throw InstallationFailure.locked
    } catch {
      throw InstallationFailure.unavailable
    }
  }

  private func query(_ service: String, _ account: String) -> [CFString: Any] {
    var item: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
      kSecAttrSynchronizable: false,
    ]
    item[kSecAttrAccessGroup] = group
    return item
  }

  private var legacy: [CFString: Any] {
    query("flutter_secure_storage_service", "developer_server_api_key")
  }

  func retired() throws -> Data? {
    if group != nil { return try load(legacy) }
    // An unsigned simulator has no signed default group. The exact legacy
    // account must be absent. Never fetch or delete an ambiguous match.
    let status = lookup(legacy as CFDictionary, nil)
    guard status == errSecItemNotFound else { throw installationStatus(status) }
    return nil
  }

  func deleteRetired() throws {
    guard group != nil else { throw InstallationFailure.unavailable }
    let result = remove(legacy as CFDictionary)
    guard result == errSecSuccess || result == errSecItemNotFound else { throw installationStatus(result) }
  }

  func read(_ name: String) throws -> Data? { try load(query(service, name)) }

  private func load(_ query: [CFString: Any]) throws -> Data? {
    var lookup = query
    lookup[kSecReturnData] = true
    lookup[kSecReturnAttributes] = true
    lookup[kSecMatchLimit] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = self.lookup(lookup as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let item = result as? [CFString: Any],
          item[kSecAttrAccessible] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
          let bytes = item[kSecValueData] as? Data else { throw installationStatus(status) }
    return bytes
  }

  func save(_ name: String, data: Data, replacing: Bool) throws {
    var item = query(service, name)
    let status: OSStatus
    if replacing {
      status = update(item as CFDictionary, [kSecValueData: data] as CFDictionary)
    } else {
      item[kSecValueData] = data
      item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = add(item as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw installationStatus(status) }
  }

  func key(_ tag: String, create: Bool) throws -> SecKey? {
    let label = Data(tag.utf8)
    if !create {
      var query: [CFString: Any] = [
        kSecClass: kSecClassKey, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrApplicationTag: label,
        kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitOne,
      ]
      query[kSecAttrAccessGroup] = group
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess, let result, CFGetTypeID(result) == SecKeyGetTypeID()
      else { throw installationStatus(status) }
      return (result as! SecKey)
    }
    var error: Unmanaged<CFError>?
    let enclave = SecureEnclave.isAvailable
    guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                                       enclave ? .privateKeyUsage : [], &error)
    else { throw installationError(error?.takeRetainedValue()) }
    var attributes: [CFString: Any] = [
      kSecAttrIsPermanent: true, kSecAttrApplicationTag: label,
      kSecAttrAccessControl: access,
    ]
    attributes[kSecAttrAccessGroup] = group
    var params: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256, kSecPrivateKeyAttrs: attributes,
    ]
    if enclave { params[kSecAttrTokenID] = kSecAttrTokenIDSecureEnclave }
    guard let result = SecKeyCreateRandomKey(params as CFDictionary, &error)
    else { throw installationError(error?.takeRetainedValue()) }
    return result
  }
}
