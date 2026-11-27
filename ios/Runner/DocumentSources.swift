import Darwin
import Flutter
import UIKit
import UniformTypeIdentifiers

/// Exposes selected files as read-only, process-local leases, without a
/// sandbox copy or provider paths crossing the Flutter channel.
final class DocumentSources: NSObject, UIDocumentPickerDelegate {
  private static let maxChunk = 1024 * 1024
  private static let maxSources = 10_000

  private let worker = DispatchQueue(label: "app.tevelum.document-sources")
  // Access sources only on worker; the picker is owned by the main thread.
  private var sources: [String: DocumentReadLease] = [:]
  private var pickerResult: FlutterResult?

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "pickSources":
      let multiple = arguments["multiple"] as? Bool ?? false
      DispatchQueue.main.async { self.pick(multiple: multiple, result: result) }
    case "read", "rewind", "close":
      dispatch(result) {
        guard let token = arguments["token"] as? String,
              let source = self.sources[token]
        else { throw DocumentSourceFailure.ioFailure }
        switch call.method {
        case "read":
          guard let maxBytes = arguments["maxBytes"] as? Int,
                (1...Self.maxChunk).contains(maxBytes)
          else { throw DocumentSourceFailure.limitExceeded }
          return FlutterStandardTypedData(bytes: try source.read(maxBytes: maxBytes))
        case "rewind":
          source.rewind()
        default:
          self.sources.removeValue(forKey: token)
        }
        return nil
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func pick(multiple: Bool, result: @escaping FlutterResult) {
    guard pickerResult == nil else {
      result(FlutterError(code: "busy", message: nil, details: nil))
      return
    }
    guard let presenter = foregroundPresenter() else {
      result(FlutterError(code: "unavailable", message: nil, details: nil))
      return
    }
    let picker: UIDocumentPickerViewController
    if #available(iOS 14.0, *) {
      picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
    } else {
      picker = UIDocumentPickerViewController(documentTypes: ["public.item"], in: .open)
    }
    pickerResult = result
    picker.delegate = self
    picker.allowsMultipleSelection = multiple
    presenter.present(picker, animated: true)
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    guard let result = pickerResult else { return }
    pickerResult = nil
    dispatch(result) {
      guard urls.count <= Self.maxSources else { throw DocumentSourceFailure.limitExceeded }
      var seen = Set<URL>()
      let unique = urls.filter { seen.insert($0).inserted }
      guard unique.count <= Self.maxSources - self.sources.count else {
        throw DocumentSourceFailure.limitExceeded
      }
      // Publish leases only after every selection was validated.
      let selected = try unique.map { url in
        (token: UUID().uuidString, lease: try DocumentReadLease(url: url))
      }
      for entry in selected { self.sources[entry.token] = entry.lease }
      return selected.map { entry in
        ["token": entry.token, "name": entry.lease.name, "size": entry.lease.size] as [String: Any]
      }
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let result = pickerResult
    pickerResult = nil
    result?([])
  }

  private func foregroundPresenter() -> UIViewController? {
    let roots = UIApplication.shared.connectedScenes.compactMap { scene -> UIViewController? in
      guard let scene = scene as? UIWindowScene, scene.activationState == .foregroundActive else {
        return nil
      }
      return scene.windows.first(where: \.isKeyWindow)?.rootViewController
    }
    guard roots.count == 1, var presenter = roots.first else { return nil }
    while let presented = presenter.presentedViewController {
      guard !presented.isBeingDismissed else { return nil }
      presenter = presented
    }
    return presenter.viewIfLoaded?.window == nil ? nil : presenter
  }

  private func dispatch(_ result: @escaping FlutterResult, operation: @escaping () throws -> Any?) {
    worker.async {
      let value: Any?
      do {
        value = try operation()
      } catch let failure as DocumentSourceFailure {
        value = FlutterError(code: failure.rawValue, message: nil, details: nil)
      } catch {
        value = FlutterError(code: "ioFailure", message: nil, details: nil)
      }
      DispatchQueue.main.async { result(value) }
    }
  }
}

private enum DocumentSourceFailure: String, Error {
  case ioFailure, limitExceeded
}

private final class DocumentReadLease {
  let name: String
  var size: Int64 { identity.size }

  private let url: URL
  private let identity: DocumentFileIdentity
  private var offset: Int64 = 0

  init(url: URL) throws {
    guard url.isFileURL, !url.lastPathComponent.isEmpty else {
      throw DocumentSourceFailure.ioFailure
    }
    self.identity = try Self.withCoordinatedFile(url) { _, identity in identity }
    self.url = url
    self.name = url.lastPathComponent
  }

  func rewind() {
    offset = 0
  }

  func read(maxBytes: Int) throws -> Data {
    let data = try Self.withCoordinatedFile(url) { fd, current in
      guard current == self.identity else { throw DocumentSourceFailure.ioFailure }
      let count = Int(min(Int64(maxBytes), self.size - self.offset))
      guard count > 0 else { return Data() }
      var data = Data(count: count)
      try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
        guard let address = bytes.baseAddress else { throw DocumentSourceFailure.ioFailure }
        var completed = 0
        while completed < count {
          let read = pread(
            fd, address.advanced(by: completed), count - completed, self.offset + Int64(completed)
          )
          if read < 0 && errno == EINTR { continue }
          guard read > 0 else { throw DocumentSourceFailure.ioFailure }
          completed += read
        }
      }
      guard try DocumentFileIdentity(fd: fd) == self.identity else {
        throw DocumentSourceFailure.ioFailure
      }
      return data
    }
    offset += Int64(data.count)
    return data
  }

  private static func withCoordinatedFile<T>(
    _ url: URL,
    operation: @escaping (Int32, DocumentFileIdentity) throws -> T
  ) throws -> T {
    guard url.startAccessingSecurityScopedResource() else {
      throw DocumentSourceFailure.ioFailure
    }
    defer { url.stopAccessingSecurityScopedResource() }
    let coordinator = NSFileCoordinator(filePresenter: nil)
    var coordinationError: NSError?
    var result: Result<T, Error>?
    coordinator.coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordinationError) {
      coordinated in
      result = Result {
        let fd = coordinated.withUnsafeFileSystemRepresentation { path in
          guard let path else { return Int32(-1) }
          return Darwin.open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { throw DocumentSourceFailure.ioFailure }
        defer { Darwin.close(fd) }
        return try operation(fd, DocumentFileIdentity(fd: fd))
      }
    }
    guard coordinationError == nil, let result else { throw DocumentSourceFailure.ioFailure }
    return try result.get()
  }
}

private struct DocumentFileIdentity: Equatable {
  let size: Int64
  let device: Int32
  let inode: UInt64
  let modifiedSeconds: Int
  let modifiedNanos: Int
  let changedSeconds: Int
  let changedNanos: Int

  init(fd: Int32) throws {
    var info = stat()
    guard fstat(fd, &info) == 0,
          (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
          info.st_size >= 0
    else { throw DocumentSourceFailure.ioFailure }
    size = info.st_size
    device = info.st_dev
    inode = info.st_ino
    modifiedSeconds = info.st_mtimespec.tv_sec
    modifiedNanos = info.st_mtimespec.tv_nsec
    changedSeconds = info.st_ctimespec.tv_sec
    changedNanos = info.st_ctimespec.tv_nsec
  }
}
