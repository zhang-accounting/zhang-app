import Flutter
import UIKit
import tally_llm_native

/// Flutter SwiftPM plugin anchor for `tally_llm_native` and iOS background
/// task bridge (`UIApplication.beginBackgroundTask`) so the 15-second grace
/// unload window can reliably release Metal/model buffers before suspension.
public final class TallyLlmPlugin: NSObject, FlutterPlugin {
  private static let channelName = "com.zhangaccounting.tally_llm/background"

  private let channel: FlutterMethodChannel
  private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid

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
      beginBackgroundTask(result: result)
    case "endBackgroundTask":
      endBackgroundTask()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func beginBackgroundTask(result: @escaping FlutterResult) {
    endBackgroundTask()
    var taskId: UIBackgroundTaskIdentifier = .invalid
    taskId = UIApplication.shared.beginBackgroundTask(
      withName: "tally_llm_grace_unload"
    ) { [weak self] in
      DispatchQueue.main.async {
        guard let self = self else {
          if taskId != .invalid {
            UIApplication.shared.endBackgroundTask(taskId)
          }
          return
        }
        self.channel.invokeMethod("onBackgroundTaskExpired", arguments: nil)
        self.endBackgroundTask()
      }
    }
    backgroundTaskId = taskId
    result(taskId != .invalid)
  }

  private func endBackgroundTask() {
    if backgroundTaskId != .invalid {
      let id = backgroundTaskId
      backgroundTaskId = .invalid
      UIApplication.shared.endBackgroundTask(id)
    }
  }
}
