import AVKit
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
  private var pickerRequest: DocumentPickerRequest?
  private var videoOpen = false

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "pickSources":
      let multiple = arguments["multiple"] as? Bool ?? false
      DispatchQueue.main.async { self.pick(multiple: multiple, result: result) }
    case "exportFiles":
      let paths = arguments["paths"] as? [String] ?? []
      DispatchQueue.main.async { self.export(paths: paths, result: result) }
    case "previewVideo":
      let path = arguments["path"] as? String ?? ""
      DispatchQueue.main.async { self.previewVideo(path: path, result: result) }
    case "cacheAvailableBytes":
      dispatch(result) {
        let cache = try FileManager.default.url(
          for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        )
        let values = try cache.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        guard let free = values.volumeAvailableCapacity, free >= 0 else {
          throw DocumentSourceFailure.ioFailure
        }
        return free
      }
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
    guard let request = beginPicker(result) else { return }
    let picker: UIDocumentPickerViewController
    if #available(iOS 14.0, *) {
      picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
    } else {
      picker = UIDocumentPickerViewController(documentTypes: ["public.item"], in: .open)
    }
    picker.allowsMultipleSelection = multiple
    present(picker, request: request)
  }

  private func export(paths: [String], result: @escaping FlutterResult) {
    guard !paths.isEmpty, paths.count <= Self.maxSources else {
      result(FlutterError(code: "limitExceeded", message: nil, details: nil))
      return
    }
    guard let request = beginPicker(result, exportCount: paths.count) else { return }
    worker.async {
      let staged = Result { try Self.exportURLs(paths) }
      DispatchQueue.main.async {
        switch staged {
        case .failure:
          self.finish(request, value: self.ioFailure())
        case .success(let urls):
          let picker: UIDocumentPickerViewController
          if #available(iOS 14.0, *) {
            picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
          } else {
            picker = UIDocumentPickerViewController(urls: urls, in: .exportToService)
          }
          self.present(picker, request: request)
        }
      }
    }
  }

  private func previewVideo(path: String, result: @escaping FlutterResult) {
    guard !videoOpen, pickerRequest == nil else {
      result(FlutterError(code: "busy", message: nil, details: nil))
      return
    }
    guard let url = try? Self.exportURLs([path]).first,
          let presenter = foregroundPresenter() else {
      result(ioFailure())
      return
    }
    videoOpen = true
    let preview = VideoPreview(url: url) { [weak self] playable in
      self?.videoOpen = false
      result(playable)
    }
    let navigation = UINavigationController(rootViewController: preview)
    navigation.modalPresentationStyle = .fullScreen
    presenter.present(navigation, animated: true)
  }

  private func beginPicker(
    _ result: @escaping FlutterResult, exportCount: Int? = nil
  ) -> DocumentPickerRequest? {
    guard pickerRequest == nil, !videoOpen else {
      result(FlutterError(code: "busy", message: nil, details: nil))
      return nil
    }
    let request = DocumentPickerRequest(result: result, exportCount: exportCount)
    pickerRequest = request
    return request
  }

  private func present(_ picker: UIDocumentPickerViewController, request: DocumentPickerRequest) {
    guard let presenter = foregroundPresenter() else {
      finish(request, value: FlutterError(code: "unavailable", message: nil, details: nil))
      return
    }
    request.controller = picker
    picker.delegate = self
    presenter.present(picker, animated: true)
  }

  private func finish(_ request: DocumentPickerRequest, value: Any?) {
    pickerRequest = nil
    request.result(value)
  }

  /// Rebuild paths from the allowed private roots. Every file must be a
  /// regular file directly inside the same TVL stage.
  private static func exportURLs(_ paths: [String]) throws -> [URL] {
    let manager = FileManager.default
    let cache = manager.urls(for: .cachesDirectory, in: .userDomainMask).first
    let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    let roots = [
      cache.map { ExportRoot(base: $0, components: []) },
      support.map { ExportRoot(base: $0, components: PrivateStoragePaths.restoreScratchComponents) },
    ].compactMap { $0 }
    var openedStage: URL?
    var stageFD: Int32 = -1
    defer { if stageFD >= 0 { Darwin.close(stageFD) } }
    var seen = Set<String>()
    return try paths.map { path in
      let parts = path.split(separator: "/", omittingEmptySubsequences: false)
      guard path.hasPrefix("/"), !path.utf8.contains(0), parts.count >= 4,
            parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
      else { throw DocumentSourceFailure.ioFailure }
      let file = String(parts[parts.count - 1])
      let stage = String(parts[parts.count - 2])
      let parentPath = parts.dropLast(2).joined(separator: "/")
      guard let root = roots.first(where: { parentPath == $0.path || parentPath == $0.url.path }),
            stage.hasPrefix("tvl-stage-"), stage.count > "tvl-stage-".count,
            seen.insert(file).inserted
      else { throw DocumentSourceFailure.ioFailure }

      let stageURL = root.url.appendingPathComponent(stage, isDirectory: true)
      if let openedStage {
        guard stageURL == openedStage else { throw DocumentSourceFailure.ioFailure }
      } else {
        stageFD = try root.openStage(stage)
        openedStage = stageURL
      }

      var info = stat()
      let status = file.withCString { fstatat(stageFD, $0, &info, AT_SYMLINK_NOFOLLOW) }
      guard status == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
            info.st_nlink == 1
      else { throw DocumentSourceFailure.ioFailure }
      return stageURL.appendingPathComponent(file, isDirectory: false)
    }
  }

  private struct ExportRoot {
    let path: String
    let url: URL
    private let canonicalBase: URL
    private let components: [String]

    init(base: URL, components: [String]) {
      let canonicalBase = base.resolvingSymlinksInPath().standardizedFileURL
      self.canonicalBase = canonicalBase
      self.components = components
      path = components.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }.path
      url = components.reduce(canonicalBase) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    func openStage(_ stage: String) throws -> Int32 {
      let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      var directory = canonicalBase.path.withCString { Darwin.open($0, flags) }
      guard directory >= 0 else { throw DocumentSourceFailure.ioFailure }
      // Resolve the system base above. Open each app-owned directory without
      // following links, relative to its already checked parent descriptor.
      for component in components + [stage] {
        let child = component.withCString { Darwin.openat(directory, $0, flags) }
        Darwin.close(directory)
        guard child >= 0 else { throw DocumentSourceFailure.ioFailure }
        directory = child
      }
      return directory
    }
  }

  private func ioFailure() -> FlutterError {
    FlutterError(code: "ioFailure", message: nil, details: nil)
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    guard let request = pickerRequest, request.controller === controller else { return }
    if let count = request.exportCount {
      // The picker copies the files. An incomplete callback does not authorize
      // deleting the staged originals, even if a provider copied some files.
      if urls.count == count {
        finish(request, value: true)
      } else {
        finish(request, value: ioFailure())
      }
      return
    }
    pickerRequest = nil
    dispatch(request.result) {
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
    guard let request = pickerRequest, request.controller === controller else { return }
    if request.exportCount != nil {
      finish(request, value: false)
    } else {
      finish(request, value: [String]())
    }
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

private final class VideoPreview: UIViewController {
  private let playerView = AVPlayerViewController()
  private var completion: ((Bool) -> Void)?

  init(url: URL, completion: @escaping (Bool) -> Void) {
    self.completion = completion
    super.init(nibName: nil, bundle: nil)
    playerView.player = AVPlayer(url: url)
    playerView.allowsPictureInPicturePlayback = false
    playerView.player?.allowsExternalPlayback = false
  }

  required init?(coder: NSCoder) { return nil }

  override func viewDidLoad() {
    super.viewDidLoad()
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      title: "Schließen", style: .done, target: self, action: #selector(close)
    )
    addChild(playerView)
    view.addSubview(playerView.view)
    playerView.view.frame = view.bounds
    playerView.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    playerView.didMove(toParent: self)
  }

  @objc private func close() { dismiss(animated: true) }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    guard isBeingDismissed || navigationController?.isBeingDismissed == true ||
          view.window == nil else { return }
    let playable = playerView.player?.currentItem?.status != .failed
    playerView.player?.pause()
    playerView.player = nil
    completion?(playable)
    completion = nil
  }
}

private final class DocumentPickerRequest {
  let result: FlutterResult
  let exportCount: Int?
  weak var controller: UIDocumentPickerViewController?

  init(result: @escaping FlutterResult, exportCount: Int?) {
    self.result = result
    self.exportCount = exportCount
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
