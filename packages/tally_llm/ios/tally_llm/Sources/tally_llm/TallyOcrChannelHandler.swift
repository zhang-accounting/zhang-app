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
  private static let engineName = "apple_vision"
  private static let defaultMaxDimension = 1600
  private static let lineGroupingHeightRatio: CGFloat = 0.55

  private var nextScanId: Int = 0
  private var activeScanId: Int = 0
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

  private func parseMaxDimension(from arguments: Any?) -> Int {
    if let dict = arguments as? [String: Any],
      let raw = dict["maxImageDimension"] as? NSNumber
    {
      let val = raw.intValue
      if val >= 256 && val <= 4096 {
        return val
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
        let scanId = self.startTrackedScan(maxDimension: maxDimension, result: result)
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
    let scanId = startTrackedScan(maxDimension: maxDimension, result: result)
    presentCameraPicker(for: scanId)
  }

  private func presentCameraPicker(for scanId: Int) {
    guard activeScanId == scanId, pendingResult != nil else { return }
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

      let scanId = self.startTrackedScan(maxDimension: maxDimension, result: result)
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
      self.activeCancelToken?.cancel()

      if let picker = self.activePicker {
        self.activePicker = nil
        if picker.presentingViewController != nil && !picker.isBeingDismissed {
          picker.dismiss(animated: true)
        }
      }

      if self.pendingResult != nil {
        self.finishActiveScan(scanId: scanId, value: Self.cancelledPayload(elapsedMs: elapsed))
      }
      result(nil)
    }
  }

  // MARK: - Presentation & Single-Reply State Machine

  private func prepareNewScanOrReject(result: @escaping FlutterResult) -> Bool {
    guard pendingResult != nil else { return true }

    if let existing = activePicker {
      if existing.presentingViewController == nil && !existing.isBeingPresented {
        // Picker disappeared without triggering a delegate callback; clean up.
        finishActiveScan(
          scanId: activeScanId,
          value: Self.cancelledPayload(elapsedMs: elapsedMilliseconds())
        )
        return true
      }
      result(
        FlutterError(
          code: "SCAN_ALREADY_ACTIVE",
          message: "A receipt scan is already in progress",
          details: nil
        )
      )
      return false
    }

    // OCR may be running in the background after picker dismissal.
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

    // Stale state recovery.
    finishActiveScan(
      scanId: activeScanId,
      value: Self.cancelledPayload(elapsedMs: elapsedMilliseconds())
    )
    return true
  }

  private func startTrackedScan(maxDimension: Int, result: @escaping FlutterResult) -> Int {
    nextScanId += 1
    let scanId = nextScanId
    activeScanId = scanId
    pendingResult = result
    activeCancelToken = TallyOcrCancelToken()
    activeMaxDimension = maxDimension
    scanStartedAt = CFAbsoluteTimeGetCurrent()
    activePicker = nil
    return scanId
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
    callback(value)
  }

  private func elapsedMilliseconds() -> Int {
    guard scanStartedAt > 0 else { return 0 }
    return max(0, Int(((CFAbsoluteTimeGetCurrent() - scanStartedAt) * 1000.0).rounded()))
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
    let scanId = activeScanId
    let elapsed = elapsedMilliseconds()
    if activePicker === picker {
      activePicker = nil
    }
    picker.dismiss(animated: true) { [weak self] in
      self?.finishActiveScan(scanId: scanId, value: Self.cancelledPayload(elapsedMs: elapsed))
    }
  }

  func imagePickerController(
    _ picker: UIImagePickerController,
    didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
  ) {
    let scanId = activeScanId
    let maxDim = activeMaxDimension
    guard let cancelToken = activeCancelToken, pendingResult != nil else {
      picker.dismiss(animated: true)
      return
    }
    if activePicker === picker {
      activePicker = nil
    }

    let imageUrl = info[.imageURL] as? URL
    let pickedImage = info[.originalImage] as? UIImage
    picker.dismiss(animated: true)

    if cancelToken.isCancelled {
      finishActiveScan(
        scanId: scanId,
        value: Self.cancelledPayload(elapsedMs: elapsedMilliseconds())
      )
      return
    }

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }
      let ocrStartedAt = CFAbsoluteTimeGetCurrent()
      self.processCameraMedia(
        imageUrl: imageUrl,
        image: pickedImage,
        maxDimension: maxDim,
        scanId: scanId,
        cancelToken: cancelToken,
        ocrStartedAt: ocrStartedAt
      )
    }
  }

  // MARK: - PHPickerViewControllerDelegate

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    let scanId = activeScanId
    let maxDim = activeMaxDimension
    let cancelToken = activeCancelToken
    if activePicker === picker {
      activePicker = nil
    }
    picker.dismiss(animated: true)

    guard let cancelToken = cancelToken, pendingResult != nil else {
      return
    }
    guard let first = results.first else {
      finishActiveScan(
        scanId: scanId,
        value: Self.cancelledPayload(elapsedMs: elapsedMilliseconds())
      )
      return
    }
    if cancelToken.isCancelled {
      finishActiveScan(
        scanId: scanId,
        value: Self.cancelledPayload(elapsedMs: elapsedMilliseconds())
      )
      return
    }

    let provider = first.itemProvider
    guard provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else {
      finishActiveScan(
        scanId: scanId,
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
      if cancelToken.isCancelled {
        DispatchQueue.main.async {
          let elapsed = max(
            0,
            Int(((CFAbsoluteTimeGetCurrent() - ocrStartedAt) * 1000.0).rounded())
          )
          self.finishActiveScan(scanId: scanId, value: Self.cancelledPayload(elapsedMs: elapsed))
        }
        return
      }

      if let url = url {
        // Downsample immediately via ImageIO before this callback returns and
        // PhotosUI removes the temporary file representation.
        var downsampled: CGImage?
        autoreleasepool {
          downsampled = Self.downsampleImage(at: url, maxDimension: maxDim)
        }
        if let cgImage = downsampled {
          DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runVisionAndFinish(
              cgImage: cgImage,
              scanId: scanId,
              cancelToken: cancelToken,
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
        if cancelToken.isCancelled {
          DispatchQueue.main.async {
            let elapsed = max(
              0,
              Int(((CFAbsoluteTimeGetCurrent() - ocrStartedAt) * 1000.0).rounded())
            )
            self.finishActiveScan(scanId: scanId, value: Self.cancelledPayload(elapsedMs: elapsed))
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
              scanId: scanId,
              value: FlutterError(code: "IMAGE_LOAD_FAILED", message: msg, details: nil)
            )
          }
          return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
          guard let self = self else { return }
          var downsampled: CGImage?
          autoreleasepool {
            downsampled = Self.downsampleImage(data: data, maxDimension: maxDim)
          }
          guard let cgImage = downsampled else {
            DispatchQueue.main.async {
              self.finishActiveScan(
                scanId: scanId,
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
            cgImage: cgImage,
            scanId: scanId,
            cancelToken: cancelToken,
            ocrStartedAt: ocrStartedAt
          )
        }
      }
      _ = cancelToken.attach(progress: fallbackProgress)
    }
    _ = cancelToken.attach(progress: progress)
  }

  // MARK: - UIAdaptivePresentationControllerDelegate

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    let dismissed = presentationController.presentedViewController
    guard activePicker === dismissed else { return }
    let scanId = activeScanId
    let elapsed = elapsedMilliseconds()
    activePicker = nil
    finishActiveScan(scanId: scanId, value: Self.cancelledPayload(elapsedMs: elapsed))
  }

  // MARK: - ImageIO Downsampling & Apple Vision OCR

  private func processCameraMedia(
    imageUrl: URL?,
    image: UIImage?,
    maxDimension: Int,
    scanId: Int,
    cancelToken: TallyOcrCancelToken,
    ocrStartedAt: CFAbsoluteTime
  ) {
    defer {
      if let url = imageUrl,
        url.path.hasPrefix(FileManager.default.temporaryDirectory.path)
      {
        try? FileManager.default.removeItem(at: url)
      }
    }

    if cancelToken.isCancelled {
      DispatchQueue.main.async {
        let elapsed = max(0, Int(((CFAbsoluteTimeGetCurrent() - ocrStartedAt) * 1000.0).rounded()))
        self.finishActiveScan(scanId: scanId, value: Self.cancelledPayload(elapsedMs: elapsed))
      }
      return
    }

    var downsampled: CGImage?
    autoreleasepool {
      if let url = imageUrl {
        downsampled = Self.downsampleImage(at: url, maxDimension: maxDimension)
      }
      if downsampled == nil, let image = image {
        downsampled = Self.downsampleUIImage(image, maxDimension: maxDimension)
      }
    }

    guard let cgImage = downsampled else {
      DispatchQueue.main.async {
        self.finishActiveScan(
          scanId: scanId,
          value: FlutterError(
            code: "IMAGE_LOAD_FAILED",
            message: "Could not decode captured photo",
            details: nil
          )
        )
      }
      return
    }

    runVisionAndFinish(
      cgImage: cgImage,
      scanId: scanId,
      cancelToken: cancelToken,
      ocrStartedAt: ocrStartedAt
    )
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

  /// Orientation-normalizes and downsamples an in-memory `UIImage` (camera
  /// capture when no file URL is present) to `<= maxDimension` px on its
  /// longest side.
  private static func downsampleUIImage(_ image: UIImage, maxDimension: Int) -> CGImage? {
    let pixelSize = CGSize(
      width: image.size.width * image.scale,
      height: image.size.height * image.scale
    )
    let longest = max(pixelSize.width, pixelSize.height)
    guard longest > 0 else { return image.cgImage }

    let scaleRatio = min(1.0, CGFloat(maxDimension) / longest)
    let targetSize = CGSize(
      width: max(1.0, (pixelSize.width * scaleRatio).rounded()),
      height: max(1.0, (pixelSize.height * scaleRatio).rounded())
    )

    if scaleRatio >= 1.0 && image.imageOrientation == .up, let existing = image.cgImage {
      return existing
    }

    let format = UIGraphicsImageRendererFormat()
    format.scale = 1.0
    format.opaque = true
    let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
    let rendered = renderer.image { _ in
      image.draw(in: CGRect(origin: .zero, size: targetSize))
    }
    return rendered.cgImage
  }

  private func runVisionAndFinish(
    cgImage: CGImage,
    scanId: Int,
    cancelToken: TallyOcrCancelToken,
    ocrStartedAt: CFAbsoluteTime
  ) {
    if cancelToken.isCancelled {
      DispatchQueue.main.async {
        let elapsed = max(0, Int(((CFAbsoluteTimeGetCurrent() - ocrStartedAt) * 1000.0).rounded()))
        self.finishActiveScan(scanId: scanId, value: Self.cancelledPayload(elapsedMs: elapsed))
      }
      return
    }

    var recognizedObservations: [VNRecognizedTextObservation] = []
    var visionError: Error?

    autoreleasepool {
      let request = VNRecognizeTextRequest()
      request.recognitionLevel = .accurate
      request.recognitionLanguages = ["zh-Hans", "ja", "en-US"]
      request.usesLanguageCorrection = true

      guard cancelToken.attach(request: request) else { return }

      let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
      do {
        try handler.perform([request])
        recognizedObservations = request.results ?? []
      } catch {
        visionError = error
      }
    }

    let elapsedMs = max(0, Int(((CFAbsoluteTimeGetCurrent() - ocrStartedAt) * 1000.0).rounded()))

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
