import Flutter
import Foundation
import UIKit
import UniformTypeIdentifiers
import tally_llm_native

/// Flutter SwiftPM plugin anchor for `tally_llm_native`, iOS background task
/// bridge (`UIApplication.beginBackgroundTask`), and local model storage
/// utilities (`NSURLIsExcludedFromBackupKey` and `UIDocumentPickerViewController`).
public final class TallyLlmPlugin: NSObject, FlutterPlugin {
  private static let backgroundChannelName = "com.zhangaccounting.tally_llm/background"
  private static let storageChannelName = "com.zhangaccounting.tally_llm/storage"

  private let channel: FlutterMethodChannel
  private let storageHandler = TallyStorageChannelHandler()
  private var activeTasks: [Int: UIBackgroundTaskIdentifier] = [:]
  private var nextFallbackToken: Int = 1_000_000

  private init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    // Keep a live reference into tally_llm_native so Xcode links and embeds
    // the dynamic XCFramework for dart:ffi lookup in all build configurations.
    _ = tally_abi_version()

    let backgroundChannel = FlutterMethodChannel(
      name: backgroundChannelName,
      binaryMessenger: registrar.messenger()
    )
    let backgroundInstance = TallyLlmPlugin(channel: backgroundChannel)
    registrar.addMethodCallDelegate(backgroundInstance, channel: backgroundChannel)

    let storageChannel = FlutterMethodChannel(
      name: storageChannelName,
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(backgroundInstance.storageHandler, channel: storageChannel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "beginBackgroundTask":
      let token = extractToken(from: call.arguments) ?? allocateFallbackToken()
      beginBackgroundTask(token: token, result: result)
    case "endBackgroundTask":
      if let token = extractToken(from: call.arguments) {
        endBackgroundTask(token: token)
      } else {
        endAllBackgroundTasks()
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func extractToken(from arguments: Any?) -> Int? {
    if let token = arguments as? Int {
      return token
    }
    if let dict = arguments as? [String: Any], let token = dict["token"] as? Int {
      return token
    }
    return nil
  }

  private func allocateFallbackToken() -> Int {
    nextFallbackToken += 1
    return nextFallbackToken
  }

  private func beginBackgroundTask(token: Int, result: @escaping FlutterResult) {
    // End only any stale task sharing the exact same token; never clobber a
    // distinct concurrent/newer background task token.
    endBackgroundTask(token: token)

    var taskId: UIBackgroundTaskIdentifier = .invalid
    taskId = UIApplication.shared.beginBackgroundTask(
      withName: "tally_llm_grace_unload_\(token)"
    ) { [weak self] in
      // UIKit invokes expirationHandler synchronously on the main thread just
      // before suspending or terminating the app. First verify that this
      // exact (token, taskId) entry is still the live active task before
      // broadcasting native cancellation or notifying Dart, and always end
      // taskId synchronously without dispatching async or blocking on Dart.
      if let self = self {
        guard taskId != .invalid, self.activeTasks[token] == taskId else {
          if taskId != .invalid {
            UIApplication.shared.endBackgroundTask(taskId)
          }
          return
        }
        self.activeTasks.removeValue(forKey: token)
        tally_signal_global_cancel()
        self.channel.invokeMethod("onBackgroundTaskExpired", arguments: token)
        UIApplication.shared.endBackgroundTask(taskId)
      } else if taskId != .invalid {
        UIApplication.shared.endBackgroundTask(taskId)
      }
    }

    let granted = (taskId != .invalid)
    if granted {
      activeTasks[token] = taskId
    }

    let remaining = UIApplication.shared.backgroundTimeRemaining
    let boundedRemaining: Double =
      (remaining.isFinite && remaining >= 0.0 && remaining < 86_400.0)
      ? remaining
      : -1.0

    result([
      "granted": granted,
      "token": token,
      "remainingSeconds": boundedRemaining,
    ])
  }

  private func endBackgroundTask(token: Int) {
    guard let id = activeTasks.removeValue(forKey: token) else {
      return
    }
    if id != .invalid {
      UIApplication.shared.endBackgroundTask(id)
    }
  }

  private func endAllBackgroundTasks() {
    let tasks = activeTasks
    activeTasks.removeAll()
    for (_, id) in tasks where id != .invalid {
      UIApplication.shared.endBackgroundTask(id)
    }
  }
}

/// Thin native handler for iCloud backup exclusion and zero-dependency iOS
/// document picking (`UIDocumentPickerViewController`).
private final class TallyStorageChannelHandler: NSObject,
  FlutterPlugin,
  UIDocumentPickerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  private var pendingPickResult: FlutterResult?
  private var pendingPickMaxBytes: Int64?

  static func register(with registrar: FlutterPluginRegistrar) {
    // Registered via TallyLlmPlugin.register(with:).
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "excludeFromBackup":
      handleExcludeFromBackup(arguments: call.arguments, result: result)
    case "pickLocalGgufFile":
      handlePickLocalGgufFile(arguments: call.arguments, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func handleExcludeFromBackup(arguments: Any?, result: @escaping FlutterResult) {
    guard let dict = arguments as? [String: Any],
      let path = dict["path"] as? String,
      !path.isEmpty
    else {
      result(
        FlutterError(
          code: "INVALID_ARG",
          message: "excludeFromBackup requires a non-empty path",
          details: nil
        )
      )
      return
    }

    var url = URL(fileURLWithPath: path)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    do {
      try url.setResourceValues(values)
      result(true)
    } catch {
      result(
        FlutterError(
          code: "EXCLUDE_BACKUP_FAILED",
          message: "Failed to exclude path from backup: \(error.localizedDescription)",
          details: path
        )
      )
    }
  }

  private func handlePickLocalGgufFile(arguments: Any?, result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(nil)
        return
      }
      if self.pendingPickResult != nil {
        result(
          FlutterError(
            code: "PENDING_PICK",
            message: "A file picker session is already active",
            details: nil
          )
        )
        return
      }
      guard let presenter = self.topViewController() else {
        result(
          FlutterError(
            code: "NO_VIEW_CONTROLLER",
            message: "Unable to locate an active view controller for document picker",
            details: nil
          )
        )
        return
      }

      var maxBytes: Int64?
      if let dict = arguments as? [String: Any], let rawMax = dict["maxBytes"] as? NSNumber {
        let value = rawMax.int64Value
        if value > 0 {
          maxBytes = value
        }
      }

      self.pendingPickResult = result
      self.pendingPickMaxBytes = maxBytes

      let picker = UIDocumentPickerViewController(
        forOpeningContentTypes: [UTType.data, UTType.item],
        asCopy: false
      )
      picker.delegate = self
      picker.allowsMultipleSelection = false
      picker.presentationController?.delegate = self
      presenter.present(picker, animated: true)
    }
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    guard let callback = consumePendingResult() else { return }
    let maxBytes = pendingPickMaxBytes
    pendingPickMaxBytes = nil

    guard let sourceUrl = urls.first else {
      callback(nil)
      return
    }

    DispatchQueue.global(qos: .userInitiated).async {
      let accessed = sourceUrl.startAccessingSecurityScopedResource()
      defer {
        if accessed {
          sourceUrl.stopAccessingSecurityScopedResource()
        }
      }

      let tempDir = FileManager.default.temporaryDirectory
      let tempUrl = tempDir.appendingPathComponent("tally_import_\(UUID().uuidString).gguf")

      do {
        if let limit = maxBytes,
          let attrs = try? FileManager.default.attributesOfItem(atPath: sourceUrl.path),
          let fileSize = attrs[.size] as? NSNumber,
          fileSize.int64Value > limit
        {
          DispatchQueue.main.async {
            callback(
              FlutterError(
                code: "FILE_TOO_LARGE",
                message: "Selected file exceeds expected size limit",
                details: nil
              )
            )
          }
          return
        }

        let reader = try FileHandle(forReadingFrom: sourceUrl)
        defer { try? reader.close() }

        FileManager.default.createFile(atPath: tempUrl.path, contents: nil)
        let writer = try FileHandle(forWritingTo: tempUrl)
        var writerClosed = false
        defer {
          if !writerClosed {
            try? writer.close()
          }
        }

        var copiedBytes: Int64 = 0
        let chunkSize = 256 * 1024
        while true {
          let chunk = try reader.read(upToCount: chunkSize) ?? Data()
          if chunk.isEmpty {
            break
          }
          copiedBytes += Int64(chunk.count)
          if let limit = maxBytes, copiedBytes > limit {
            try? writer.close()
            writerClosed = true
            try? FileManager.default.removeItem(at: tempUrl)
            DispatchQueue.main.async {
              callback(
                FlutterError(
                  code: "FILE_TOO_LARGE",
                  message: "Selected file exceeds expected size limit",
                  details: nil
                )
              )
            }
            return
          }
          try writer.write(contentsOf: chunk)
        }

        try writer.close()
        writerClosed = true

        // Exclude temporary staging file from backup as well.
        var excludedUrl = tempUrl
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excludedUrl.setResourceValues(values)

        let displayName = sourceUrl.lastPathComponent
        DispatchQueue.main.async {
          callback([
            "path": tempUrl.path,
            "displayName": displayName,
            "isTemporaryCopy": true,
          ])
        }
      } catch {
        try? FileManager.default.removeItem(at: tempUrl)
        DispatchQueue.main.async {
          callback(
            FlutterError(
              code: "IMPORT_COPY_FAILED",
              message: "Failed to read selected file: \(error.localizedDescription)",
              details: nil
            )
          )
        }
      }
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pendingPickMaxBytes = nil
    consumePendingResult()?(nil)
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    pendingPickMaxBytes = nil
    consumePendingResult()?(nil)
  }

  private func consumePendingResult() -> FlutterResult? {
    let callback = pendingPickResult
    pendingPickResult = nil
    return callback
  }

  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let activeScene =
      scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    let window =
      activeScene?.windows.first { $0.isKeyWindow } ?? activeScene?.windows.first
    var controller = window?.rootViewController
    while let presented = controller?.presentedViewController {
      controller = presented
    }
    return controller
  }
}
