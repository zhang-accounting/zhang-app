import Flutter
import UIKit
import tally_llm_native

/// Minimal Flutter plugin anchor for the SwiftPM-integrated `tally_llm_native`
/// XCFramework. Referencing `tally_abi_version()` guarantees Xcode links and
/// embeds the dynamic framework so `dart:ffi` resolves all C-ABI symbols in
/// Debug, Profile, and Release builds.
public final class TallyLlmPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    _ = tally_abi_version()
  }
}
