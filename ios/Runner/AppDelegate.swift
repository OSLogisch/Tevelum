import Darwin
import Flutter
import LocalAuthentication
import Security
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let privateStorage = PrivateStorage()
  private let documentSources = DocumentSources()

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let channel = FlutterMethodChannel(
      name: "app.tevelum/private_storage",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler(privateStorage.handle)
    let biometricChannel = FlutterMethodChannel(
      name: "app.tevelum/biometrics",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    biometricChannel.setMethodCallHandler { call, result in
      guard call.method == "authenticateFaceId" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let context = LAContext()
      let policy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
      context.localizedFallbackTitle = ""
      guard context.canEvaluatePolicy(policy, error: nil), context.biometryType == .faceID else {
        result(false)
        return
      }
      context.evaluatePolicy(policy, localizedReason: "Tevelum-Galerie entsperren") { success, _ in
        DispatchQueue.main.async {
          context.invalidate()
          result(success)
        }
      }
    }
    let documentChannel = FlutterMethodChannel(
      name: "app.tevelum/document_sources",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    documentChannel.setMethodCallHandler(documentSources.handle)
  }
}

enum PrivateStoragePaths {
  static let rootName = "TevelumPrivateStorage-v1"
  static let restoreScratchName = "restore-scratch"
  static let restoreScratchComponents = [rootName, restoreScratchName]
}

private enum StorageFailure: String, Error {
  case accessDenied, unavailable, unlockCancelled, sessionInUse
}

private struct KeychainFailure: Error {
  let kind: StorageFailure
  let status: OSStatus
}

private final class PrivateStorage {
  private let queue = DispatchQueue(label: "app.tevelum.private-storage")
  private let manager = FileManager.default
  private var leases: [String: SessionLease] = [:]

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    queue.async {
      let response: Any?
      do {
        response = try self.perform(call)
      } catch let failure as KeychainFailure {
        response = FlutterError(code: failure.kind.rawValue, message: nil, details: Int(failure.status))
      } catch let failure as StorageFailure {
        response = FlutterError(code: failure.rawValue, message: nil, details: nil)
      } catch {
        response = FlutterError(code: StorageFailure.unavailable.rawValue, message: nil, details: nil)
      }
      DispatchQueue.main.async { result(response) }
    }
  }

  private func perform(_ call: FlutterMethodCall) throws -> Any? {
    let arguments = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "secretRead":
      let id = try recordID(arguments)
      guard let data = try readSecret(id) else { return nil }
      return FlutterStandardTypedData(bytes: data)
    case "secretWrite":
      let id = try recordID(arguments)
      let presence = requiresUserPresence(id)
      guard arguments["access"] as? String == (presence ? "userPresence" : "deviceBound") else {
        throw StorageFailure.unavailable
      }
      guard let value = arguments["value"] as? FlutterStandardTypedData,
            !value.data.isEmpty, value.data.count <= 4096
      else {
        throw StorageFailure.accessDenied
      }
      try writeSecret(id, value: value.data)
      return nil
    case "secretDelete":
      try deleteSecret(recordID(arguments))
      return nil
    case "backupDirectory", "restoreScratchDirectory":
      let name = call.method == "backupDirectory" ? "backups" : PrivateStoragePaths.restoreScratchName
      let directory = try storageRoot().appendingPathComponent(name, isDirectory: true)
      try ensureDirectory(directory)
      return directory.path
    case "sessionAcquire":
      guard let profileID = arguments["profileId"] as? String,
            validHexID(profileID)
      else {
        throw StorageFailure.accessDenied
      }
      return try acquireSession(profileID)
    case "sessionHasData":
      let directory = try lease(arguments).root
      guard try directoryExists(directory) else { return false }
      return try !manager.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil
      ).isEmpty
    case "sessionPrepare":
      let leased = try lease(arguments)
      try ensureDirectory(leased.root)
      try ensureDirectory(leased.database)
      try ensureDirectory(leased.files)
      return nil
    case "sessionRemove":
      let directory = try lease(arguments).root
      if try directoryExists(directory) {
        try manager.removeItem(at: directory)
      }
      return nil
    case "sessionRelease":
      guard let token = arguments["token"] as? String,
            let leased = leases.removeValue(forKey: token)
      else {
        throw StorageFailure.accessDenied
      }
      try leased.release()
      return nil
    default:
      return FlutterMethodNotImplemented
    }
  }

  private func recordID(_ arguments: [String: Any]) throws -> String {
    guard let id = arguments["id"] as? String else { throw StorageFailure.accessDenied }
    let components = id.split(separator: ".", omittingEmptySubsequences: false)
    guard components.count == 2,
          ["telegramProfile", "telegramDatabase", "vaultQuickAccess"].contains(components[0]),
          validHexID(components[1])
    else {
      throw StorageFailure.accessDenied
    }
    return id
  }

  private func validHexID<T: StringProtocol>(_ value: T) -> Bool {
    value.utf8.count == 32 && value.utf8.allSatisfy {
      (48...57).contains($0) || (97...102).contains($0)
    }
  }

  private func installationID() throws -> String {
    let marker = try storageRoot().appendingPathComponent("installation")
    if let mode = try modeOf(marker) {
      guard (mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
        throw StorageFailure.accessDenied
      }
      let attributes = try manager.attributesOfItem(atPath: marker.path)
      guard (attributes[.size] as? NSNumber)?.intValue == 36 else {
        throw StorageFailure.accessDenied
      }
      let data = try Data(contentsOf: marker)
      guard let identifier = String(data: data, encoding: .utf8),
            UUID(uuidString: identifier) != nil
      else {
        throw StorageFailure.accessDenied
      }
      return identifier
    }
    let identifier = UUID().uuidString
    try Data(identifier.utf8).write(to: marker, options: [.atomic, .completeFileProtection])
    return identifier
  }

  private func secretQuery(_ id: String) throws -> [String: Any] {
    let installation = try installationID()
    // Use a new service for presence records so legacy device-bound records
    // cannot be read or replaced as if they had a presence policy.
    let service = requiresUserPresence(id)
      ? "app.tevelum.private-storage.user-presence.v1"
      : "app.tevelum.private-storage.v1"
    return [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: "\(installation).\(id)",
      kSecAttrSynchronizable as String: false,
    ]
  }

  private func requiresUserPresence(_ id: String) -> Bool {
    id.hasPrefix("vaultQuickAccess.")
  }

  private func userPresenceContext(reason: String) -> LAContext {
    let context = LAContext()
    context.localizedReason = reason
    context.localizedFallbackTitle = ""
    return context
  }

  private func readSecret(_ id: String) throws -> Data? {
    var query = try secretQuery(id)
    let context = requiresUserPresence(id)
      ? userPresenceContext(reason: "Tevelum-Tresor entsperren")
      : nil
    defer { context?.invalidate() }
    if let context {
      query[kSecUseAuthenticationContext as String] = context
    }
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var value: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &value)
    if status == errSecItemNotFound { return nil }
    try checkKeychainStatus(status)
    guard let data = value as? Data, !data.isEmpty, data.count <= 4096 else {
      throw StorageFailure.accessDenied
    }
    return data
  }

  private func writeSecret(_ id: String, value: Data) throws {
    var query = try secretQuery(id)
    let context = requiresUserPresence(id)
      ? userPresenceContext(reason: "Geschützten Tevelum-Tresorschlüssel ersetzen")
      : nil
    defer { context?.invalidate() }
    if let context {
      query[kSecUseAuthenticationContext as String] = context
    }
    var item = query
    if context != nil {
      guard let control = SecAccessControlCreateWithFlags(
        nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil
      ) else { throw StorageFailure.unavailable }
      item[kSecAttrAccessControl as String] = control
    } else {
      item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    }
    item[kSecValueData as String] = value
    let status = SecItemAdd(item as CFDictionary, nil)
    if status == errSecDuplicateItem {
      var changes: [String: Any] = [kSecValueData as String: value]
      if context == nil {
        changes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      }
      try checkKeychainStatus(SecItemUpdate(query as CFDictionary, changes as CFDictionary))
    } else {
      try checkKeychainStatus(status)
    }
  }

  private func deleteSecret(_ id: String) throws {
    let status = SecItemDelete(try secretQuery(id) as CFDictionary)
    if status != errSecItemNotFound { try checkKeychainStatus(status) }
  }

  private func checkKeychainStatus(_ status: OSStatus) throws {
    switch status {
    case errSecSuccess:
      return
    case errSecUserCanceled:
      throw KeychainFailure(kind: .unlockCancelled, status: status)
    case errSecInteractionNotAllowed, errSecAuthFailed, errSecDecode:
      throw KeychainFailure(kind: .accessDenied, status: status)
    default:
      throw KeychainFailure(kind: .unavailable, status: status)
    }
  }

  private func acquireSession(_ id: String) throws -> [String: String] {
    let storage = try storageRoot()
    let locks = storage.appendingPathComponent("leases", isDirectory: true)
    let sessions = storage.appendingPathComponent("sessions", isDirectory: true)
    try ensureDirectory(locks)
    try ensureDirectory(sessions)
    let lockFile = locks.appendingPathComponent(id)
    let descriptor = lockFile.withUnsafeFileSystemRepresentation { path in
      guard let path else { return -1 as Int32 }
      return open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
    }
    guard descriptor >= 0 else { throw StorageFailure.unavailable }
    var info = stat()
    guard fstat(descriptor, &info) == 0,
          (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
    else {
      close(descriptor)
      throw StorageFailure.accessDenied
    }
    if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
      let failure: StorageFailure = errno == EWOULDBLOCK ? .sessionInUse : .unavailable
      close(descriptor)
      throw failure
    }
    let leased = SessionLease(
      root: sessions.appendingPathComponent(id, isDirectory: true),
      descriptor: descriptor
    )
    let token = UUID().uuidString
    leases[token] = leased
    return [
      "token": token,
      "databaseDirectory": leased.database.path,
      "filesDirectory": leased.files.path,
    ]
  }

  private func lease(_ arguments: [String: Any]) throws -> SessionLease {
    guard let token = arguments["token"] as? String, let leased = leases[token] else {
      throw StorageFailure.accessDenied
    }
    return leased
  }

  private func storageRoot() throws -> URL {
    var root = try manager
      .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent(PrivateStoragePaths.rootName, isDirectory: true)
    try ensureDirectory(root)
    var flags = URLResourceValues()
    flags.isExcludedFromBackup = true
    try root.setResourceValues(flags)
    guard try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    else { throw StorageFailure.unavailable }
    return root
  }

  private func ensureDirectory(_ url: URL) throws {
    if try !directoryExists(url) {
      try manager.createDirectory(
        at: url, withIntermediateDirectories: false,
        attributes: [
          .protectionKey: FileProtectionType.complete,
          .posixPermissions: 0o700,
        ]
      )
    }
    guard try directoryExists(url) else { throw StorageFailure.unavailable }
    try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
  }

  private func directoryExists(_ url: URL) throws -> Bool {
    guard let mode = try modeOf(url) else { return false }
    guard (mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
      throw StorageFailure.accessDenied
    }
    return true
  }

  private func modeOf(_ url: URL) throws -> mode_t? {
    var info = stat()
    let status = url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return -1 as Int32 }
      return lstat(path, &info)
    }
    if status == 0 { return info.st_mode }
    if errno == ENOENT { return nil }
    throw StorageFailure.unavailable
  }
}

private final class SessionLease {
  let root: URL
  private let descriptor: Int32

  init(root: URL, descriptor: Int32) {
    self.root = root
    self.descriptor = descriptor
  }

  var database: URL { root.appendingPathComponent("database", isDirectory: true) }
  var files: URL { root.appendingPathComponent("files", isDirectory: true) }

  func release() throws {
    if close(descriptor) != 0 { throw StorageFailure.unavailable }
  }
}
