import AVFoundation
import Flutter
import Foundation
import ImageIO
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import Vision

/// Thread-safe cancellation token bridging main-thread `cancelActiveScan` calls
/// with background ImageIO loading and `VNRecognizeTextRequest` execution.
private final class TallyOcrCancelToken {
  private let lock = NSLock()
  private var cancelled = false
  private weak var request: VNRecognizeTextRequest?
  private weak var progress: Progress?

  var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }

  func attach(request: VNRecognizeTextRequest) -> Bool {
    lock.lock()
    if cancelled {
      lock.unlock()
      request.cancel()
      return false
    }
    self.request = request
    lock.unlock()
    return true
  }

  func attach(progress: Progress) -> Bool {
    lock.lock()
    if cancelled {
      lock.unlock()
      progress.cancel()
      return false
    }
    self.progress = progress
    lock.unlock()
    return true
  }

  func cancel() {
    lock.lock()
    cancelled = true
    let req = request
    let prog = progress
    request = nil
    progress = nil
    lock.unlock()

    prog?.cancel()
    req?.cancel()
  }
}

/// Single-consumption mutable container for captured camera media so the
/// background decode closure never retains strong references to the original
/// `UIImage` or temporary file URL once thumbnail extraction finishes.
private final class OneShotCameraMediaBox {
  private let lock = NSLock()
  private var imageUrl: URL?
  private var image: UIImage?

  init(imageUrl: URL?, image: UIImage?) {
    self.imageUrl = imageUrl
    self.image = image
  }

  func take() -> (URL?, UIImage?) {
    lock.lock()
    defer { lock.unlock() }
    let takenUrl = imageUrl
    let takenImage = image
    imageUrl = nil
    image = nil
    return (takenUrl, takenImage)
  }

  func discard(deleteOwnedFile: (URL?) -> Void) {
    let (url, _) = take()
    deleteOwnedFile(url)
  }
}

/// Single-consumption mutable container for `PHPicker` fallback image bytes so
/// raw encoded `Data` is released before Vision executes.
private final class OneShotDataBox {
  private let lock = NSLock()
  private var data: Data?

  init(_ data: Data) {
    self.data = data
  }

  func take() -> Data? {
    lock.lock()
    defer { lock.unlock() }
    let taken = data
    data = nil
    return taken
  }
}

/// Pure-SwiftPM offline receipt OCR handler using Apple `Vision`
/// (`VNRecognizeTextRequest`), `ImageIO` downsampling, `UIImagePickerController`,
/// and zero-permission `PHPickerViewController`.
internal final class TallyOcrChannelHandler: NSObject,
  FlutterPlugin,
  UIImagePickerControllerDelegate,
  UINavigationControllerDelegate,
  PHPickerViewControllerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  private enum ScanPhase {
    case idle
    case awaitingPermission
    case presentingPicker
    case runningOcr
  }

  private struct ActiveScanContext {
    let scanId: Int
    let maxDimension: Int
    let cancelToken: TallyOcrCancelToken
    let startedAt: CFAbsoluteTime
  }

  private struct PreparedVisionImage {
    let cgImage: CGImage
    let orientation: CGImagePropertyOrientation
  }

  private static let engineName = "apple_vision"
  private static let minAllowedDimension = 256
  private static let defaultMaxDimension = 1600
  private static let maxAllowedDimension = 1600
  private static let lineGroupingHeightRatio: CGFloat = 0.55

  private var nextScanId: Int = 0
  private var activeScanId: Int = 0
  private var scanPhase: ScanPhase = .idle
  private var pendingResult: FlutterResult?
  private var activeCancelToken: TallyOcrCancelToken?
  private var activeMaxDimension: Int = defaultMaxDimension
  private var scanStartedAt: CFAbsoluteTime = 0
  private weak var activePicker: UIViewController?

  static func register(with registrar: FlutterPluginRegistrar) {
    // Registered via TallyLlmPlugin.register(with:).
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "scanFromCamera":
      let maxDim = parseMaxDimension(from: call.arguments)
      handleScanFromCamera(maxDimension: maxDim, result: result)
    case "scanFromGallery":
      let maxDim = parseMaxDimension(from: call.arguments)
      handleScanFromGallery(maxDimension: maxDim, result: result)
    case "cancelActiveScan":
      handleCancelActiveScan(result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Clamps caller-requested max dimension strictly within `256...1600` to keep
  /// decoded image memory tightly bounded on iOS.
  private func parseMaxDimension(from arguments: Any?) -> Int {
    if let dict = arguments as? [String: Any],
      let raw = dict["maxImageDimension"] as? NSNumber
    {
      let val = raw.intValue
      if val > 0 {
        return min(max(val, Self.minAllowedDimension), Self.maxAllowedDimension)
      }
    }
    return Self.defaultMaxDimension
  }

  // MARK: - Camera & Gallery Entry Points

  private func handleScanFromCamera(maxDimension: Int, result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(Self.cancelledPayload(elapsedMs: 0))
        return
      }
      if !self.prepareNewScanOrReject(result: result) {
        return
      }

      guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
        result(
          FlutterError(
            code: "CAMERA_UNAVAILABLE",
            message: "Camera is not available on this device",
            details: nil
          )
        )
        return
      }

      let status = AVCaptureDevice.authorizationStatus(for: .video)
      switch status {
      case .authorized:
        self.beginCameraPresentation(maxDimension: maxDimension, result: result)
      case .notDetermined:
        let scanId = self.startTrackedScan(
          maxDimension: maxDimension,
          phase: .awaitingPermission,
          result: result
        )
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
          DispatchQueue.main.async {
            guard let self = self else { return }
            guard self.activeScanId == scanId,
              self.pendingResult != nil,
              self.activeCancelToken?.isCancelled != true
            else {
              return
            }
            if !granted {
              self.finishActiveScan(
                scanId: scanId,
                value: FlutterError(
                  code: "PERMISSION_DENIED",
                  message: "Camera permission was denied",
                  details: nil
                )
              )
              return
            }
            self.presentCameraPicker(for: scanId)
          }
        }
      case .denied, .restricted:
        result(
          FlutterError(
            code: "PERMISSION_DENIED",
            message: "Camera permission is denied or restricted",
            details: nil
          )
        )
      @unknown default:
        result(
          FlutterError(
            code: "PERMISSION_DENIED",
            message: "Camera permission is unavailable",
            details: nil
          )
        )
      }
    }
  }

  private func beginCameraPresentation(maxDimension: Int, result: @escaping FlutterResult) {
    let scanId = startTrackedScan(
      maxDimension: maxDimension,
      phase: .presentingPicker,
      result: result
    )
    presentCameraPicker(for: scanId)
  }

  private func presentCameraPicker(for scanId: Int) {
    guard activeScanId == scanId, pendingResult != nil else { return }

    // Re-check camera availability right before assigning `picker.sourceType = .camera`
    // (covers async return from first-time AVCaptureDevice.requestAccess).
    guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
      finishActiveScan(
        scanId: scanId,
        value: FlutterError(
          code: "CAMERA_UNAVAILABLE",
          message: "Camera is not available on this device",
          details: nil
        )
      )
      return
    }

    guard let presenter = tallyActiveForegroundPresenter() else {
      finishActiveScan(
        scanId: scanId,
        value: FlutterError(
          code: "NO_VIEW_CONTROLLER",
          message: "No foreground-active view controller available to present camera",
          details: nil
        )
      )
      return
    }

    let picker = UIImagePickerController()
    picker.sourceType = .camera
    picker.mediaTypes = [UTType.image.identifier]
    picker.cameraCaptureMode = .photo
    picker.allowsEditing = false
    picker.delegate = self
    picker.presentationController?.delegate = self
    scanPhase = .presentingPicker
    activePicker = picker

    presentTrackedPicker(picker, from: presenter, scanId: scanId, kind: "Camera")
  }

  private func handleScanFromGallery(maxDimension: Int, result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(Self.cancelledPayload(elapsedMs: 0))
        return
      }
      if !self.prepareNewScanOrReject(result: result) {
        return
      }

      guard let presenter = tallyActiveForegroundPresenter() else {
        result(
          FlutterError(
            code: "NO_VIEW_CONTROLLER",
            message: "No foreground-active view controller available to present photo picker",
            details: nil
          )
        )
        return
      }

      let scanId = self.startTrackedScan(
        maxDimension: maxDimension,
        phase: .presentingPicker,
        result: result
      )
      var config = PHPickerConfiguration()
      config.filter = .images
      config.selectionLimit = 1
      config.preferredAssetRepresentationMode = .compatible

      let picker = PHPickerViewController(configuration: config)
      picker.delegate = self
      picker.presentationController?.delegate = self
      self.activePicker = picker

      self.presentTrackedPicker(picker, from: presenter, scanId: scanId, kind: "Photo picker")
    }
  }

  private func handleCancelActiveScan(result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(nil)
        return
      }
      let scanId = self.activeScanId
      let elapsed = self.elapsedMilliseconds()
      let token = self.activeCancelToken
      let picker = self.activePicker

      // Claim terminal cancelled reply first, then dismiss/cancel background work.
      if self.pendingResult != nil {
        self.finishActiveScan(scanId: scanId, value: Self.cancelledPayload(elapsedMs: elapsed))
      }
      token?.cancel()

      if let picker = picker, picker.presentingViewController != nil && !picker.isBeingDismissed {
        picker.dismiss(animated: true)
      }
      result(nil)
    }
  }

  // MARK: - Presentation & Single-Reply State Machine

  private func prepareNewScanOrReject(result: @escaping FlutterResult) -> Bool {
    guard pendingResult != nil else { return true }

    switch scanPhase {
    case .presentingPicker:
      // Recover cleanly if a tracked picker was deallocated or dismissed
      // without triggering a delegate callback.
      if let existing = activePicker,
        existing.presentingViewController != nil || existing.isBeingPresented
      {
        result(
          FlutterError(
            code: "SCAN_ALREADY_ACTIVE",
            message: "A receipt scan is already in progress",
            details: nil
          )
        )
        return false
      }
      finishActiveScan(
        scanId: activeScanId,
        value: Self.cancelledPayload(elapsedMs: elapsedMilliseconds())
      )
      return true

    case .awaitingPermission, .runningOcr:
      if activeCancelToken != nil && activeCancelToken?.isCancelled != true {
        result(
          FlutterError(
            code: "SCAN_ALREADY_ACTIVE",
            message: "A receipt scan is already in progress",
            details: nil
          )
        )
        return false
      }
      finishActiveScan(
        scanId: activeScanId,
        value: Self.cancelledPayload(elapsedMs: elapsedMilliseconds())
      )
      return true

    case .idle:
      finishActiveScan(
        scanId: activeScanId,
        value: Self.cancelledPayload(elapsedMs: elapsedMilliseconds())
      )
      return true
    }
  }

  private func startTrackedScan(
    maxDimension: Int,
    phase: ScanPhase,
    result: @escaping FlutterResult
  ) -> Int {
    nextScanId += 1
    let scanId = nextScanId
    activeScanId = scanId
    scanPhase = phase
    pendingResult = result
    activeCancelToken = TallyOcrCancelToken()
    activeMaxDimension = maxDimension
    scanStartedAt = CFAbsoluteTimeGetCurrent()
    activePicker = nil
    return scanId
  }

  /// Atomically validates picker identity and consumes the active picker slot
  /// so a stale callback from an earlier dismissed picker can never cancel or
  /// inject images into a newer scan session.
  private func takeActiveScan(for picker: UIViewController) -> ActiveScanContext? {
    assert(Thread.isMainThread)
    guard activePicker === picker,
      let cancelToken = activeCancelToken,
      pendingResult != nil
    else {
      return nil
    }
    activePicker = nil
    scanPhase = .runningOcr
    return ActiveScanContext(
      scanId: activeScanId,
      maxDimension: activeMaxDimension,
      cancelToken: cancelToken,
      startedAt: scanStartedAt
    )
  }

  private func presentTrackedPicker(
    _ picker: UIViewController,
    from presenter: UIViewController,
    scanId: Int,
    kind: String
  ) {
    presenter.present(picker, animated: true) { [weak self, weak picker] in
      guard let self = self, let picker = picker else { return }
      if picker.presentingViewController == nil && self.activeScanId == scanId
        && self.activePicker === picker
      {
        self.finishActiveScan(
          scanId: scanId,
          value: FlutterError(
            code: "PRESENTATION_FAILED",
            message: "\(kind) failed to present",
            details: nil
          )
        )
      }
    }

    if picker.presentingViewController == nil && !picker.isBeingPresented {
      finishActiveScan(
        scanId: scanId,
        value: FlutterError(
          code: "PRESENTATION_FAILED",
          message: "\(kind) could not be presented",
          details: nil
        )
      )
    }
  }

  private func finishActiveScan(scanId: Int, value: Any?) {
    assert(Thread.isMainThread)
    guard activeScanId == scanId, let callback = pendingResult else { return }
    pendingResult = nil
    activeCancelToken = nil
    activePicker = nil
    scanPhase = .idle
    callback(value)
  }

  private func elapsedMilliseconds(since start: CFAbsoluteTime? = nil) -> Int {
    let origin = start ?? scanStartedAt
    guard origin > 0 else { return 0 }
    return max(0, Int(((CFAbsoluteTimeGetCurrent() - origin) * 1000.0).rounded()))
  }

  private static func cancelledPayload(elapsedMs: Int) -> [String: Any] {
    [
      "status": "cancelled",
      "text": "",
      "lineCount": 0,
      "elapsedMs": elapsedMs,
      "engine": engineName,
    ]
  }

  // MARK: - UIImagePickerControllerDelegate

  func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
    guard let ctx = takeActiveScan(for: picker) else {
      picker.dismiss(animated: true)
      return
    }
    let elapsed = elapsedMilliseconds(since: ctx.startedAt)
    picker.dismiss(animated: true) { [weak self] in
      self?.finishActiveScan(
        scanId: ctx.scanId,
        value: Self.cancelledPayload(elapsedMs: elapsed)
      )
    }
  }

  func imagePickerController(
    _ picker: UIImagePickerController,
    didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
  ) {
    guard let ctx = takeActiveScan(for: picker) else {
      picker.dismiss(animated: true)
      return
    }

    let mediaBox = OneShotCameraMediaBox(
      imageUrl: info[.imageURL] as? URL,
      image: info[.originalImage] as? UIImage
    )
    picker.dismiss(animated: true)

    if ctx.cancelToken.isCancelled {
      mediaBox.discard(deleteOwnedFile: Self.deleteTempFileIfOwned)
      finishActiveScan(
        scanId: ctx.scanId,
        value: Self.cancelledPayload(elapsedMs: elapsedMilliseconds(since: ctx.startedAt))
      )
      return
    }

    // Background closure captures only the one-shot mutable box (never `UIImage`
    // or `info` directly), so `processCameraMedia` releases both the original
    // `UIImage` and any owned temporary file inside an `autoreleasepool` BEFORE
    // Vision starts executing.
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else {
        mediaBox.discard(deleteOwnedFile: Self.deleteTempFileIfOwned)
        return
      }
      let ocrStartedAt = CFAbsoluteTimeGetCurrent()
      self.processCameraMedia(
        mediaBox: mediaBox,
        context: ctx,
        ocrStartedAt: ocrStartedAt
      )
    }
  }

  // MARK: - PHPickerViewControllerDelegate

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    guard let ctx = takeActiveScan(for: picker) else {
      picker.dismiss(animated: true)
      return
    }
    picker.dismiss(animated: true)

    guard let first = results.first else {
      finishActiveScan(
        scanId: ctx.scanId,
        value: Self.cancelledPayload(elapsedMs: elapsedMilliseconds(since: ctx.startedAt))
      )
      return
    }
    if ctx.cancelToken.isCancelled {
      finishActiveScan(
        scanId: ctx.scanId,
        value: Self.cancelledPayload(elapsedMs: elapsedMilliseconds(since: ctx.startedAt))
      )
      return
    }

    let provider = first.itemProvider
    guard provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else {
      finishActiveScan(
        scanId: ctx.scanId,
        value: FlutterError(
          code: "IMAGE_LOAD_FAILED",
          message: "Selected item is not a supported image",
          details: nil
        )
      )
      return
    }

    let ocrStartedAt = CFAbsoluteTimeGetCurrent()
    let progress = provider.loadFileRepresentation(
      forTypeIdentifier: UTType.image.identifier
    ) { [weak self] url, error in
      guard let self = self else { return }
      if ctx.cancelToken.isCancelled {
        DispatchQueue.main.async {
          let elapsed = self.elapsedMilliseconds(since: ocrStartedAt)
          self.finishActiveScan(
            scanId: ctx.scanId,
            value: Self.cancelledPayload(elapsedMs: elapsed)
          )
        }
        return
      }

      if let url = url {
        // Downsample immediately via ImageIO before this callback returns and
        // PhotosUI removes the temporary file representation.
        var prepared: PreparedVisionImage?
        autoreleasepool {
          if let cgImage = Self.downsampleImage(at: url, maxDimension: ctx.maxDimension) {
            prepared = PreparedVisionImage(cgImage: cgImage, orientation: .up)
          }
        }
        if let prepared = prepared {
          DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runVisionAndFinish(
              prepared: prepared,
              scanId: ctx.scanId,
              cancelToken: ctx.cancelToken,
              ocrStartedAt: ocrStartedAt
            )
          }
          return
        }
      }

      // Fallback to data representation if file representation was unavailable.
      let fallbackProgress = provider.loadDataRepresentation(
        forTypeIdentifier: UTType.image.identifier
      ) { [weak self] data, dataError in
        guard let self = self else { return }
        if ctx.cancelToken.isCancelled {
          DispatchQueue.main.async {
            let elapsed = self.elapsedMilliseconds(since: ocrStartedAt)
            self.finishActiveScan(
              scanId: ctx.scanId,
              value: Self.cancelledPayload(elapsedMs: elapsed)
            )
          }
          return
        }
        guard let data = data else {
          let msg =
            dataError?.localizedDescription
            ?? error?.localizedDescription
            ?? "Failed to load selected image"
          DispatchQueue.main.async {
            self.finishActiveScan(
              scanId: ctx.scanId,
              value: FlutterError(code: "IMAGE_LOAD_FAILED", message: msg, details: nil)
            )
          }
          return
        }
        let dataBox = OneShotDataBox(data)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
          guard let self = self else {
            _ = dataBox.take()
            return
          }
          var prepared: PreparedVisionImage?
          autoreleasepool {
            if let rawData = dataBox.take(),
              let cgImage = Self.downsampleImage(data: rawData, maxDimension: ctx.maxDimension)
            {
              prepared = PreparedVisionImage(cgImage: cgImage, orientation: .up)
            }
          }
          guard let prepared = prepared else {
            DispatchQueue.main.async {
              self.finishActiveScan(
                scanId: ctx.scanId,
                value: FlutterError(
                  code: "IMAGE_LOAD_FAILED",
                  message: "Could not decode selected image",
                  details: nil
                )
              )
            }
            return
          }
          self.runVisionAndFinish(
            prepared: prepared,
            scanId: ctx.scanId,
            cancelToken: ctx.cancelToken,
            ocrStartedAt: ocrStartedAt
          )
        }
      }
      _ = ctx.cancelToken.attach(progress: fallbackProgress)
    }
    _ = ctx.cancelToken.attach(progress: progress)
  }

  // MARK: - UIAdaptivePresentationControllerDelegate

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    let dismissed = presentationController.presentedViewController
    guard let ctx = takeActiveScan(for: dismissed) else { return }
    let elapsed = elapsedMilliseconds(since: ctx.startedAt)
    finishActiveScan(scanId: ctx.scanId, value: Self.cancelledPayload(elapsedMs: elapsed))
  }

  // MARK: - ImageIO Downsampling & Apple Vision OCR

  private static func deleteTempFileIfOwned(_ url: URL?) {
    guard let url = url,
      url.path.hasPrefix(FileManager.default.temporaryDirectory.path)
    else {
      return
    }
    try? FileManager.default.removeItem(at: url)
  }

  private func processCameraMedia(
    mediaBox: OneShotCameraMediaBox,
    context: ActiveScanContext,
    ocrStartedAt: CFAbsoluteTime
  ) {
    // Phase 1: Decode thumbnail & release original image + own temp file BEFORE
    // Vision starts, preventing source bitmap + Vision + LLM warm-up overlap.
    if context.cancelToken.isCancelled {
      mediaBox.discard(deleteOwnedFile: Self.deleteTempFileIfOwned)
      DispatchQueue.main.async {
        let elapsed = self.elapsedMilliseconds(since: ocrStartedAt)
        self.finishActiveScan(
          scanId: context.scanId,
          value: Self.cancelledPayload(elapsedMs: elapsed)
        )
      }
      return
    }

    let prepared: PreparedVisionImage? = Self.prepareCameraThumbnailAndReleaseSources(
      mediaBox: mediaBox,
      maxDimension: context.maxDimension
    )

    guard let prepared = prepared else {
      DispatchQueue.main.async {
        self.finishActiveScan(
          scanId: context.scanId,
          value: FlutterError(
            code: "IMAGE_LOAD_FAILED",
            message: "Could not downsample captured photo safely",
            details: nil
          )
        )
      }
      return
    }

    // Phase 2: `mediaBox` is empty, original `UIImage` has exited scope inside
    // `autoreleasepool`, and any owned temp file has already been deleted.
    runVisionAndFinish(
      prepared: prepared,
      scanId: context.scanId,
      cancelToken: context.cancelToken,
      ocrStartedAt: ocrStartedAt
    )
  }

  /// Extracts a downsampled `CGImage` (preferring ImageIO thumbnailing from
  /// `imageUrl`, falling back to iOS 15+ `UIImage.preparingThumbnail(of:)` with
  /// zero full-size `UIImage.draw` allocation), consuming `mediaBox` inside an
  /// `autoreleasepool` and immediately deleting any owned temporary file before
  /// returning.
  private static func prepareCameraThumbnailAndReleaseSources(
    mediaBox: OneShotCameraMediaBox,
    maxDimension: Int
  ) -> PreparedVisionImage? {
    var result: PreparedVisionImage?
    autoreleasepool {
      let (imageUrl, sourceImage) = mediaBox.take()
      defer {
        deleteTempFileIfOwned(imageUrl)
      }
      if let url = imageUrl, let cgImage = downsampleImage(at: url, maxDimension: maxDimension) {
        result = PreparedVisionImage(cgImage: cgImage, orientation: .up)
        return
      }
      if let sourceImage = sourceImage {
        result = downsampleUIImageWithoutFullDraw(sourceImage, maxDimension: maxDimension)
      }
    }
    return result
  }

  /// Downsamples an image file using `ImageIO` thumbnail generation with EXIF
  /// orientation applied, avoiding full-resolution bitmap allocation in RAM.
  private static func downsampleImage(at url: URL, maxDimension: Int) -> CGImage? {
    let sourceOptions: [CFString: Any] = [
      kCGImageSourceShouldCache: false
    ]
    guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary)
    else {
      return nil
    }
    return createDownsampledThumbnail(from: source, maxDimension: maxDimension)
  }

  private static func downsampleImage(data: Data, maxDimension: Int) -> CGImage? {
    let sourceOptions: [CFString: Any] = [
      kCGImageSourceShouldCache: false
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary)
    else {
      return nil
    }
    return createDownsampledThumbnail(from: source, maxDimension: maxDimension)
  }

  private static func createDownsampledThumbnail(
    from source: CGImageSource,
    maxDimension: Int
  ) -> CGImage? {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxDimension,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }

  /// Downsamples an in-memory `UIImage` using iOS 15+ `preparingThumbnail(of:)`
  /// without ever calling full-resolution `UIImage.draw(in:)`. Preserves EXIF
  /// orientation via `CGImagePropertyOrientation` passed straight to Vision.
  private static func downsampleUIImageWithoutFullDraw(
    _ image: UIImage,
    maxDimension: Int
  ) -> PreparedVisionImage? {
    let pixelWidth = image.size.width * image.scale
    let pixelHeight = image.size.height * image.scale
    let longest = max(pixelWidth, pixelHeight)
    guard longest > 0 else {
      guard let cg = image.cgImage else { return nil }
      return PreparedVisionImage(
        cgImage: cg,
        orientation: cgImageOrientation(from: image.imageOrientation)
      )
    }

    if longest <= CGFloat(maxDimension), let existing = image.cgImage {
      return PreparedVisionImage(
        cgImage: existing,
        orientation: cgImageOrientation(from: image.imageOrientation)
      )
    }

    let scaleRatio = min(1.0, CGFloat(maxDimension) / longest)
    let targetSize = CGSize(
      width: max(1.0, (pixelWidth * scaleRatio).rounded()),
      height: max(1.0, (pixelHeight * scaleRatio).rounded())
    )

    guard let thumbnail = image.preparingThumbnail(of: targetSize),
      let thumbCg = thumbnail.cgImage
    else {
      return nil
    }
    return PreparedVisionImage(
      cgImage: thumbCg,
      orientation: cgImageOrientation(from: thumbnail.imageOrientation)
    )
  }

  private static func cgImageOrientation(
    from orientation: UIImage.Orientation
  ) -> CGImagePropertyOrientation {
    switch orientation {
    case .up: return .up
    case .down: return .down
    case .left: return .left
    case .right: return .right
    case .upMirrored: return .upMirrored
    case .downMirrored: return .downMirrored
    case .leftMirrored: return .leftMirrored
    case .rightMirrored: return .rightMirrored
    @unknown default: return .up
    }
  }

  private static func configureRecognitionLanguages(on request: VNRecognizeTextRequest) {
    let preferred = ["zh-Hans", "ja", "en-US"]
    let supported: [String]
    if #available(iOS 16.0, *) {
      supported = (try? request.supportedRecognitionLanguages()) ?? []
      request.automaticallyDetectsLanguage = true
    } else {
      supported =
        (try? VNRecognizeTextRequest.supportedRecognitionLanguages(
          for: .accurate,
          revision: request.revision
        )) ?? []
    }

    if supported.isEmpty {
      request.recognitionLanguages = ["zh-Hans", "en-US"]
      return
    }
    let supportedSet = Set(supported)
    let filtered = preferred.filter { supportedSet.contains($0) }
    request.recognitionLanguages = filtered.isEmpty ? [supported[0]] : filtered
  }

  private func runVisionAndFinish(
    prepared: PreparedVisionImage,
    scanId: Int,
    cancelToken: TallyOcrCancelToken,
    ocrStartedAt: CFAbsoluteTime
  ) {
    if cancelToken.isCancelled {
      DispatchQueue.main.async {
        let elapsed = self.elapsedMilliseconds(since: ocrStartedAt)
        self.finishActiveScan(scanId: scanId, value: Self.cancelledPayload(elapsedMs: elapsed))
      }
      return
    }

    var recognizedObservations: [VNRecognizedTextObservation] = []
    var visionError: Error?

    autoreleasepool {
      let request = VNRecognizeTextRequest()
      request.recognitionLevel = .accurate
      request.usesLanguageCorrection = true
      Self.configureRecognitionLanguages(on: request)

      guard cancelToken.attach(request: request) else { return }

      let handler = VNImageRequestHandler(
        cgImage: prepared.cgImage,
        orientation: prepared.orientation,
        options: [:]
      )
      do {
        try handler.perform([request])
        recognizedObservations = request.results ?? []
      } catch {
        visionError = error
      }
    }

    let elapsedMs = elapsedMilliseconds(since: ocrStartedAt)

    if cancelToken.isCancelled {
      DispatchQueue.main.async {
        self.finishActiveScan(scanId: scanId, value: Self.cancelledPayload(elapsedMs: elapsedMs))
      }
      return
    }

    if let error = visionError {
      DispatchQueue.main.async {
        self.finishActiveScan(
          scanId: scanId,
          value: FlutterError(
            code: "OCR_FAILED",
            message: "Offline text recognition failed: \(error.localizedDescription)",
            details: nil
          )
        )
      }
      return
    }

    let (text, lineCount) = Self.reconstructReadingOrder(from: recognizedObservations)
    let status = lineCount == 0 ? "no_text" : "ok"
    let payload: [String: Any] = [
      "status": status,
      "text": text,
      "lineCount": lineCount,
      "elapsedMs": elapsedMs,
      "engine": Self.engineName,
    ]
    DispatchQueue.main.async {
      self.finishActiveScan(scanId: scanId, value: payload)
    }
  }

  /// Groups Vision text observations into visual receipt lines by normalized
  /// top-down Y center, sorts each row left-to-right by X, and joins rows with
  /// `\n` so "item name   amount" columns stay on the same line.
  private static func reconstructReadingOrder(
    from observations: [VNRecognizedTextObservation]
  ) -> (String, Int) {
    struct Item {
      let text: String
      let left: CGFloat
      let centerY: CGFloat
      let height: CGFloat
    }

    struct LineGroup {
      var items: [Item]
      var sumCenterY: CGFloat
      var sumHeight: CGFloat

      var avgCenterY: CGFloat { sumCenterY / CGFloat(items.count) }
      var avgHeight: CGFloat { sumHeight / CGFloat(items.count) }
    }

    var items: [Item] = []
    items.reserveCapacity(observations.count)
    for obs in observations {
      guard let candidate = obs.topCandidates(1).first else { continue }
      let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty { continue }
      let box = obs.boundingBox
      // Vision coordinates have origin at bottom-left; convert to top-down.
      let centerY = 1.0 - box.midY
      let height = max(box.height, 0.001)
      items.append(Item(text: trimmed, left: box.minX, centerY: centerY, height: height))
    }

    guard !items.isEmpty else { return ("", 0) }

    items.sort { lhs, rhs in
      if lhs.centerY != rhs.centerY { return lhs.centerY < rhs.centerY }
      return lhs.left < rhs.left
    }

    var groups: [LineGroup] = []
    for item in items {
      if var last = groups.last {
        let tolerance = max(item.height, last.avgHeight) * lineGroupingHeightRatio
        if abs(item.centerY - last.avgCenterY) <= tolerance {
          last.items.append(item)
          last.sumCenterY += item.centerY
          last.sumHeight += item.height
          groups[groups.count - 1] = last
          continue
        }
      }
      groups.append(LineGroup(items: [item], sumCenterY: item.centerY, sumHeight: item.height))
    }

    groups.sort { $0.avgCenterY < $1.avgCenterY }

    var lines: [String] = []
    lines.reserveCapacity(groups.count)
    for group in groups {
      let sortedRow = group.items.sorted { $0.left < $1.left }
      let lineText = sortedRow.map(\.text).joined(separator: " ")
      if !lineText.isEmpty {
        lines.append(lineText)
      }
    }
    return (lines.joined(separator: "\n"), lines.count)
  }
}
