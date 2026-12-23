import ApplicationServices
import AVFoundation
import AVKit
import Cocoa
import CoreGraphics
import CoreImage
import FlutterMacOS
import GameController
import ImageIO
import MediaPlayer
import ScreenCaptureKit
import Speech
import UserNotifications
import VideoToolbox

/// Transparent AppKit drag-destination overlay view placed over FlutterView.
/// `hitTest` returns `nil` so normal mouse clicks/scrolls/hovers go straight to FlutterView,
/// while AppKit's internal `_hitTest:dragTypes:` routes drag-and-drop events here.
final class MacFileDropOverlayView: NSView {
  weak var hostWindow: MainFlutterWindow?

  override func hitTest(_ point: NSPoint) -> NSView? {
    return nil
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    return hostWindow?.draggingEntered(sender) ?? []
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    return hostWindow?.draggingUpdated(sender) ?? []
  }

  override func draggingExited(_ sender: NSDraggingInfo?) {
    hostWindow?.draggingExited(sender)
  }

  override func draggingEnded(_ sender: NSDraggingInfo) {
    hostWindow?.draggingEnded(sender)
  }

  override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
    return hostWindow?.prepareForDragOperation(sender) ?? false
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    return hostWindow?.performDragOperation(sender) ?? false
  }
}

@available(macOS 12.3, *)
final class MacScSingleDisplayUnit: NSObject, SCStreamOutput, SCStreamDelegate {
  let displayId: CGDirectDisplayID
  private let lock = NSLock()
  private var stream: SCStream?
  private var latestPixelBuffer: CVPixelBuffer?
  private var configuredMaxWidth: Int = 0
  private var isStarting = false
  private(set) var hasFailed = false

  init(displayId: CGDirectDisplayID) {
    self.displayId = displayId
    super.init()
  }

  func ensureRunning(targetMaxWidth: Int, queue: DispatchQueue) {
    let clampedW = max(1280, min(3840, targetMaxWidth))
    lock.lock()
    let needsStart = (stream == nil && !isStarting) || abs(clampedW - configuredMaxWidth) >= 480
    if !needsStart {
      lock.unlock()
      return
    }
    isStarting = true
    configuredMaxWidth = clampedW
    let oldStream = stream
    stream = nil
    lock.unlock()

    if let oldStream = oldStream {
      oldStream.stopCapture(completionHandler: nil)
    }

    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, err in
      guard let self = self else { return }
      guard let content = content, err == nil,
            let scDisp = content.displays.first(where: { $0.displayID == self.displayId }) else {
        self.lock.lock()
        self.isStarting = false
        self.hasFailed = true
        self.lock.unlock()
        return
      }

      let nativePixW = max(scDisp.width, CGDisplayPixelsWide(self.displayId))
      let nativePixH = max(scDisp.height, CGDisplayPixelsHigh(self.displayId))
      let scale = min(1.0, Double(clampedW) / Double(max(1, nativePixW)))
      let outW = max(320, Int(Double(nativePixW) * scale) & ~1)
      let outH = max(200, Int(Double(nativePixH) * scale) & ~1)

      let filter = SCContentFilter(display: scDisp, excludingWindows: [])
      let cfg = SCStreamConfiguration()
      cfg.width = outW
      cfg.height = outH
      cfg.pixelFormat = kCVPixelFormatType_32BGRA
      cfg.showsCursor = true
      cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
      cfg.queueDepth = 3
      if #available(macOS 13.0, *) {
        cfg.capturesAudio = false
      }

      let newStream = SCStream(filter: filter, configuration: cfg, delegate: self)
      do {
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        newStream.startCapture { [weak self] startErr in
          guard let self = self else { return }
          self.lock.lock()
          self.isStarting = false
          if startErr != nil {
            self.hasFailed = true
            self.stream = nil
          } else {
            self.hasFailed = false
            self.stream = newStream
          }
          self.lock.unlock()
        }
      } catch {
        self.lock.lock()
        self.isStarting = false
        self.hasFailed = true
        self.lock.unlock()
      }
    }
  }

  func copyLatestCGImage() -> CGImage? {
    lock.lock()
    let pb = latestPixelBuffer
    lock.unlock()
    guard let pixelBuffer = pb else { return nil }
    var cgImg: CGImage?
    VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImg)
    return cgImg
  }

  func stop() {
    lock.lock()
    let active = stream
    stream = nil
    latestPixelBuffer = nil
    isStarting = false
    lock.unlock()
    active?.stopCapture(completionHandler: nil)
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
    guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
          let first = attachments.first,
          let rawStatus = first[.status] as? Int,
          let status = SCFrameStatus(rawValue: rawStatus),
          status == .complete,
          let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
      return
    }
    lock.lock()
    self.latestPixelBuffer = pixelBuffer
    lock.unlock()
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    lock.lock()
    if self.stream === stream {
      self.stream = nil
    }
    self.isStarting = false
    lock.unlock()
  }
}

@available(macOS 12.3, *)
final class MacScreenCaptureKitManager {
  static let shared = MacScreenCaptureKitManager()
  private let lock = NSLock()
  private let sampleQueue = DispatchQueue(
    label: "com.linsion.m3u8_client.sck_sample_queue",
    qos: .userInteractive
  )
  private var units: [CGDirectDisplayID: MacScSingleDisplayUnit] = [:]
  private var lastRequestUptime: TimeInterval = 0
  private var idleTimer: DispatchSourceTimer?

  private init() {
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    timer.schedule(deadline: .now() + 5.0, repeating: 4.0)
    timer.setEventHandler { [weak self] in
      self?.stopIfIdle()
    }
    timer.resume()
    self.idleTimer = timer
  }

  func frameForDisplay(_ displayId: CGDirectDisplayID, maxWidth: Int) -> CGImage? {
    lock.lock()
    lastRequestUptime = ProcessInfo.processInfo.systemUptime
    let unit: MacScSingleDisplayUnit
    if let existing = units[displayId] {
      unit = existing
    } else {
      unit = MacScSingleDisplayUnit(displayId: displayId)
      units[displayId] = unit
    }
    lock.unlock()

    unit.ensureRunning(targetMaxWidth: maxWidth, queue: sampleQueue)
    return unit.copyLatestCGImage()
  }

  private func stopIfIdle() {
    lock.lock()
    let idleSec = ProcessInfo.processInfo.systemUptime - lastRequestUptime
    guard !units.isEmpty && idleSec > 10.0 else {
      lock.unlock()
      return
    }
    let toStop = Array(units.values)
    units.removeAll()
    lock.unlock()
    for u in toStop {
      u.stop()
    }
  }
}

class MainFlutterWindow: NSWindow, NSWindowDelegate, NSDraggingDestination, NSDraggingSource, UNUserNotificationCenterDelegate {
  private let channelName = "com.linsion.m3u8_client/tv_platform"
  private var notificationsChannel: FlutterMethodChannel?
  private var utilsChannel: FlutterMethodChannel?
  private var mediaSessionChannel: FlutterMethodChannel?
  private var dropOverlayView: MacFileDropOverlayView?
  private var isInternalOutboundDragActive = false
  private var remoteCommandsConfigured = false
  private var cachedNowPlayingArtwork: MPMediaItemArtwork?
  private var cachedNowPlayingTrackTitle: String = ""
  private var didAutoPromptScreenCapture = false
  private var activeVoiceRecorder: AVAudioRecorder?
  private var activeVoiceRecordURL: URL?
  private var activeVoiceRecordStartedAt: Date?
  private let desktopCaptureQueue = DispatchQueue(
    label: "com.linsion.m3u8_client.desktop_capture",
    qos: .userInteractive
  )
  private var cachedCaptureCtx: CGContext?
  private var cachedCaptureW: Int = 0
  private var cachedCaptureH: Int = 0
  private let cachedDeviceRgb = CGColorSpaceCreateDeviceRGB()
  private let activeDesktopBoundsLock = NSLock()
  private var activeCapturedDesktopBounds: CGRect = .zero
  private var activeSelectedDisplayIndex: Int = -1
  private var lastMacLeftDownAt: TimeInterval = 0
  private var lastMacLeftDownPt: CGPoint = .zero
  private var currentMacClickCount: Int64 = 1
  private lazy var remoteEventSource: CGEventSource? = {
    let src = CGEventSource(stateID: .combinedSessionState)
    src?.localEventsSuppressionInterval = 0.0
    return src
  }()

  override func awakeFromNib() {
    Self.migrateSandboxedContainerPreferencesIfNeeded()
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    self.title = "流光视频"
    self.isReleasedWhenClosed = false
    self.delegate = self
    self.minSize = NSSize(width: 960, height: 640)
    if let screen = NSScreen.main {
      let screenRect = screen.visibleFrame
      let width = min(1400.0, screenRect.width * 0.88)
      let height = min(880.0, screenRect.height * 0.88)
      let x = screenRect.origin.x + (screenRect.width - width) / 2.0
      let y = screenRect.origin.y + (screenRect.height - height) / 2.0
      self.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "getPlatformTvInfo":
        let hasController = !GCController.controllers().isEmpty
        result([
          "isTv": false,
          "hasController": hasController,
          "platform": "macos",
          "supportsAirPlay": true
        ])
      case "showAirPlayPicker":
        self?.presentMacAirPlayRoutePicker(in: flutterViewController.view)
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let utilsChannel = FlutterMethodChannel(
      name: "com.linsion.m3u8_client/native_utils",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    self.utilsChannel = utilsChannel
    utilsChannel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "pickFiles":
        let args = call.arguments as? [String: Any]
        let mediaOnly = (args?["mediaOnly"] as? Bool) ?? false
        let pickDirectoriesOnly = (args?["pickDirectories"] as? Bool) ?? false
        let allowDirectories = (args?["allowDirectories"] as? Bool) ?? pickDirectoriesOnly
        self?.presentMacFilePicker(
          mediaOnly: mediaOnly,
          pickDirectoriesOnly: pickDirectoriesOnly,
          allowDirectories: allowDirectories,
          result: result
        )
      case "pickDirectories":
        self?.presentMacFilePicker(
          mediaOnly: false,
          pickDirectoriesOnly: true,
          allowDirectories: true,
          result: result
        )
      case "readClipboardFiles":
        self?.readMacClipboardFiles(result: result)
      case "writeClipboardFiles":
        let args = call.arguments as? [String: Any]
        self?.writeMacClipboardFiles(args: args, result: result)
      case "startFileDrag":
        let args = call.arguments as? [String: Any]
        self?.startMacNativeFileDrag(args: args, result: result)
      case "readClipboardImage":
        let args = call.arguments as? [String: Any]
        let imageOnly = (args?["imageOnly"] as? Bool) ?? false
        self?.readMacClipboardImage(imageOnly: imageOnly, result: result)
      case "writeClipboardImage":
        let args = call.arguments as? [String: Any]
        self?.writeMacClipboardImage(args: args, result: result)
      case "getClipboardChangeToken":
        DispatchQueue.main.async {
          result(NSPasteboard.general.changeCount)
        }
      case "captureInteractiveScreenshot":
        self?.captureMacInteractiveScreenshot(result: result)
      case "captureDesktopScreenJpeg":
        let args = call.arguments as? [String: Any]
        let maxWidth = (args?["maxWidth"] as? Int) ?? 1920
        let quality = (args?["quality"] as? Int) ?? 78
        let displayIndex = (args?["displayIndex"] as? Int) ?? -1
        self?.captureMacDesktopScreenJpeg(
          maxWidth: maxWidth,
          quality: quality,
          displayIndex: displayIndex,
          result: result
        )
      case "checkDesktopPermissions":
        self?.checkMacDesktopPermissions(prompt: false, result: result)
      case "requestDesktopPermissions":
        self?.checkMacDesktopPermissions(prompt: true, result: result)
      case "injectDesktopMouseEvent":
        let args = (call.arguments as? [String: Any]) ?? [:]
        self?.injectMacDesktopMouseEvent(args: args, result: result)
      case "injectDesktopKeyEvent":
        let args = (call.arguments as? [String: Any]) ?? [:]
        self?.injectMacDesktopKeyEvent(args: args, result: result)
      case "minimizeAppWindow":
        DispatchQueue.main.async {
          self?.miniaturize(nil)
          result(true)
        }
      case "startVoiceRecording":
        self?.startMacVoiceRecording(result: result)
      case "stopVoiceRecording":
        self?.stopMacVoiceRecording(result: result)
      case "cancelVoiceRecording":
        self?.cancelMacVoiceRecording(result: result)
      case "recognizeVoiceToText":
        let args = (call.arguments as? [String: Any]) ?? [:]
        self?.recognizeMacVoiceToText(args: args, result: result)
      case "reportIncomingSystemCall":
        let args = (call.arguments as? [String: Any]) ?? [:]
        self?.reportMacIncomingSystemCall(args: args, result: result)
      case "startOutgoingSystemCall":
        result(["ok": true, "callKit": false])
      case "endSystemCall":
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["tg_incoming_call"])
        result(true)
      case "revealFileInFinder":
        let args = call.arguments as? [String: Any]
        let path = (args?["path"] as? String) ?? ""
        if !path.isEmpty {
          NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
          result(true)
        } else {
          result(false)
        }
      case "getDiskUsage":
        let path = ((call.arguments as? [String: Any])?["path"] as? String) ?? ""
        DispatchQueue.global(qos: .utility).async {
          let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path)
          let total = (attributes?[.systemSize] as? NSNumber)?.int64Value
          let free = (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
          DispatchQueue.main.async {
            guard let total = total, let free = free else {
              result(nil)
              return
            }
            result(["total_bytes": total, "used_bytes": total - free, "available_bytes": free])
          }
        }
      case "openLocalFile":
        let args = call.arguments as? [String: Any]
        let path = ((args?["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let showChooser = (args?["showChooser"] as? Bool) ?? false
        self?.handleMacOpenLocalFile(path: path, showChooser: showChooser, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let dragTypes: [NSPasteboard.PasteboardType] = [
      .fileURL,
      .URL,
      .png,
      .tiff,
      NSPasteboard.PasteboardType("public.file-url"),
      NSPasteboard.PasteboardType("public.url"),
      NSPasteboard.PasteboardType("public.jpeg"),
      NSPasteboard.PasteboardType("public.heic"),
      NSPasteboard.PasteboardType("NSFilenamesPboardType"),
    ]
    self.registerForDraggedTypes(dragTypes)
    let overlay = MacFileDropOverlayView(frame: flutterViewController.view.bounds)
    overlay.autoresizingMask = [.width, .height]
    overlay.hostWindow = self
    overlay.registerForDraggedTypes(dragTypes)
    flutterViewController.view.addSubview(overlay, positioned: .above, relativeTo: nil)
    self.dropOverlayView = overlay

    let notifChannel = FlutterMethodChannel(
      name: "com.linsion.m3u8_client/notifications",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    self.notificationsChannel = notifChannel
    UNUserNotificationCenter.current().delegate = self
    notifChannel.setMethodCallHandler { [weak self] call, result in
      self?.handleNotificationMethodCall(call: call, result: result)
    }

    let mediaChannel = FlutterMethodChannel(
      name: "com.linsion.m3u8_client/media_session",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    self.mediaSessionChannel = mediaChannel
    mediaChannel.setMethodCallHandler { [weak self] call, result in
      self?.handleMediaSessionMethodCall(call: call, result: result)
    }
    configureMacRemoteCommands()

    let qrChannel = FlutterMethodChannel(
      name: "com.linsion.m3u8_client/qr_scanner",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    qrChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "generateQrPng":
        let args = call.arguments as? [String: Any]
        let content = (args?["content"] as? String) ?? ""
        let size = CGFloat((args?["size"] as? Int) ?? 360)
        if let pngData = Self.generateMacQrPngData(content: content, size: size) {
          result(FlutterStandardTypedData(bytes: pngData))
        } else {
          result(nil)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if self.styleMask.contains(.fullScreen) {
      self.toggleFullScreen(nil)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
        self?.orderOut(nil)
      }
    } else {
      self.orderOut(nil)
    }
    return false
  }

  private func presentMacAirPlayRoutePicker(in hostView: NSView) {
    DispatchQueue.main.async {
      let picker = AVRoutePickerView(frame: NSRect(x: 20, y: 20, width: 32, height: 32))
      picker.isRoutePickerButtonBordered = false
      hostView.addSubview(picker)
      for subview in picker.subviews {
        if let btn = subview as? NSButton {
          btn.performClick(nil)
          break
        }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
        picker.removeFromSuperview()
      }
    }
  }

  private static func generateMacQrPngData(content: String, size: CGFloat) -> Data? {
    guard !content.isEmpty,
          let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(content.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let ciImg = filter.outputImage else { return nil }
    let scale = max(1.0, size / max(1.0, ciImg.extent.width))
    let transformed = ciImg.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let rep = NSCIImageRep(ciImage: transformed)
    let nsImg = NSImage(size: rep.size)
    nsImg.addRepresentation(rep)
    guard let tiff = nsImg.tiffRepresentation,
          let bmp = NSBitmapImageRep(data: tiff) else { return nil }
    return bmp.representation(using: .png, properties: [:])
  }

  private func configureMacRemoteCommands() {
    guard !remoteCommandsConfigured else { return }
    remoteCommandsConfigured = true
    let commandCenter = MPRemoteCommandCenter.shared()
    commandCenter.playCommand.isEnabled = true
    commandCenter.playCommand.addTarget { [weak self] _ in
      self?.sendMediaCommandToFlutter(action: "play")
      return .success
    }
    commandCenter.pauseCommand.isEnabled = true
    commandCenter.pauseCommand.addTarget { [weak self] _ in
      self?.sendMediaCommandToFlutter(action: "pause")
      return .success
    }
    commandCenter.togglePlayPauseCommand.isEnabled = true
    commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
      self?.sendMediaCommandToFlutter(action: "togglePlayPause")
      return .success
    }
    commandCenter.nextTrackCommand.isEnabled = true
    commandCenter.nextTrackCommand.addTarget { [weak self] _ in
      self?.sendMediaCommandToFlutter(action: "next")
      return .success
    }
    commandCenter.previousTrackCommand.isEnabled = true
    commandCenter.previousTrackCommand.addTarget { [weak self] _ in
      self?.sendMediaCommandToFlutter(action: "previous")
      return .success
    }
    commandCenter.stopCommand.isEnabled = true
    commandCenter.stopCommand.addTarget { [weak self] _ in
      self?.sendMediaCommandToFlutter(action: "stop")
      return .success
    }
    commandCenter.changePlaybackPositionCommand.isEnabled = true
    commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
      guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
        return .commandFailed
      }
      self?.sendMediaCommandToFlutter(action: "seek", positionMs: Int(posEvent.positionTime * 1000.0))
      return .success
    }
  }

  private func sendMediaCommandToFlutter(action: String, positionMs: Int? = nil) {
    DispatchQueue.main.async { [weak self] in
      var payload: [String: Any] = ["action": action]
      if let posMs = positionMs {
        payload["positionMs"] = posMs
      }
      self?.mediaSessionChannel?.invokeMethod("onMediaCommand", arguments: payload)
    }
  }

  private func handleMediaSessionMethodCall(call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "updateMediaSession":
      guard let args = call.arguments as? [String: Any] else {
        result(false)
        return
      }
      let title = (args["title"] as? String) ?? "流光云端音乐"
      let artist = (args["artist"] as? String) ?? "流光播放器"
      let album = (args["album"] as? String) ?? ""
      let isPlaying = (args["isPlaying"] as? Bool) ?? false
      let positionMs = (args["positionMs"] as? NSNumber)?.doubleValue ?? 0.0
      let durationMs = (args["durationMs"] as? NSNumber)?.doubleValue ?? 0.0
      let speed = (args["speed"] as? NSNumber)?.doubleValue ?? 1.0

      if title != cachedNowPlayingTrackTitle {
        cachedNowPlayingTrackTitle = title
        cachedNowPlayingArtwork = nil
      }
      if let typedBytes = args["coverBytes"] as? FlutterStandardTypedData,
         let img = NSImage(data: typedBytes.data) {
        cachedNowPlayingArtwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
      }

      var nowPlayingInfo: [String: Any] = [
        MPMediaItemPropertyTitle: title,
        MPMediaItemPropertyArtist: artist,
        MPMediaItemPropertyAlbumTitle: album,
        MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0.0, positionMs / 1000.0),
        MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? speed : 0.0,
        MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
      ]
      if durationMs > 0 {
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = durationMs / 1000.0
      }
      if let artwork = cachedNowPlayingArtwork {
        nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork
      }
      MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
      MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
      result(true)

    case "clearMediaSession":
      cachedNowPlayingTrackTitle = ""
      cachedNowPlayingArtwork = nil
      MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
      MPNowPlayingInfoCenter.default().playbackState = .stopped
      result(true)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static func computeMacDirectoryStats(
    url: URL,
    maxEntries: Int = 400,
    maxSeconds: CFAbsoluteTime = 0.030
  ) -> (totalBytes: Int64, fileCount: Int, partial: Bool) {
    var totalBytes: Int64 = 0
    var count: Int = 0
    var partial = false
    let deadline = CFAbsoluteTimeGetCurrent() + maxSeconds
    let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
    if let enumerator = FileManager.default.enumerator(
      at: url,
      includingPropertiesForKeys: keys,
      options: [],
      errorHandler: { _, _ in true }
    ) {
      var visited = 0
      for case let fileURL as URL in enumerator {
        if fileURL.lastPathComponent == ".DS_Store" { continue }
        visited += 1
        if (visited & 31) == 0 && CFAbsoluteTimeGetCurrent() >= deadline {
          partial = true
          break
        }
        if let vals = try? fileURL.resourceValues(forKeys: Set(keys)),
           vals.isRegularFile == true {
          count += 1
          totalBytes += Int64(vals.fileSize ?? 0)
          if count >= maxEntries {
            partial = true
            break
          }
        }
      }
    }
    return (totalBytes, count, partial)
  }

  private static func buildDirectoryPayloadItem(for url: URL) -> [String: Any]? {
    let resolved = (url as NSURL).filePathURL ?? url
    guard resolved.isFileURL else { return nil }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue else {
      return nil
    }
    let stats = computeMacDirectoryStats(url: resolved, maxEntries: 300, maxSeconds: 0.020)
    return [
      "name": resolved.lastPathComponent,
      "path": resolved.path,
      "isDirectory": true,
      "size": stats.totalBytes,
      "fileCount": stats.fileCount,
      "statsPartial": stats.partial,
      "bytes": FlutterStandardTypedData(bytes: Data())
    ]
  }

  private static func buildFilePayloadItem(for url: URL, includeInlineBytes: Bool = true) -> [String: Any]? {
    let resolved = (url as NSURL).filePathURL ?? url
    guard resolved.isFileURL else { return nil }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), !isDir.boolValue else {
      return nil
    }
    let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path)
    let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    guard fileSize >= 0 else { return nil }
    if includeInlineBytes,
       fileSize > 0,
       fileSize <= 8 * 1024 * 1024,
       let data = try? Data(contentsOf: resolved),
       !data.isEmpty {
      return [
        "name": resolved.lastPathComponent,
        "path": resolved.path,
        "isDirectory": false,
        "fileCount": 1,
        "size": fileSize,
        "bytes": FlutterStandardTypedData(bytes: data)
      ]
    }
    return [
      "name": resolved.lastPathComponent,
      "path": resolved.path,
      "isDirectory": false,
      "fileCount": 1,
      "size": fileSize,
      "bytes": FlutterStandardTypedData(bytes: Data())
    ]
  }

  private static func buildFilePayloadItems(for url: URL, limit: Int = 50) -> [[String: Any]] {
    let resolved = (url as NSURL).filePathURL ?? url
    guard resolved.isFileURL else { return [] }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
      return []
    }
    if !isDir.boolValue {
      if let item = buildFilePayloadItem(for: resolved) {
        return [item]
      }
      return []
    }
    if let dirItem = buildDirectoryPayloadItem(for: resolved) {
      return [dirItem]
    }
    return []
  }

  private static func extractFileURLs(from pb: NSPasteboard) -> [URL] {
    var result: [URL] = []
    var seenPaths = Set<String>()

    func appendResolved(_ url: URL) {
      let resolved = (url as NSURL).filePathURL ?? url
      guard resolved.isFileURL else { return }
      let path = resolved.path
      guard !path.isEmpty, !seenPaths.contains(path) else { return }
      seenPaths.insert(path)
      result.append(resolved)
    }

    if let urls = pb.readObjects(
      forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]
    ) as? [URL] {
      for u in urls {
        appendResolved(u)
      }
    }

    if result.isEmpty,
       let urls = pb.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
      for u in urls {
        appendResolved(u)
      }
    }

    if result.isEmpty,
       let filenames = pb.propertyList(
         forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")
       ) as? [String] {
      for path in filenames where !path.isEmpty {
        appendResolved(URL(fileURLWithPath: path))
      }
    }

    if result.isEmpty, let items = pb.pasteboardItems {
      for item in items {
        if let str = item.string(forType: .fileURL)
            ?? item.string(forType: NSPasteboard.PasteboardType("public.file-url")),
           let u = URL(string: str) {
          appendResolved(u)
        } else if let data = item.data(forType: .fileURL)
            ?? item.data(forType: NSPasteboard.PasteboardType("public.file-url")),
                  let u = URL(dataRepresentation: data, relativeTo: nil) {
          appendResolved(u)
        }
      }
    }

    return result
  }

  private func hasValidDragContent(_ sender: NSDraggingInfo) -> Bool {
    if isInternalOutboundDragActive { return false }
    let pb = sender.draggingPasteboard
    if !Self.extractFileURLs(from: pb).isEmpty {
      return true
    }
    if NSImage.canInit(with: pb) {
      return true
    }
    return false
  }

  @objc func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard hasValidDragContent(sender) else { return [] }
    DispatchQueue.main.async { [weak self] in
      self?.utilsChannel?.invokeMethod("onFileDragUpdated", arguments: ["active": true])
    }
    return .copy
  }

  @objc func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard hasValidDragContent(sender) else { return [] }
    return .copy
  }

  @objc func draggingExited(_ sender: NSDraggingInfo?) {
    if isInternalOutboundDragActive { return }
    DispatchQueue.main.async { [weak self] in
      self?.utilsChannel?.invokeMethod("onFileDragUpdated", arguments: ["active": false])
    }
  }

  @objc func draggingEnded(_ sender: NSDraggingInfo) {
    DispatchQueue.main.async { [weak self] in
      self?.utilsChannel?.invokeMethod("onFileDragUpdated", arguments: ["active": false])
    }
  }

  @objc func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
    return hasValidDragContent(sender)
  }

  @objc func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    if isInternalOutboundDragActive { return false }
    let pb = sender.draggingPasteboard
    var items: [[String: Any]] = []
    let urls = Self.extractFileURLs(from: pb)
    for url in urls {
      if items.count >= 50 { break }
      let extracted = Self.buildFilePayloadItems(for: url, limit: 50 - items.count)
      items.append(contentsOf: extracted)
    }
    if items.isEmpty,
       let image = NSImage(pasteboard: pb),
       let tiff = image.tiffRepresentation,
       let bitmap = NSBitmapImageRep(data: tiff),
       let pngData = bitmap.representation(using: .png, properties: [:]) {
      let ts = Int(Date().timeIntervalSince1970)
      items.append([
        "name": "拖拽图片-\(ts).png",
        "size": pngData.count,
        "bytes": FlutterStandardTypedData(bytes: pngData)
      ])
    }
    DispatchQueue.main.async { [weak self] in
      self?.utilsChannel?.invokeMethod("onFileDragUpdated", arguments: ["active": false])
      if !items.isEmpty {
        self?.utilsChannel?.invokeMethod("onFilesDropped", arguments: items)
      }
    }
    return !items.isEmpty
  }

  func draggingSession(
    _ session: NSDraggingSession,
    sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation {
    return .copy
  }

  func draggingSession(
    _ session: NSDraggingSession,
    endedAt screenPoint: NSPoint,
    operation: NSDragOperation
  ) {
    isInternalOutboundDragActive = false
  }

  private func startMacNativeFileDrag(args: [String: Any]?, result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self,
            let hostView = self.contentViewController?.view,
            let rawPaths = args?["paths"] as? [String],
            !rawPaths.isEmpty else {
        result(false)
        return
      }
      var dragItems: [NSDraggingItem] = []
      let mouseScreen = NSEvent.mouseLocation
      let mouseWindow = self.convertPoint(fromScreen: mouseScreen)
      let localPt = hostView.convert(mouseWindow, from: nil)

      for (idx, raw) in rawPaths.prefix(30).enumerated() {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, FileManager.default.fileExists(atPath: trimmed) else {
          continue
        }
        let fileURL = URL(fileURLWithPath: trimmed)
        let item = NSDraggingItem(pasteboardWriter: fileURL as NSURL)
        let icon = NSWorkspace.shared.icon(forFile: trimmed)
        icon.size = NSSize(width: 44, height: 44)
        let offset = CGFloat(idx * 4)
        let frame = NSRect(x: localPt.x - 22 + offset, y: localPt.y - 22 - offset, width: 44, height: 44)
        item.setDraggingFrame(frame, contents: icon)
        dragItems.append(item)
      }

      guard !dragItems.isEmpty else {
        result(false)
        return
      }

      let baseEvent: NSEvent
      if let cur = NSApp.currentEvent,
         cur.type == .leftMouseDragged || cur.type == .leftMouseDown {
        baseEvent = cur
      } else if let synth = NSEvent.mouseEvent(
        with: .leftMouseDown,
        location: mouseWindow,
        modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: self.windowNumber,
        context: nil,
        eventNumber: 0,
        clickCount: 1,
        pressure: 1.0
      ) {
        baseEvent = synth
      } else {
        result(false)
        return
      }

      self.isInternalOutboundDragActive = true
      hostView.beginDraggingSession(with: dragItems, event: baseEvent, source: self)
      result(true)
    }
  }

  private func presentMacFilePicker(
    mediaOnly: Bool,
    pickDirectoriesOnly: Bool = false,
    allowDirectories: Bool = false,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.main.async {
      let panel = NSOpenPanel()
      panel.canChooseFiles = !pickDirectoriesOnly
      panel.canChooseDirectories = pickDirectoriesOnly || allowDirectories
      panel.allowsMultipleSelection = true
      if pickDirectoriesOnly {
        panel.title = "选择要传输或加入剪贴板的文件夹"
      } else {
        panel.title = mediaOnly ? "选择图片或视频发送" : "选择要发送的文件"
      }
      if mediaOnly && !pickDirectoriesOnly {
        panel.allowedFileTypes = [
          "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic",
          "mp4", "mov", "mkv", "webm", "avi", "m4v"
        ]
      }
      panel.beginSheetModal(for: self) { response in
        guard response == .OK else {
          result([])
          return
        }
        let selectedURLs = Array(panel.urls.prefix(30))
        DispatchQueue.global(qos: .userInitiated).async {
          var items: [[String: Any]] = []
          for url in selectedURLs {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
              if let dirItem = Self.buildDirectoryPayloadItem(for: url) {
                items.append(dirItem)
              }
            } else if let fileItem = Self.buildFilePayloadItem(for: url) {
              items.append(fileItem)
            }
          }
          DispatchQueue.main.async {
            result(items)
          }
        }
      }
    }
  }

  private func readMacClipboardFiles(result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      let pb = NSPasteboard.general
      let urls = Self.extractFileURLs(from: pb)
      guard !urls.isEmpty else {
        result([])
        return
      }
      let capped = Array(urls.prefix(50))
      DispatchQueue.global(qos: .userInitiated).async {
        var items: [[String: Any]] = []
        for url in capped {
          var isDir: ObjCBool = false
          guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            continue
          }
          if isDir.boolValue {
            let stats = Self.computeMacDirectoryStats(url: url, maxEntries: 400, maxSeconds: 0.030)
            items.append([
              "name": url.lastPathComponent,
              "path": url.path,
              "isDirectory": true,
              "size": stats.totalBytes,
              "fileCount": stats.fileCount,
              "statsPartial": stats.partial
            ])
          } else {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let sz = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            items.append([
              "name": url.lastPathComponent,
              "path": url.path,
              "isDirectory": false,
              "size": sz,
              "fileCount": 1
            ])
          }
        }
        DispatchQueue.main.async {
          result(items)
        }
      }
    }
  }

  private func writeMacClipboardFiles(args: [String: Any]?, result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      guard let rawPaths = args?["paths"] as? [String], !rawPaths.isEmpty else {
        result(false)
        return
      }
      var nsUrls: [NSURL] = []
      for raw in rawPaths {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty && FileManager.default.fileExists(atPath: p) {
          nsUrls.append(URL(fileURLWithPath: p) as NSURL)
        }
      }
      guard !nsUrls.isEmpty else {
        result(false)
        return
      }
      let pb = NSPasteboard.general
      pb.clearContents()
      let ok = pb.writeObjects(nsUrls)
      result(ok)
    }
  }

  private func readMacClipboardImage(imageOnly: Bool = false, result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      let pb = NSPasteboard.general
      if let urls = pb.readObjects(forClasses: [NSURL.self], options: nil) as? [ URL ] {
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "heic"]
        for url in urls where url.isFileURL {
          if imageOnly {
            let ext = url.pathExtension.lowercased()
            if !imageExts.contains(ext) {
              continue
            }
            if let attr = try? FileManager.default.attributesOfItem(atPath: url.path),
               let sz = attr[.size] as? NSNumber,
               sz.int64Value > 8 * 1024 * 1024 {
              continue
            }
          }
          if let item = Self.buildFilePayloadItem(for: url) {
            result(item)
            return
          }
        }
        if imageOnly && !urls.isEmpty {
          result(nil)
          return
        }
      }
      if let image = NSImage(pasteboard: pb),
         let tiff = image.tiffRepresentation,
         let bitmap = NSBitmapImageRep(data: tiff),
         let pngData = bitmap.representation(using: .png, properties: [:]) {
        let ts = Int(Date().timeIntervalSince1970)
        result([
          "name": "粘贴图片-\(ts).png",
          "bytes": FlutterStandardTypedData(bytes: pngData),
          "width": bitmap.pixelsWide,
          "height": bitmap.pixelsHigh
        ])
        return
      }
      result(nil)
    }
  }

  private func writeMacClipboardImage(args: [String: Any]?, result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      guard let typedData = args?["bytes"] as? FlutterStandardTypedData,
            !typedData.data.isEmpty,
            let image = NSImage(data: typedData.data) else {
        result(false)
        return
      }
      let pb = NSPasteboard.general
      pb.clearContents()
      let ok = pb.writeObjects([image])
      result(ok)
    }
  }

  private func captureMacInteractiveScreenshot(result: @escaping FlutterResult) {
    DispatchQueue.global(qos: .userInitiated).async {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
      proc.arguments = ["-i", "-c"]
      do {
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus == 0 {
          DispatchQueue.main.async {
            self.readMacClipboardImage(result: result)
          }
        } else {
          DispatchQueue.main.async {
            result(nil)
          }
        }
      } catch {
        DispatchQueue.main.async {
          result(nil)
        }
      }
    }
  }

  private func startMacVoiceRecording(result: @escaping FlutterResult) {
    AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
      DispatchQueue.main.async {
        guard let self = self else {
          result(["ok": false, "error": "窗口已关闭"])
          return
        }
        if !granted {
          result(["ok": false, "error": "未授予麦克风录音权限，请在系统设置 -> 隐私与安全性 -> 麦克风中开启"])
          return
        }
        if let existing = self.activeVoiceRecorder, existing.isRecording {
          existing.stop()
        }
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        let fileURL = URL(fileURLWithPath: NSTemporaryDirectory())
          .appendingPathComponent("voice_\(ts).m4a")
        let settings: [String: Any] = [
          AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
          AVSampleRateKey: 44100.0,
          AVNumberOfChannelsKey: 1,
          AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
          AVEncoderBitRateKey: 64000
        ]
        do {
          let recorder = try AVAudioRecorder(url: fileURL, settings: settings)
          recorder.isMeteringEnabled = true
          if recorder.prepareToRecord() && recorder.record() {
            self.activeVoiceRecorder = recorder
            self.activeVoiceRecordURL = fileURL
            self.activeVoiceRecordStartedAt = Date()
            result([
              "ok": true,
              "path": fileURL.path,
              "mimeType": "audio/mp4"
            ])
          } else {
            result(["ok": false, "error": "无法启动麦克风录音设备"])
          }
        } catch {
          result(["ok": false, "error": error.localizedDescription])
        }
      }
    }
  }

  private func stopMacVoiceRecording(result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(nil)
        return
      }
      let startedAt = self.activeVoiceRecordStartedAt ?? Date()
      if let recorder = self.activeVoiceRecorder {
        recorder.stop()
      }
      self.activeVoiceRecorder = nil
      self.activeVoiceRecordStartedAt = nil
      guard let fileURL = self.activeVoiceRecordURL else {
        result(nil)
        return
      }
      self.activeVoiceRecordURL = nil
      let elapsedSec = max(1, Int(round(Date().timeIntervalSince(startedAt))))
      if let data = try? Data(contentsOf: fileURL), !data.isEmpty {
        result([
          "ok": true,
          "path": fileURL.path,
          "name": fileURL.lastPathComponent,
          "mimeType": "audio/mp4",
          "duration": elapsedSec,
          "size": data.count,
          "bytes": FlutterStandardTypedData(bytes: data)
        ])
      } else {
        result(nil)
      }
    }
  }

  private func cancelMacVoiceRecording(result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(false)
        return
      }
      self.activeVoiceRecorder?.stop()
      self.activeVoiceRecorder = nil
      self.activeVoiceRecordStartedAt = nil
      if let url = self.activeVoiceRecordURL {
        try? FileManager.default.removeItem(at: url)
      }
      self.activeVoiceRecordURL = nil
      result(true)
    }
  }

  private func recognizeMacVoiceToText(args: [String: Any], result: @escaping FlutterResult) {
    let path = (args["path"] as? String) ?? ""
    guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
      DispatchQueue.main.async {
        NSApp.sendAction(Selector(("startDictation:")), to: nil, from: nil)
        result(["ok": true, "text": "", "dictationTriggered": true])
      }
      return
    }
    let fileURL = URL(fileURLWithPath: path)
    SFSpeechRecognizer.requestAuthorization { authStatus in
      guard authStatus == .authorized else {
        DispatchQueue.main.async {
          result(["ok": false, "error": "未开启系统语音识别权限"])
        }
        return
      }
      let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
        ?? SFSpeechRecognizer(locale: Locale.current)
      guard let validRecognizer = recognizer, validRecognizer.isAvailable else {
        DispatchQueue.main.async {
          result(["ok": false, "error": "当前系统语音识别服务暂不可用"])
        }
        return
      }
      let request = SFSpeechURLRecognitionRequest(url: fileURL)
      request.shouldReportPartialResults = false
      var didFinish = false
      validRecognizer.recognitionTask(with: request) { res, err in
        if didFinish { return }
        if let res = res, res.isFinal {
          didFinish = true
          let text = res.bestTranscription.formattedString
          DispatchQueue.main.async {
            result(["ok": true, "text": text])
          }
        } else if let err = err {
          didFinish = true
          DispatchQueue.main.async {
            result(["ok": false, "error": err.localizedDescription])
          }
        }
      }
    }
  }

  private func reportMacIncomingSystemCall(args: [String: Any], result: @escaping FlutterResult) {
    let callerName = (args["callerName"] as? String) ?? "Telegram 来电"
    let peer = (args["peer"] as? String) ?? ""
    let accountId = (args["accountId"] as? String) ?? "default"

    DispatchQueue.main.async { [weak self] in
      NSApp.requestUserAttention(.criticalRequest)
      NSSound(named: NSSound.Name("Glass"))?.play()
      let content = UNMutableNotificationContent()
      content.title = "📞 \(callerName) 正在呼叫您"
      content.subtitle = "Telegram 实时语音通话来电"
      content.body = "点击通知立即进入应用接听语音通话"
      content.sound = .default
      content.userInfo = [
        "key": "tg_call:\(accountId):\(peer)",
        "accountId": accountId,
        "peer": peer,
        "messageId": 0,
        "isIncomingCall": true
      ]
      let req = UNNotificationRequest(
        identifier: "tg_incoming_call",
        content: content,
        trigger: nil
      )
      UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
      if self?.isMiniaturized == true {
        self?.deminiaturize(nil)
      }
      result(["ok": true, "callKit": false])
    }
  }

  private func checkMacDesktopPermissions(prompt: Bool, result: @escaping FlutterResult) {
    var hasScreenCapture = CGPreflightScreenCaptureAccess()
    if prompt && !hasScreenCapture {
      hasScreenCapture = CGRequestScreenCaptureAccess()
    }
    var hasAccessibility = AXIsProcessTrusted()
    if prompt && !hasAccessibility {
      let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
      hasAccessibility = AXIsProcessTrustedWithOptions(opts)
    }
    result([
      "screenCapture": hasScreenCapture,
      "accessibility": hasAccessibility
    ])
  }

  private static func migrateSandboxedContainerPreferencesIfNeeded() {
    let home = NSHomeDirectory()
    let containerPlistPath = "\(home)/Library/Containers/com.linsion.m3u8Client/Data/Library/Preferences/com.linsion.m3u8Client.plist"
    guard FileManager.default.fileExists(atPath: containerPlistPath),
          let dict = NSDictionary(contentsOfFile: containerPlistPath) as? [String: Any] else {
      return
    }
    let defaults = UserDefaults.standard
    var didMigrate = false
    for (key, value) in dict where key.hasPrefix("flutter.") {
      if defaults.object(forKey: key) == nil {
        defaults.set(value, forKey: key)
        didMigrate = true
      }
    }
    if didMigrate {
      defaults.synchronize()
    }
  }

  private static func enumerateOrderedMacDisplays() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
    var displayIds = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    let err = CGGetActiveDisplayList(16, &displayIds, &count)
    if err != .success || count == 0 {
      let mainId = CGMainDisplayID()
      return [(id: mainId, bounds: CGDisplayBounds(mainId))]
    }
    let active = Array(displayIds.prefix(Int(count))).map { (id: $0, bounds: CGDisplayBounds($0)) }
    return active.sorted { a, b in
      if abs(a.bounds.origin.x - b.bounds.origin.x) > 1.0 {
        return a.bounds.origin.x < b.bounds.origin.x
      }
      return a.bounds.origin.y < b.bounds.origin.y
    }
  }

  private func captureSingleOrUnionFallbackImage(targetBounds: CGRect, displayNumber1Based: Int?) -> CGImage? {
    // 1. Composited Quartz WindowServer capture across ALL windows (Menu Bar, Dock, Finder, all apps & monitors!)
    if let composited = CGWindowListCreateImage(
      targetBounds,
      .optionOnScreenOnly,
      kCGNullWindowID,
      [.bestResolution]
    ), composited.width > 16, composited.height > 16 {
      return composited
    }
    // 2. CLI `/usr/sbin/screencapture` fallback
    let tmpPath = NSTemporaryDirectory() + "lg_desk_\(ProcessInfo.processInfo.processIdentifier).jpg"
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    if let dNum = displayNumber1Based {
      proc.arguments = ["-x", "-C", "-D", "\(dNum)", "-t", "jpg", tmpPath]
    } else {
      proc.arguments = ["-x", "-C", "-t", "jpg", tmpPath]
    }
    try? proc.run()
    proc.waitUntilExit()
    defer { try? FileManager.default.removeItem(atPath: tmpPath) }
    if let nsImg = NSImage(contentsOfFile: tmpPath),
       let tiff = nsImg.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff) {
      return rep.cgImage
    }
    return nil
  }

  private func captureMacDesktopScreenJpeg(
    maxWidth: Int,
    quality: Int,
    displayIndex: Int,
    result: @escaping FlutterResult
  ) {
    var hasAccess = CGPreflightScreenCaptureAccess()
    if !hasAccess && !didAutoPromptScreenCapture {
      didAutoPromptScreenCapture = true
      hasAccess = CGRequestScreenCaptureAccess()
    }
    let grantedSnapshot = hasAccess

    desktopCaptureQueue.async { [weak self] in
      guard let self = self else {
        DispatchQueue.main.async { result(nil) }
        return
      }
      let displays = Self.enumerateOrderedMacDisplays()
      let displayCount = max(1, displays.count)
      let clampedMaxW = max(480, min(3840, maxWidth))

      // Resolve target desktop bounds:
      // displayIndex < 0 (or single monitor) -> ALL displays union panorama (complete macOS desktop!)
      // displayIndex >= 0 -> specific monitor `displays[displayIndex % displayCount]`
      let selectedDisplays: [(id: CGDirectDisplayID, bounds: CGRect)]
      let effectiveIndex: Int
      if displayIndex >= 0 && displayCount > 1 {
        let idx = displayIndex % displayCount
        selectedDisplays = [displays[idx]]
        effectiveIndex = idx
      } else {
        selectedDisplays = displays
        effectiveIndex = displayCount > 1 ? -1 : 0
      }

      var unionBounds = selectedDisplays[0].bounds
      for d in selectedDisplays.dropFirst() {
        unionBounds = unionBounds.union(d.bounds)
      }
      if unionBounds.width <= 1 || unionBounds.height <= 1 {
        unionBounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
      }

      self.activeDesktopBoundsLock.lock()
      self.activeCapturedDesktopBounds = unionBounds
      self.activeSelectedDisplayIndex = effectiveIndex
      self.activeDesktopBoundsLock.unlock()

      let mousePt = CGEvent(source: nil)?.location ?? CGPoint(x: unionBounds.midX, y: unionBounds.midY)
      let normX = max(0.0, min(1.0, (mousePt.x - unionBounds.origin.x) / max(1.0, unionBounds.width)))
      let normY = max(0.0, min(1.0, (mousePt.y - unionBounds.origin.y) / max(1.0, unionBounds.height)))

      // Compute output pixel dimensions (preserving Retina HiDPI up to clampedMaxW!)
      var maxBackingRatio: CGFloat = 1.0
      for d in selectedDisplays {
        let ratio = CGFloat(CGDisplayPixelsWide(d.id)) / max(1.0, d.bounds.width)
        if ratio > maxBackingRatio { maxBackingRatio = ratio }
      }
      let rawPixelW = unionBounds.width * min(2.0, max(1.0, maxBackingRatio))
      let rawPixelH = unionBounds.height * min(2.0, max(1.0, maxBackingRatio))
      let scale = min(1.0, CGFloat(clampedMaxW) / max(1.0, rawPixelW))
      let dstW = max(2, Int(rawPixelW * scale) & ~1)
      let dstH = max(2, Int(rawPixelH * scale) & ~1)

      let ctx: CGContext
      if let existing = self.cachedCaptureCtx,
         self.cachedCaptureW == dstW,
         self.cachedCaptureH == dstH {
        ctx = existing
      } else {
        guard let created = CGContext(
          data: nil,
          width: dstW,
          height: dstH,
          bitsPerComponent: 8,
          bytesPerRow: 0,
          space: self.cachedDeviceRgb,
          bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
          DispatchQueue.main.async { result(nil) }
          return
        }
        created.interpolationQuality = .medium
        self.cachedCaptureCtx = created
        self.cachedCaptureW = dstW
        self.cachedCaptureH = dstH
        ctx = created
      }

      ctx.setFillColor(NSColor.black.cgColor)
      ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(dstW), height: CGFloat(dstH)))
      ctx.interpolationQuality = quality >= 84 ? .high : .medium

      // 1. Primary Fast Path: ScreenCaptureKit Metal GPU 60fps SCStream (captures ALL windows, Menu Bar, Dock, Spaces on macOS 12.3~26+!)
      var capturedAllViaSck = false
      if #available(macOS 12.3, *) {
        var perDisplayImages: [(bounds: CGRect, image: CGImage)] = []
        for d in selectedDisplays {
          let perDispTargetW = max(960, Int(CGFloat(dstW) * (d.bounds.width / unionBounds.width)))
          if let scImg = MacScreenCaptureKitManager.shared.frameForDisplay(d.id, maxWidth: perDispTargetW) {
            perDisplayImages.append((bounds: d.bounds, image: scImg))
          }
        }
        if perDisplayImages.count == selectedDisplays.count {
          capturedAllViaSck = true
          for item in perDisplayImages {
            let relX = (item.bounds.origin.x - unionBounds.origin.x) / unionBounds.width
            // Quartz global display coordinates have Y increasing downward; CGContext has Y increasing upward!
            let relTopY = (item.bounds.origin.y - unionBounds.origin.y) / unionBounds.height
            let relW = item.bounds.width / unionBounds.width
            let relH = item.bounds.height / unionBounds.height
            let drawRect = CGRect(
              x: relX * CGFloat(dstW),
              y: (1.0 - relTopY - relH) * CGFloat(dstH),
              width: relW * CGFloat(dstW),
              height: relH * CGFloat(dstH)
            )
            ctx.draw(item.image, in: drawRect)
          }
        }
      }

      // 2. Instant First-Frame / Fallback Path while SCStream initializes on frame #1
      if !capturedAllViaSck {
        let singleDispNum = (effectiveIndex >= 0) ? (effectiveIndex + 1) : nil
        guard let fallbackCg = self.captureSingleOrUnionFallbackImage(
          targetBounds: unionBounds,
          displayNumber1Based: singleDispNum
        ) else {
          DispatchQueue.main.async { result(nil) }
          return
        }
        ctx.draw(fallbackCg, in: CGRect(x: 0, y: 0, width: CGFloat(dstW), height: CGFloat(dstH)))
      }

      guard let scaledCg = ctx.makeImage() else {
        DispatchQueue.main.async { result(nil) }
        return
      }
      let compFactor = max(0.25, min(0.96, Double(quality) / 100.0))
      var jpegData: Data?
      if let mData = CFDataCreateMutable(nil, 0),
         let dest = CGImageDestinationCreateWithData(mData, "public.jpeg" as CFString, 1, nil) {
        let opts = [kCGImageDestinationLossyCompressionQuality: compFactor] as CFDictionary
        CGImageDestinationAddImage(dest, scaledCg, opts)
        if CGImageDestinationFinalize(dest) {
          jpegData = mData as Data
        }
      }
      if jpegData == nil {
        let bmp = NSBitmapImageRep(cgImage: scaledCg)
        jpegData = bmp.representation(
          using: .jpeg,
          properties: [.compressionFactor: NSNumber(value: compFactor)]
        )
      }
      guard let finalJpeg = jpegData else {
        DispatchQueue.main.async { result(nil) }
        return
      }
      DispatchQueue.main.async {
        result([
          "bytes": FlutterStandardTypedData(bytes: finalJpeg),
          "width": dstW,
          "height": dstH,
          "cursorX": normX,
          "cursorY": normY,
          "displayCount": displayCount,
          "displayIndex": effectiveIndex,
          "screenCaptureGranted": grantedSnapshot
        ])
      }
    }
  }

  private func nextMacClickState(at pt: CGPoint) -> Int64 {
    let now = ProcessInfo.processInfo.systemUptime
    let maxInterval = NSEvent.doubleClickInterval
    let dist = hypot(pt.x - lastMacLeftDownPt.x, pt.y - lastMacLeftDownPt.y)
    if (now - lastMacLeftDownAt) <= maxInterval && dist <= 8.0 {
      currentMacClickCount = min(3, currentMacClickCount + 1)
    } else {
      currentMacClickCount = 1
    }
    lastMacLeftDownAt = now
    lastMacLeftDownPt = pt
    return currentMacClickCount
  }

  private func injectMacDesktopMouseEvent(args: [String: Any], result: @escaping FlutterResult) {
    let type = (args["type"] as? String) ?? "tap"
    let nx = max(0.0, min(1.0, (args["nx"] as? NSNumber)?.doubleValue ?? 0.5))
    let ny = max(0.0, min(1.0, (args["ny"] as? NSNumber)?.doubleValue ?? 0.5))
    let deltaX = (args["deltaX"] as? NSNumber)?.int32Value ?? 0
    let deltaY = (args["deltaY"] as? NSNumber)?.int32Value ?? 0

    activeDesktopBoundsLock.lock()
    var bounds = activeCapturedDesktopBounds
    activeDesktopBoundsLock.unlock()
    if bounds.width <= 1.0 || bounds.height <= 1.0 {
      let displays = Self.enumerateOrderedMacDisplays()
      bounds = displays[0].bounds
      for d in displays.dropFirst() {
        bounds = bounds.union(d.bounds)
      }
    }
    let pt = CGPoint(
      x: bounds.origin.x + CGFloat(nx) * bounds.width,
      y: bounds.origin.y + CGFloat(ny) * bounds.height
    )
    let src = remoteEventSource
    src?.localEventsSuppressionInterval = 0.0

    // Post CGEvents directly to `.cghidEventTap` without calling `CGWarpMouseCursorPosition`
    // (avoiding macOS WindowServer's 250ms hardware cursor-warp event suppression penalty!)
    switch type {
    case "move":
      if let ev = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
        ev.post(tap: .cghidEventTap)
      }
    case "down":
      let clickState = nextMacClickState(at: pt)
      if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
        move.post(tap: .cghidEventTap)
      }
      if let ev = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left) {
        ev.setIntegerValueField(.mouseEventClickState, value: clickState)
        ev.post(tap: .cghidEventTap)
      }
    case "drag":
      if let ev = CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
        ev.setIntegerValueField(.mouseEventClickState, value: max(1, currentMacClickCount))
        ev.post(tap: .cghidEventTap)
      }
    case "up":
      if let ev = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
        ev.setIntegerValueField(.mouseEventClickState, value: max(1, currentMacClickCount))
        ev.post(tap: .cghidEventTap)
      }
    case "tap":
      let clickState = nextMacClickState(at: pt)
      if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
        move.post(tap: .cghidEventTap)
      }
      if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
         let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
        down.setIntegerValueField(.mouseEventClickState, value: clickState)
        up.setIntegerValueField(.mouseEventClickState, value: clickState)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
      }
    case "double_tap":
      lastMacLeftDownAt = 0
      currentMacClickCount = 2
      if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
        move.post(tap: .cghidEventTap)
      }
      for clickNum: Int64 in 1...2 {
        if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
           let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
          down.setIntegerValueField(.mouseEventClickState, value: clickNum)
          up.setIntegerValueField(.mouseEventClickState, value: clickNum)
          down.post(tap: .cghidEventTap)
          up.post(tap: .cghidEventTap)
        }
      }
    case "right_click":
      if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
        move.post(tap: .cghidEventTap)
      }
      if let down = CGEvent(mouseEventSource: src, mouseType: .rightMouseDown, mouseCursorPosition: pt, mouseButton: .right),
         let up = CGEvent(mouseEventSource: src, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right) {
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
      }
    case "right_down":
      if let down = CGEvent(mouseEventSource: src, mouseType: .rightMouseDown, mouseCursorPosition: pt, mouseButton: .right) {
        down.post(tap: .cghidEventTap)
      }
    case "right_up":
      if let up = CGEvent(mouseEventSource: src, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right) {
        up.post(tap: .cghidEventTap)
      }
    case "middle_click":
      if let down = CGEvent(mouseEventSource: src, mouseType: .otherMouseDown, mouseCursorPosition: pt, mouseButton: .center),
         let up = CGEvent(mouseEventSource: src, mouseType: .otherMouseUp, mouseCursorPosition: pt, mouseButton: .center) {
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
      }
    case "scroll":
      if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
        move.post(tap: .cghidEventTap)
      }
      if let scrollEv = CGEvent(
        scrollWheelEvent2Source: src,
        units: .pixel,
        wheelCount: 2,
        wheel1: deltaY,
        wheel2: deltaX,
        wheel3: 0
      ) {
        scrollEv.post(tap: .cghidEventTap)
      }
    default:
      break
    }
    result(true)
  }

  private func injectMacDesktopKeyEvent(args: [String: Any], result: @escaping FlutterResult) {
    let rawKey = ((args["key"] as? String) ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    let text = (args["text"] as? String) ?? ""
    let explicitMods = (args["modifiers"] as? [String])?.map { $0.lowercased() } ?? []
    let src = remoteEventSource

    if !text.isEmpty {
      let utf16Chars = Array(text.utf16)
      if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
         let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
        down.keyboardSetUnicodeString(stringLength: utf16Chars.count, unicodeString: utf16Chars)
        up.keyboardSetUnicodeString(stringLength: utf16Chars.count, unicodeString: utf16Chars)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
      }
      result(true)
      return
    }

    if rawKey == "minimize_app" || rawKey == "hide_app" {
      DispatchQueue.main.async { [weak self] in
        self?.miniaturize(nil)
      }
      result(true)
      return
    }

    // Parse compound shortcuts like "cmd+c", "ctrl+v", "alt+tab", "win+d", "show_desktop"
    var flags: CGEventFlags = []
    var baseKey = rawKey
    if rawKey == "show_desktop" || rawKey == "win+d" {
      DispatchQueue.main.async { [weak self] in
        self?.miniaturize(nil)
      }
      baseKey = "f11"
      flags.insert(.maskSecondaryFn)
    } else if rawKey == "mission_control" || rawKey == "win+tab" {
      baseKey = "up"
      flags.insert(.maskControl)
    } else if rawKey.contains("+") {
      let parts = rawKey.split(separator: "+").map { String($0) }
      baseKey = parts.last ?? rawKey
      for mod in parts.dropLast() {
        switch mod {
        case "cmd", "meta", "win", "command":
          flags.insert(.maskCommand)
        case "ctrl", "control":
          // On macOS, map standard Ctrl+C/V/X/A/Z/W shortcuts from Windows-style remote toolbar to Command
          if ["c", "v", "x", "a", "z", "w", "q", "f", "s", "t", "r"].contains(baseKey) {
            flags.insert(.maskCommand)
          } else {
            flags.insert(.maskControl)
          }
        case "alt", "option":
          if baseKey == "tab" {
            flags.insert(.maskCommand)
          } else {
            flags.insert(.maskAlternate)
          }
        case "shift":
          flags.insert(.maskShift)
        default:
          break
        }
      }
    }
    for mod in explicitMods {
      switch mod {
      case "cmd", "meta", "win", "command":
        flags.insert(.maskCommand)
      case "ctrl", "control":
        flags.insert(.maskControl)
      case "alt", "option":
        flags.insert(.maskAlternate)
      case "shift":
        flags.insert(.maskShift)
      default:
        break
      }
    }

    let keyCodeMap: [String: CGKeyCode] = [
      "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
      "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
      "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
      "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
      "enter": 36, "ok": 36, "return": 36,
      "l": 37, "j": 38, "k": 40, ";": 41, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
      "tab": 48,
      "space": 49, "play_pause": 49,
      "backspace": 51,
      "delete": 117, "del": 117,
      "escape": 53, "esc": 53, "back": 53,
      "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
      "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
      "left": 123, "right": 124, "down": 125, "up": 126,
      "home": 115, "end": 119, "pageup": 116, "pagedown": 121
    ]
    if let code = keyCodeMap[baseKey] {
      if let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
         let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
        if !flags.isEmpty {
          down.flags = flags
          up.flags = flags
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
      }
      result(true)
      return
    }
    result(false)
  }

  private func handleNotificationMethodCall(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let center = UNUserNotificationCenter.current()
    switch call.method {
    case "requestPermission":
      center.requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
        DispatchQueue.main.async {
          result(granted)
        }
      }
    case "getPermissionStatus":
      center.getNotificationSettings { settings in
        let granted = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
        DispatchQueue.main.async {
          result(granted)
        }
      }
    case "showNotification":
      guard let args = call.arguments as? [String: Any] else {
        result(false)
        return
      }
      let key = (args["key"] as? String) ?? UUID().uuidString
      let category = (args["category"] as? String) ?? "telegram"
      let title = (args["title"] as? String) ?? (category == "peer" ? "设备互联新消息" : "Telegram 新消息")
      let subtitle = (args["subtitle"] as? String) ?? ""
      let body = (args["body"] as? String) ?? ""
      let accountId = (args["accountId"] as? String) ?? "default"
      let peer = (args["peer"] as? String) ?? ""
      let messageId = (args["messageId"] as? Int) ?? 0
      let playSound = (args["playSound"] as? Bool) ?? true
      let showOverlay = (args["showOverlay"] as? Bool) ?? true

      if showOverlay {
        let overlayItem = MacFloatingNotifItem(
          key: key,
          category: category,
          title: title,
          subtitle: subtitle,
          body: body,
          accountId: accountId,
          peer: peer,
          messageId: messageId
        )
        DispatchQueue.main.async { [weak self] in
          if playSound {
            NSSound(named: NSSound.Name("Glass"))?.play()
          }
          MacSystemNotificationOverlayManager.shared.onTap = { [weak self] tapped in
            self?.activateFromNotification(payload: [
              "key": tapped.key,
              "category": tapped.category,
              "accountId": tapped.accountId,
              "peer": tapped.peer,
              "messageId": tapped.messageId,
            ])
          }
          MacSystemNotificationOverlayManager.shared.show(item: overlayItem)
        }
      }

      let content = UNMutableNotificationContent()
      content.title = title
      if !subtitle.isEmpty {
        content.subtitle = subtitle
      }
      content.body = body
      if playSound && !showOverlay {
        content.sound = .default
      }
      content.threadIdentifier = "\(category):\(accountId):\(peer)"
      content.userInfo = [
        "key": key,
        "category": category,
        "accountId": accountId,
        "peer": peer,
        "messageId": messageId
      ]

      let identifier = "\(category):\(key)"
      let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
      center.add(request) { _ in
        DispatchQueue.main.async {
          // Return true when the system-wide floating panel was presented so
          // the app always shows notifications across all Spaces/apps even if
          // Notification Center permission is denied or silenced.
          result(showOverlay)
        }
      }
    case "dismissNotification":
      if let args = call.arguments as? [String: Any],
         let key = args["key"] as? String {
        let ids = ["tg:\(key)", "telegram:\(key)", "peer:\(key)", "system:\(key)"]
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
        DispatchQueue.main.async {
          MacSystemNotificationOverlayManager.shared.dismiss(key: key)
        }
      }
      result(true)
    case "dismissAllNotifications":
      center.removeAllDeliveredNotifications()
      center.removeAllPendingNotificationRequests()
      DispatchQueue.main.async {
        MacSystemNotificationOverlayManager.shared.dismissAll()
        NSApp.dockTile.badgeLabel = nil
      }
      result(true)
    case "setBadgeCount":
      let count = (call.arguments as? [String: Any])?["count"] as? Int ?? 0
      DispatchQueue.main.async {
        NSApp.dockTile.badgeLabel = count > 0 ? (count > 99 ? "99+" : "\(count)") : nil
        result(true)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if #available(macOS 11.0, *) {
      completionHandler([.banner, .list, .sound])
    } else {
      completionHandler([.alert, .sound])
    }
  }

  private func activateFromNotification(payload: [String: Any]) {
    DispatchQueue.main.async { [weak self] in
      if let key = payload["key"] as? String, !key.isEmpty {
        MacSystemNotificationOverlayManager.shared.dismiss(key: key)
      }
      NSApp.activate(ignoringOtherApps: true)
      if self?.isMiniaturized == true {
        self?.deminiaturize(nil)
      }
      self?.makeKeyAndOrderFront(nil)
      self?.notificationsChannel?.invokeMethod("onNotificationTapped", arguments: payload)
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let info = response.notification.request.content.userInfo
    let payload: [String: Any] = [
      "key": (info["key"] as? String) ?? "",
      "category": (info["category"] as? String) ?? "telegram",
      "accountId": (info["accountId"] as? String) ?? "default",
      "peer": (info["peer"] as? String) ?? "",
      "messageId": (info["messageId"] as? Int) ?? 0
    ]
    activateFromNotification(payload: payload)
    completionHandler()
  }

  private func handleMacOpenLocalFile(path: String, showChooser: Bool, result: @escaping FlutterResult) {
    guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
      result(false)
      return
    }
    let fileURL = URL(fileURLWithPath: path)
    if !showChooser {
      let ok = NSWorkspace.shared.open(fileURL)
      result(ok)
      return
    }

    DispatchQueue.main.async {
      let appURLs = NSWorkspace.shared.urlsForApplications(toOpen: fileURL)
      let menu = NSMenu(title: "选择打开方式")
      let helper = MacOpenWithMenuTarget.shared
      helper.currentFileURL = fileURL

      if appURLs.isEmpty {
        helper.pickCustomApplicationAndOpen(fileURL: fileURL)
        result(true)
        return
      }

      for (idx, appURL) in appURLs.prefix(20).enumerated() {
        let appName = FileManager.default.displayName(atPath: appURL.path)
          .replacingOccurrences(of: ".app", with: "")
        let label = idx == 0 ? "\(appName)（默认）" : appName
        let item = NSMenuItem(
          title: label,
          action: #selector(MacOpenWithMenuTarget.openWithSelectedApp(_:)),
          keyEquivalent: ""
        )
        item.target = helper
        item.representedObject = appURL
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        icon.size = NSSize(width: 16, height: 16)
        item.image = icon
        menu.addItem(item)
      }

      menu.addItem(NSMenuItem.separator())
      let customItem = NSMenuItem(
        title: "选择其他应用程序...",
        action: #selector(MacOpenWithMenuTarget.openWithOtherApp(_:)),
        keyEquivalent: ""
      )
      customItem.target = helper
      menu.addItem(customItem)

      menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
      result(true)
    }
  }
}

private final class MacOpenWithMenuTarget: NSObject {
  static let shared = MacOpenWithMenuTarget()
  var currentFileURL: URL?

  @objc func openWithSelectedApp(_ sender: NSMenuItem) {
    guard let fileURL = currentFileURL,
          let appURL = sender.representedObject as? URL else { return }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: config, completionHandler: nil)
  }

  @objc func openWithOtherApp(_ sender: NSMenuItem) {
    guard let fileURL = currentFileURL else { return }
    pickCustomApplicationAndOpen(fileURL: fileURL)
  }

  func pickCustomApplicationAndOpen(fileURL: URL) {
    let panel = NSOpenPanel()
    panel.title = "选择用于打开「\(fileURL.lastPathComponent)」的应用程序"
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    if panel.runModal() == .OK, let appURL = panel.url {
      let config = NSWorkspace.OpenConfiguration()
      config.activates = true
      NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: config, completionHandler: nil)
    }
  }
}

private struct MacFloatingNotifItem {
  let key: String
  let category: String
  let title: String
  let subtitle: String
  let body: String
  let accountId: String
  let peer: String
  let messageId: Int
  var createdAt: Date = Date()
}

private final class MacFloatingNotifPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

// Resolve both sides of each color pair against the panel's appearance. A
// behind-window material can turn almost white over a bright desktop.
private enum MacNotifStyle {
  static let width: CGFloat = 368
  static let headerHeight: CGFloat = 36

  static func color(light: Int, dark: Int) -> NSColor {
    NSColor(name: nil) { appearance in
      let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
      return NSColor(
        srgbRed: CGFloat((rgb >> 16) & 255) / 255,
        green: CGFloat((rgb >> 8) & 255) / 255,
        blue: CGFloat(rgb & 255) / 255,
        alpha: 1
      )
    }
  }

  static let background = color(light: 0xFFFFFF, dark: 0x19232F)
  static let hover = color(light: 0xEFF6FF, dark: 0x233448)
  static let header = color(light: 0xF2F5F9, dark: 0x222F3F)
  static let border = color(light: 0xD2DAE4, dark: 0x425367)
  static let body = color(light: 0x273548, dark: 0xE6EEF8)
  static let secondary = color(light: 0x47596E, dark: 0xC9D8EA)
  static let blue = color(light: 0x005BAE, dark: 0x81C5FF)
  static let teal = color(light: 0x006B65, dark: 0x69E0D0)
}

private final class MacNotifCardView: NSView {
  let item: MacFloatingNotifItem
  private let onTap: (MacFloatingNotifItem) -> Void
  private let onDismiss: (String) -> Void
  private var trackingAreaRef: NSTrackingArea?
  private var isHovered = false
  private var downPoint: NSPoint = .zero

  init(
    item: MacFloatingNotifItem,
    width: CGFloat,
    onTap: @escaping (MacFloatingNotifItem) -> Void,
    onDismiss: @escaping (String) -> Void
  ) {
    self.item = item
    self.onTap = onTap
    self.onDismiss = onDismiss
    let isPeer = item.category == "peer"
    let accent = isPeer ? MacNotifStyle.teal : MacNotifStyle.blue
    let textX: CGFloat = 60
    let textW = width - textX - 40
    let bodyLabel = NSTextField(wrappingLabelWithString: item.body)
    bodyLabel.font = .systemFont(ofSize: 14, weight: .regular)
    bodyLabel.textColor = MacNotifStyle.body
    bodyLabel.maximumNumberOfLines = 2
    bodyLabel.lineBreakMode = .byWordWrapping
    bodyLabel.cell?.truncatesLastVisibleLine = true
    bodyLabel.isSelectable = false
    let bodyWidth = width - textX - 14
    let bodySize = bodyLabel.sizeThatFits(NSSize(width: bodyWidth, height: .greatestFiniteMagnitude))
    let bodyHeight = min(40, max(20, ceil(bodySize.height)))
    let height = 64 + bodyHeight
    super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
    wantsLayer = true

    let iconBg = NSView(frame: NSRect(x: 14, y: height - 52, width: 36, height: 36))
    iconBg.wantsLayer = true
    iconBg.layer?.cornerRadius = 18
    iconBg.layer?.backgroundColor = (isPeer
      ? NSColor(srgbRed: 0.0, green: 0.47, blue: 0.45, alpha: 1)
      : NSColor(srgbRed: 0.04, green: 0.42, blue: 0.79, alpha: 1)).cgColor
    let iconView = NSImageView(frame: NSRect(x: 7, y: 7, width: 22, height: 22))
    let symbolName = isPeer ? "laptopcomputer.and.iphone" : "paperplane.fill"
    iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
    iconView.symbolConfiguration = .init(pointSize: 16, weight: .medium)
    iconView.contentTintColor = .white
    iconBg.addSubview(iconView)
    addSubview(iconBg)

    let source = item.subtitle.isEmpty ? (isPeer ? "设备互联" : "Telegram") : item.subtitle
    let subtitleLabel = NSTextField(labelWithString: source)
    subtitleLabel.frame = NSRect(x: textX, y: height - 27, width: textW, height: 18)
    subtitleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
    subtitleLabel.textColor = accent
    subtitleLabel.lineBreakMode = .byTruncatingTail
    addSubview(subtitleLabel)

    let titleLabel = NSTextField(labelWithString: item.title)
    titleLabel.frame = NSRect(x: textX, y: height - 50, width: textW, height: 22)
    titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
    titleLabel.textColor = .labelColor
    titleLabel.lineBreakMode = .byTruncatingTail
    addSubview(titleLabel)

    bodyLabel.frame = NSRect(x: textX, y: 11, width: bodyWidth, height: bodyHeight)
    addSubview(bodyLabel)

    let closeBtn = NSButton(frame: NSRect(x: width - 36, y: height - 35, width: 28, height: 28))
    closeBtn.isBordered = false
    closeBtn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭通知")
    closeBtn.imagePosition = .imageOnly
    closeBtn.contentTintColor = MacNotifStyle.secondary
    closeBtn.target = self
    closeBtn.action = #selector(handleClose)
    closeBtn.toolTip = "关闭通知"
    addSubview(closeBtn)
  }

  override func draw(_ dirtyRect: NSRect) {
    (isHovered ? MacNotifStyle.hover : MacNotifStyle.background).setFill()
    bounds.fill()
    MacNotifStyle.border.setFill()
    NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  @objc private func handleClose() {
    onDismiss(item.key)
  }

  override func mouseDown(with event: NSEvent) {
    downPoint = event.locationInWindow
    super.mouseDown(with: event)
  }

  override func mouseUp(with event: NSEvent) {
    let upPoint = event.locationInWindow
    let dx = abs(upPoint.x - downPoint.x)
    let dy = abs(upPoint.y - downPoint.y)
    if dx < 5 && dy < 5 {
      onTap(item)
      return
    }
    super.mouseUp(with: event)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let old = trackingAreaRef {
      removeTrackingArea(old)
    }
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(area)
    trackingAreaRef = area
  }

  override func mouseEntered(with event: NSEvent) {
    isHovered = true
    needsDisplay = true
  }

  override func mouseExited(with event: NSEvent) {
    isHovered = false
    needsDisplay = true
  }
}

private final class MacSystemNotificationOverlayManager: NSObject, NSWindowDelegate {
  static let shared = MacSystemNotificationOverlayManager()

  private let panelWidth = MacNotifStyle.width
  private let headerHeight = MacNotifStyle.headerHeight
  private let maxVisibleCards = 4

  private var panel: MacFloatingNotifPanel?
  private var containerView: NSView?
  private var items: [MacFloatingNotifItem] = []
  private var autoDismissTimers: [String: Timer] = [:]
  private var isMouseInside = false
  private var hasManualOrigin = false
  private var manualOrigin: NSPoint = .zero

  var onTap: ((MacFloatingNotifItem) -> Void)?

  private func ensurePanel() -> (MacFloatingNotifPanel, NSView) {
    if let existing = panel, let container = containerView {
      return (existing, container)
    }
    let p = MacFloatingNotifPanel(
      contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 120),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    p.level = .floating
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    p.isOpaque = false
    p.backgroundColor = .clear
    p.hasShadow = true
    p.isMovableByWindowBackground = true
    p.hidesOnDeactivate = false
    p.isReleasedWhenClosed = false
    p.delegate = self

    let root = MacHoverTrackingView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 120))
    root.wantsLayer = true
    root.layer?.cornerRadius = 14
    root.layer?.masksToBounds = true
    root.layer?.borderWidth = 1
    root.onHoverChanged = { [weak self] inside in
      self?.isMouseInside = inside
      if inside {
        self?.pauseTimers()
      } else {
        self?.rescheduleTimers()
      }
    }
    p.contentView = root
    self.panel = p
    self.containerView = root
    return (p, root)
  }

  func windowDidMove(_ notification: Notification) {
    guard let p = panel, p.isVisible else { return }
    hasManualOrigin = true
    manualOrigin = p.frame.origin
  }

  func show(item: MacFloatingNotifItem) {
    items.removeAll { $0.key == item.key }
    items.insert(item, at: 0)
    if items.count > maxVisibleCards {
      let dropped = items.removeLast()
      autoDismissTimers[dropped.key]?.invalidate()
      autoDismissTimers.removeValue(forKey: dropped.key)
    }
    rebuildAndPosition()
    scheduleDismiss(for: item.key, delay: 10.0)
  }

  func dismiss(key: String) {
    autoDismissTimers[key]?.invalidate()
    autoDismissTimers.removeValue(forKey: key)
    let before = items.count
    items.removeAll { $0.key == key }
    if items.count == before { return }
    if items.isEmpty {
      panel?.orderOut(nil)
      return
    }
    rebuildAndPosition()
  }

  @objc func dismissAll() {
    for (_, timer) in autoDismissTimers {
      timer.invalidate()
    }
    autoDismissTimers.removeAll()
    items.removeAll()
    panel?.orderOut(nil)
  }

  private func pauseTimers() {
    for (_, timer) in autoDismissTimers {
      timer.invalidate()
    }
    autoDismissTimers.removeAll()
  }

  private func rescheduleTimers() {
    pauseTimers()
    for item in items {
      scheduleDismiss(for: item.key, delay: 6.0)
    }
  }

  private func scheduleDismiss(for key: String, delay: TimeInterval) {
    autoDismissTimers[key]?.invalidate()
    guard !isMouseInside else { return }
    let t = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
      self?.dismiss(key: key)
    }
    autoDismissTimers[key] = t
  }

  private func rebuildAndPosition() {
    guard !items.isEmpty else {
      panel?.orderOut(nil)
      return
    }
    let (p, root) = ensurePanel()
    root.subviews.forEach { $0.removeFromSuperview() }

    let cards = items.map { item in
      MacNotifCardView(
        item: item,
        width: panelWidth,
        onTap: { [weak self] in self?.onTap?($0) },
        onDismiss: { [weak self] in self?.dismiss(key: $0) }
      )
    }
    let totalHeight = cards.reduce(headerHeight) { $0 + $1.frame.height }

    let targetScreen =
      NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
      ?? NSScreen.main
      ?? NSScreen.screens.first
    let vis = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 720)

    var origin: NSPoint
    if hasManualOrigin {
      let clampedX = min(max(manualOrigin.x, vis.minX + 8), vis.maxX - panelWidth - 8)
      let clampedY = min(max(manualOrigin.y, vis.minY + 8), vis.maxY - totalHeight - 8)
      origin = NSPoint(x: clampedX, y: clampedY)
    } else {
      origin = NSPoint(x: vis.maxX - panelWidth - 16, y: vis.maxY - totalHeight - 16)
    }

    p.setFrame(NSRect(x: origin.x, y: origin.y, width: panelWidth, height: totalHeight), display: true)
    root.frame = NSRect(x: 0, y: 0, width: panelWidth, height: totalHeight)

    var y = totalHeight - headerHeight
    let dragLabel = NSTextField(labelWithString: "⠿  系统通知（可拖动）")
    dragLabel.frame = NSRect(x: 14, y: y + 9, width: panelWidth - 114, height: 18)
    dragLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
    dragLabel.textColor = MacNotifStyle.secondary
    root.addSubview(dragLabel)

    let clearButton = NSButton(frame: NSRect(x: panelWidth - 86, y: y + 4, width: 78, height: 28))
    clearButton.isBordered = false
    clearButton.title = items.count > 1 ? "清除全部" : "关闭通知"
    clearButton.font = .systemFont(ofSize: 12.5, weight: .semibold)
    clearButton.contentTintColor = MacNotifStyle.blue
    clearButton.target = self
    clearButton.action = #selector(dismissAll)
    root.addSubview(clearButton)

    for card in cards {
      y -= card.frame.height
      card.frame.origin = NSPoint(x: 0, y: y)
      root.addSubview(card)
    }

    if !p.isVisible {
      p.alphaValue = 0.0
      p.orderFrontRegardless()
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.18
        p.animator().alphaValue = 1.0
      }
    } else {
      p.orderFrontRegardless()
    }
  }
}

private final class MacHoverTrackingView: NSView {
  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    layer?.backgroundColor = MacNotifStyle.header.cgColor
    layer?.borderColor = MacNotifStyle.border.cgColor
  }

  var onHoverChanged: ((Bool) -> Void)?
  private var areaRef: NSTrackingArea?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let old = areaRef {
      removeTrackingArea(old)
    }
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(area)
    areaRef = area
  }

  override func mouseEntered(with event: NSEvent) {
    onHoverChanged?(true)
  }

  override func mouseExited(with event: NSEvent) {
    onHoverChanged?(false)
  }
}
