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
import Speech
import UserNotifications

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

class MainFlutterWindow: NSWindow, NSWindowDelegate, NSDraggingDestination, UNUserNotificationCenterDelegate {
  private let channelName = "com.linsion.m3u8_client/tv_platform"
  private var notificationsChannel: FlutterMethodChannel?
  private var utilsChannel: FlutterMethodChannel?
  private var mediaSessionChannel: FlutterMethodChannel?
  private var dropOverlayView: MacFileDropOverlayView?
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
        self?.presentMacFilePicker(mediaOnly: mediaOnly, result: result)
      case "readClipboardImage":
        self?.readMacClipboardImage(result: result)
      case "captureInteractiveScreenshot":
        self?.captureMacInteractiveScreenshot(result: result)
      case "captureDesktopScreenJpeg":
        let args = call.arguments as? [String: Any]
        let maxWidth = (args?["maxWidth"] as? Int) ?? 1280
        let quality = (args?["quality"] as? Int) ?? 72
        self?.captureMacDesktopScreenJpeg(maxWidth: maxWidth, quality: quality, result: result)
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

  private static func buildFilePayloadItem(for url: URL) -> [String: Any]? {
    let resolved = (url as NSURL).filePathURL ?? url
    guard resolved.isFileURL else { return nil }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), !isDir.boolValue else {
      return nil
    }
    let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path)
    let fileSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
    guard fileSize > 0 else { return nil }
    if fileSize <= 8 * 1024 * 1024, let data = try? Data(contentsOf: resolved), !data.isEmpty {
      return [
        "name": resolved.lastPathComponent,
        "path": resolved.path,
        "size": fileSize,
        "bytes": FlutterStandardTypedData(bytes: data)
      ]
    }
    return [
      "name": resolved.lastPathComponent,
      "path": resolved.path,
      "size": fileSize,
      "bytes": FlutterStandardTypedData(bytes: Data())
    ]
  }

  private static func buildFilePayloadItems(for url: URL, limit: Int = 10) -> [[String: Any]] {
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
    var results: [[String: Any]] = []
    if let children = try? FileManager.default.contentsOfDirectory(
      at: resolved,
      includingPropertiesForKeys: [.isRegularFileKey],
      options: [.skipsHiddenFiles]
    ) {
      for child in children {
        if results.count >= limit { break }
        if let item = buildFilePayloadItem(for: child) {
          results.append(item)
        }
      }
    }
    return results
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
    let pb = sender.draggingPasteboard
    var items: [[String: Any]] = []
    let urls = Self.extractFileURLs(from: pb)
    for url in urls {
      if items.count >= 10 { break }
      let extracted = Self.buildFilePayloadItems(for: url, limit: 10 - items.count)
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

  private func presentMacFilePicker(mediaOnly: Bool, result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      let panel = NSOpenPanel()
      panel.canChooseFiles = true
      panel.canChooseDirectories = false
      panel.allowsMultipleSelection = true
      panel.title = mediaOnly ? "选择图片或视频发送" : "选择要发送的文件"
      if mediaOnly {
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
        var items: [[String: Any]] = []
        for url in panel.urls.prefix(10) {
          if let item = Self.buildFilePayloadItem(for: url) {
            items.append(item)
          }
        }
        result(items)
      }
    }
  }

  private func readMacClipboardImage(result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      let pb = NSPasteboard.general
      if let urls = pb.readObjects(forClasses: [NSURL.self], options: nil) as? [ URL ] {
        for url in urls where url.isFileURL {
          if let item = Self.buildFilePayloadItem(for: url) {
            result(item)
            return
          }
        }
      }
      if let image = NSImage(pasteboard: pb),
         let tiff = image.tiffRepresentation,
         let bitmap = NSBitmapImageRep(data: tiff),
         let pngData = bitmap.representation(using: .png, properties: [:]) {
        let ts = Int(Date().timeIntervalSince1970)
        result([
          "name": "粘贴图片-\(ts).png",
          "bytes": FlutterStandardTypedData(bytes: pngData)
        ])
        return
      }
      result(nil)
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

  private func captureMacDesktopScreenJpeg(maxWidth: Int, quality: Int, result: @escaping FlutterResult) {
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
      let mainDisplayId = CGMainDisplayID()
      let displayBounds = CGDisplayBounds(mainDisplayId)
      let mousePt = CGEvent(source: nil)?.location ?? CGPoint(x: displayBounds.midX, y: displayBounds.midY)
      let normX = max(0.0, min(1.0, (mousePt.x - displayBounds.origin.x) / max(1.0, displayBounds.width)))
      let normY = max(0.0, min(1.0, (mousePt.y - displayBounds.origin.y) / max(1.0, displayBounds.height)))

      var cgImage = CGDisplayCreateImage(mainDisplayId)
      if cgImage == nil {
        let tmpPath = NSTemporaryDirectory() + "lg_desk_\(ProcessInfo.processInfo.processIdentifier).jpg"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-C", "-t", "jpg", tmpPath]
        try? proc.run()
        proc.waitUntilExit()
        if let nsImg = NSImage(contentsOfFile: tmpPath),
           let tiff = nsImg.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff) {
          cgImage = rep.cgImage
        }
        try? FileManager.default.removeItem(atPath: tmpPath)
      }
      guard let validCgImage = cgImage else {
        DispatchQueue.main.async { result(nil) }
        return
      }
      let srcW = CGFloat(validCgImage.width)
      let srcH = CGFloat(validCgImage.height)
      guard srcW > 0, srcH > 0 else {
        DispatchQueue.main.async { result(nil) }
        return
      }
      let targetMaxW = CGFloat(max(360, min(2560, maxWidth)))
      let scale = min(1.0, targetMaxW / srcW)
      let dstW = max(1, Int(srcW * scale))
      let dstH = max(1, Int(srcH * scale))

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

      // Use high-clarity Lanczos/Bicubic interpolation on HQ keyframes / Ultra-HD preset for razor-sharp text
      ctx.interpolationQuality = quality >= 84 ? .high : .medium
      ctx.draw(validCgImage, in: CGRect(x: 0, y: 0, width: CGFloat(dstW), height: CGFloat(dstH)))

      // Subtle remote OS cursor position dot
      let cx = CGFloat(normX) * CGFloat(dstW)
      let cy = (1.0 - CGFloat(normY)) * CGFloat(dstH)
      ctx.saveGState()
      ctx.setFillColor(NSColor.systemCyan.withAlphaComponent(0.85).cgColor)
      ctx.setStrokeColor(NSColor.white.cgColor)
      ctx.setLineWidth(1.8)
      let cursorRect = CGRect(x: cx - 5, y: cy - 5, width: 10, height: 10)
      ctx.fillEllipse(in: cursorRect)
      ctx.strokeEllipse(in: cursorRect)
      ctx.restoreGState()

      guard let scaledCg = ctx.makeImage() else {
        DispatchQueue.main.async { result(nil) }
        return
      }
      let compFactor = max(0.25, min(0.95, Double(quality) / 100.0))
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

    let mainDisplay = CGMainDisplayID()
    let bounds = CGDisplayBounds(mainDisplay)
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
      let title = (args["title"] as? String) ?? "Telegram 新消息"
      let subtitle = (args["subtitle"] as? String) ?? ""
      let body = (args["body"] as? String) ?? ""
      let accountId = (args["accountId"] as? String) ?? "default"
      let peer = (args["peer"] as? String) ?? ""
      let messageId = (args["messageId"] as? Int) ?? 0
      let playSound = (args["playSound"] as? Bool) ?? true

      let content = UNMutableNotificationContent()
      content.title = title
      if !subtitle.isEmpty {
        content.subtitle = subtitle
      }
      content.body = body
      if playSound {
        content.sound = .default
      }
      content.threadIdentifier = "telegram:\(accountId):\(peer)"
      content.userInfo = [
        "key": key,
        "accountId": accountId,
        "peer": peer,
        "messageId": messageId
      ]

      let identifier = "tg:\(key)"
      let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
      center.add(request) { error in
        DispatchQueue.main.async {
          result(error == nil)
        }
      }
    case "dismissNotification":
      if let args = call.arguments as? [String: Any],
         let key = args["key"] as? String {
        let id = "tg:\(key)"
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
      }
      result(true)
    case "dismissAllNotifications":
      center.removeAllDeliveredNotifications()
      center.removeAllPendingNotificationRequests()
      DispatchQueue.main.async {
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

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let info = response.notification.request.content.userInfo
    let payload: [String: Any] = [
      "key": (info["key"] as? String) ?? "",
      "accountId": (info["accountId"] as? String) ?? "default",
      "peer": (info["peer"] as? String) ?? "",
      "messageId": (info["messageId"] as? Int) ?? 0
    ]
    DispatchQueue.main.async { [weak self] in
      NSApp.activate(ignoringOtherApps: true)
      self?.makeKeyAndOrderFront(nil)
      self?.notificationsChannel?.invokeMethod("onNotificationTapped", arguments: payload)
    }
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
