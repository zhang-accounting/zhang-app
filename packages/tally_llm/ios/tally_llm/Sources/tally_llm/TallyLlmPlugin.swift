import Flutter
import UIKit
import tally_llm_native

/// Flutter SwiftPM plugin anchor for `tally_llm_native` and iOS background
/// task bridge (`UIApplication.beginBackgroundTask`) so the 15-second grace
/// unload window can reliably release Metal/model buffers before suspension.
public final class TallyLlmPlugin: NSObject, FlutterPlugin {
  private static let channelName = "com.zhangaccounting.tally_llm/background"

  private let channel: FlutterMethodChannel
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

    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = TallyLlmPlugin(channel: channel)
    registrar.addMethodCallDelegate(instance, channel: channel)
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
