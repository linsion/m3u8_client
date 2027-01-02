import AVFoundation
import AVKit
#if canImport(CallKit) && !os(tvOS)
import CallKit
#endif
import CoreImage
import Darwin
import Flutter
import GameController
import MediaPlayer
#if canImport(PhotosUI) && !os(tvOS)
import PhotosUI
#endif
import UIKit
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
  private let channelName = "com.linsion.m3u8_client/tv_platform"
  private let qrChannelName = "com.linsion.m3u8_client/qr_scanner"
  private let mediaSessionChannelName = "com.linsion.m3u8_client/media_session"
  private let myDouyinLocalChannelName = "com.linsion.m3u8_client/mydouyin_local"
  private var myDouyinLocalPort: Int = 18081
  private var notificationsChannel: FlutterMethodChannel?
  private var mediaSessionChannel: FlutterMethodChannel?
  private var utilsChannel: FlutterMethodChannel?
  private var pendingQrResult: FlutterResult?
  private var pendingPickFilesResult: FlutterResult?
  private var activeDocController: AnyObject?
  private var remoteCommandsConfigured = false
  private var cachedNowPlayingArtwork: MPMediaItemArtwork?
  private var cachedNowPlayingTrackTitle: String = ""
  private var activeCallUUID: UUID?
  private var activeCallPeer: String = ""
  private var activeCallAccountId: String = "default"
#if canImport(CallKit) && !os(tvOS)
  private var callKitProvider: CXProvider?
  private lazy var callKitController = CXCallController()
#endif

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)

    // Configure AVAudioSession for AirPlay 2 & Apple TV playback and disable idle timer
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default, options: [.allowAirPlay])
      try session.setActive(true)
    } catch {}
    application.isIdleTimerDisabled = true

    if let controller = window?.rootViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: channelName,
        binaryMessenger: controller.binaryMessenger
      )
      channel.setMethodCallHandler { [weak self] call, result in
        switch call.method {
        case "getPlatformTvInfo":
          let isTvIdiom = UIDevice.current.userInterfaceIdiom == .tv
          let hasRemoteOrGamepad = !GCController.controllers().isEmpty
          result([
            "isTv": isTvIdiom,
            "hasController": hasRemoteOrGamepad,
            "platform": isTvIdiom ? "apple_tv" : "ios",
            "supportsAirPlay": true
          ])
        case "showAirPlayPicker":
          self?.presentAirPlayRoutePicker(from: controller)
          result(true)
        case "getBatteryInfo":
          #if os(iOS)
          UIDevice.current.isBatteryMonitoringEnabled = true
          let rawLevel = UIDevice.current.batteryLevel
          let level = rawLevel >= 0 ? Int((rawLevel * 100).rounded()) : -1
          let state = UIDevice.current.batteryState
          let charging = state == .charging || state == .full
          result(["level": level, "charging": charging])
          #else
          result(["level": -1, "charging": false])
          #endif
        default:
          result(FlutterMethodNotImplemented)
        }
      }

      let notifChannel = FlutterMethodChannel(
        name: "com.linsion.m3u8_client/notifications",
        binaryMessenger: controller.binaryMessenger
      )
      self.notificationsChannel = notifChannel
      UNUserNotificationCenter.current().delegate = self
      notifChannel.setMethodCallHandler { [weak self] call, result in
        self?.handleNotificationMethodCall(call: call, result: result)
      }

      let qrChannel = FlutterMethodChannel(
        name: qrChannelName,
        binaryMessenger: controller.binaryMessenger
      )
      qrChannel.setMethodCallHandler { [weak self] call, result in
        switch call.method {
        case "scanCamera":
          self?.startIosCameraQrScan(from: controller, result: result)
        case "scanGallery":
          self?.startIosGalleryQrScan(from: controller, result: result)
        case "generateQrPng":
          let args = call.arguments as? [String: Any]
          let content = (args?["content"] as? String) ?? ""
          let size = CGFloat((args?["size"] as? Int) ?? 360)
          if let pngData = Self.generateQrPngData(content: content, size: size) {
            result(FlutterStandardTypedData(bytes: pngData))
          } else {
            result(nil)
          }
        default:
          result(FlutterMethodNotImplemented)
        }
      }

      let mediaChannel = FlutterMethodChannel(
        name: mediaSessionChannelName,
        binaryMessenger: controller.binaryMessenger
      )
      self.mediaSessionChannel = mediaChannel
      mediaChannel.setMethodCallHandler { [weak self] call, result in
        self?.handleMediaSessionMethodCall(call: call, result: result)
      }
      configureLockScreenRemoteCommands()

      let myDouyinChannel = FlutterMethodChannel(
        name: myDouyinLocalChannelName,
        binaryMessenger: controller.binaryMessenger
      )
      myDouyinChannel.setMethodCallHandler { [weak self] call, result in
        self?.handleMyDouyinLocalMethodCall(call: call, result: result)
      }

      let utilsChannel = FlutterMethodChannel(
        name: "com.linsion.m3u8_client/native_utils",
        binaryMessenger: controller.binaryMessenger
      )
      self.utilsChannel = utilsChannel
      configureIosCallKitIfAvailable()
      utilsChannel.setMethodCallHandler { [weak self] call, result in
        let args = (call.arguments as? [String: Any]) ?? [:]
        switch call.method {
        case "reportIncomingSystemCall":
          self?.reportIosIncomingCallKit(args: args, result: result)
        case "startOutgoingSystemCall":
          self?.startIosOutgoingCallKit(args: args, result: result)
        case "endSystemCall":
          self?.endIosCallKit(result: result)
        case "pickFiles":
          let mediaOnly = (args["mediaOnly"] as? Bool) ?? false
          let allowMultiple = (args["allowMultiple"] as? Bool) ?? true
          self?.startIosPickFiles(
            from: controller,
            mediaOnly: mediaOnly,
            allowMultiple: allowMultiple,
            result: result
          )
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
          let path = (args["path"] as? String) ?? ""
          let showChooser = (args["showChooser"] as? Bool) ?? false
          self?.openIosLocalFile(
            from: controller,
            path: path,
            showChooser: showChooser,
            result: result
          )
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func presentAirPlayRoutePicker(from viewController: UIViewController) {
    DispatchQueue.main.async {
      let routePicker = AVRoutePickerView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
      routePicker.isHidden = true
      if #available(iOS 13.0, *) {
        routePicker.prioritizesVideoDevices = true
      }
      viewController.view.addSubview(routePicker)
      for subview in routePicker.subviews {
        if let button = subview as? UIButton {
          button.sendActions(for: .touchUpInside)
          break
        }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
        routePicker.removeFromSuperview()
      }
    }
  }

  private func configureIosCallKitIfAvailable() {
#if canImport(CallKit) && !os(tvOS)
    guard callKitProvider == nil else { return }
    let config = CXProviderConfiguration(localizedName: "流光 Telegram 语音")
    config.supportsVideo = false
    config.maximumCallsPerCallGroup = 1
    config.supportedHandleTypes = [.generic]
    let provider = CXProvider(configuration: config)
    provider.setDelegate(self, queue: nil)
    self.callKitProvider = provider
#endif
  }

  private func reportIosIncomingCallKit(args: [String: Any], result: @escaping FlutterResult) {
    let callerName = (args["callerName"] as? String) ?? "Telegram 来电"
    let peer = (args["peer"] as? String) ?? ""
    let accountId = (args["accountId"] as? String) ?? "default"
    self.activeCallPeer = peer
    self.activeCallAccountId = accountId
    let uuid = UUID()
    self.activeCallUUID = uuid
#if canImport(CallKit) && !os(tvOS)
    configureIosCallKitIfAvailable()
    let update = CXCallUpdate()
    update.remoteHandle = CXHandle(type: .generic, value: peer.isEmpty ? callerName : peer)
    update.localizedCallerName = callerName
    update.hasVideo = false
    callKitProvider?.reportNewIncomingCall(with: uuid, update: update) { error in
      DispatchQueue.main.async {
        result(["ok": error == nil, "callId": uuid.uuidString, "callKit": true])
      }
    }
#else
    result(["ok": true, "callId": uuid.uuidString, "callKit": false])
#endif
  }

  private func startIosOutgoingCallKit(args: [String: Any], result: @escaping FlutterResult) {
    let calleeName = (args["callerName"] as? String) ?? "Telegram 语音通话"
    let peer = (args["peer"] as? String) ?? ""
    let accountId = (args["accountId"] as? String) ?? "default"
    self.activeCallPeer = peer
    self.activeCallAccountId = accountId
    let uuid = UUID()
    self.activeCallUUID = uuid
#if canImport(CallKit) && !os(tvOS)
    configureIosCallKitIfAvailable()
    let handle = CXHandle(type: .generic, value: peer.isEmpty ? calleeName : peer)
    let startAction = CXStartCallAction(call: uuid, handle: handle)
    startAction.contactIdentifier = calleeName
    let transaction = CXTransaction(action: startAction)
    callKitController.request(transaction) { error in
      DispatchQueue.main.async {
        result(["ok": error == nil, "callId": uuid.uuidString, "callKit": true])
      }
    }
#else
    result(["ok": true, "callId": uuid.uuidString, "callKit": false])
#endif
  }

  private func endIosCallKit(result: @escaping FlutterResult) {
#if canImport(CallKit) && !os(tvOS)
    if let uuid = activeCallUUID {
      let endAction = CXEndCallAction(call: uuid)
      let transaction = CXTransaction(action: endAction)
      callKitController.request(transaction) { _ in }
    }
#endif
    activeCallUUID = nil
    result(true)
  }

  private static func generateQrPngData(content: String, size: CGFloat) -> Data? {
    guard !content.isEmpty,
          let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(content.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let ciImg = filter.outputImage else { return nil }
    let scale = max(1.0, size / max(1.0, ciImg.extent.width))
    let transformed = ciImg.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let ctx = CIContext()
    guard let cgImg = ctx.createCGImage(transformed, from: transformed.extent) else { return nil }
    return UIImage(cgImage: cgImg).pngData()
  }

  private func configureLockScreenRemoteCommands() {
    guard !remoteCommandsConfigured else { return }
    remoteCommandsConfigured = true
    DispatchQueue.main.async {
      UIApplication.shared.beginReceivingRemoteControlEvents()
    }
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
      let posMs = Int(posEvent.positionTime * 1000.0)
      self?.sendMediaCommandToFlutter(action: "seek", positionMs: posMs)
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
      do {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.allowAirPlay])
        try session.setActive(true)
      } catch {}

      let title = (args["title"] as? String) ?? "流光云端音乐"
      let artist = (args["artist"] as? String) ?? "流光播放器"
      let album = (args["album"] as? String) ?? ""
      let isPlaying = (args["isPlaying"] as? Bool) ?? false
      let positionMs = (args["positionMs"] as? NSNumber)?.doubleValue ?? 0.0
      let durationMs = (args["durationMs"] as? NSNumber)?.doubleValue ?? 0.0
      let speed = (args["speed"] as? NSNumber)?.doubleValue ?? 1.0
      let queueIndex = (args["queueIndex"] as? NSNumber)?.intValue ?? 0
      let queueCount = (args["queueCount"] as? NSNumber)?.intValue ?? 1

      if title != cachedNowPlayingTrackTitle {
        cachedNowPlayingTrackTitle = title
        cachedNowPlayingArtwork = nil
      }

      if let typedBytes = args["coverBytes"] as? FlutterStandardTypedData,
         let img = UIImage(data: typedBytes.data) {
        cachedNowPlayingArtwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
      } else if cachedNowPlayingArtwork == nil {
        let placeholder = Self.generateVinylCoverArtwork(title: title, artist: artist, album: album)
        cachedNowPlayingArtwork = MPMediaItemArtwork(boundsSize: placeholder.size) { _ in placeholder }
      }

      var nowPlayingInfo: [String: Any] = [
        MPMediaItemPropertyTitle: title,
        MPMediaItemPropertyArtist: artist,
        MPMediaItemPropertyAlbumTitle: album,
        MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0.0, positionMs / 1000.0),
        MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? speed : 0.0,
        MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        MPNowPlayingInfoPropertyPlaybackQueueIndex: max(0, queueIndex),
        MPNowPlayingInfoPropertyPlaybackQueueCount: max(1, queueCount),
      ]
      if durationMs > 0 {
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = durationMs / 1000.0
      }
      if let artwork = cachedNowPlayingArtwork {
        nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork
      }
      MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
      result(true)

    case "clearMediaSession":
      cachedNowPlayingTrackTitle = ""
      cachedNowPlayingArtwork = nil
      MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
      result(true)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static func generateVinylCoverArtwork(title: String, artist: String, album: String) -> UIImage {
    let size = CGSize(width: 600, height: 600)
    let renderer = UIGraphicsImageRenderer(size: size)
    return renderer.image { ctx in
      let cg = ctx.cgContext
      let hash = abs((title + artist).hashValue)
      let palettes: [(UIColor, UIColor)] = [
        (UIColor(red: 0.08, green: 0.35, blue: 0.68, alpha: 1), UIColor(red: 0.04, green: 0.12, blue: 0.28, alpha: 1)),
        (UIColor(red: 0.42, green: 0.16, blue: 0.66, alpha: 1), UIColor(red: 0.14, green: 0.06, blue: 0.26, alpha: 1)),
        (UIColor(red: 0.07, green: 0.52, blue: 0.48, alpha: 1), UIColor(red: 0.04, green: 0.18, blue: 0.20, alpha: 1)),
        (UIColor(red: 0.68, green: 0.22, blue: 0.32, alpha: 1), UIColor(red: 0.22, green: 0.07, blue: 0.14, alpha: 1)),
        (UIColor(red: 0.72, green: 0.42, blue: 0.10, alpha: 1), UIColor(red: 0.22, green: 0.13, blue: 0.05, alpha: 1)),
      ]
      let pair = palettes[hash % palettes.count]
      if let grad = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [pair.0.cgColor, pair.1.cgColor] as CFArray,
        locations: [0.0, 1.0]
      ) {
        cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 600, y: 600), options: [])
      }

      // Vinyl disc
      let center = CGPoint(x: 300, y: 245)
      let outerRect = CGRect(x: center.x - 165, y: center.y - 165, width: 330, height: 330)
      cg.setFillColor(UIColor(white: 0.08, alpha: 0.92).cgColor)
      cg.fillEllipse(in: outerRect)
      cg.setStrokeColor(UIColor(white: 1.0, alpha: 0.16).cgColor)
      cg.setLineWidth(3)
      cg.strokeEllipse(in: outerRect)

      for r: CGFloat in [135, 110, 85] {
        let groove = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        cg.setStrokeColor(UIColor(white: 1.0, alpha: 0.07).cgColor)
        cg.setLineWidth(1.5)
        cg.strokeEllipse(in: groove)
      }

      let labelRect = CGRect(x: center.x - 58, y: center.y - 58, width: 116, height: 116)
      cg.setFillColor(pair.0.cgColor)
      cg.fillEllipse(in: labelRect)

      let holeRect = CGRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20)
      cg.setFillColor(UIColor(white: 0.06, alpha: 1.0).cgColor)
      cg.fillEllipse(in: holeRect)

      // Song title & artist text at bottom of cover
      let pStyle = NSMutableParagraphStyle()
      pStyle.alignment = .center
      pStyle.lineBreakMode = .byTruncatingTail

      let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: UIFont.systemFont(ofSize: 34, weight: .heavy),
        .foregroundColor: UIColor.white,
        .paragraphStyle: pStyle
      ]
      (title as NSString).draw(in: CGRect(x: 36, y: 445, width: 528, height: 48), withAttributes: titleAttrs)

      let subText = artist.isEmpty ? album : "\(artist) · \(album)"
      let subAttrs: [NSAttributedString.Key: Any] = [
        .font: UIFont.systemFont(ofSize: 22, weight: .semibold),
        .foregroundColor: UIColor(white: 0.85, alpha: 1.0),
        .paragraphStyle: pStyle
      ]
      (subText as NSString).draw(in: CGRect(x: 40, y: 502, width: 520, height: 34), withAttributes: subAttrs)
    }
  }

  private func handleNotificationMethodCall(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let center = UNUserNotificationCenter.current()
    switch call.method {
    case "requestPermission":
      #if os(tvOS)
      let opts: UNAuthorizationOptions = [.badge]
      #else
      let opts: UNAuthorizationOptions = [.alert, .badge, .sound]
      #endif
      center.requestAuthorization(options: opts) { granted, _ in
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

      let content = UNMutableNotificationContent()
      #if !os(tvOS)
      content.title = title
      if !subtitle.isEmpty {
        content.subtitle = subtitle
      }
      content.body = body
      if playSound {
        content.sound = .default
      }
      content.threadIdentifier = "\(category):\(accountId):\(peer)"
      #endif
      content.userInfo = [
        "key": key,
        "category": category,
        "accountId": accountId,
        "peer": peer,
        "messageId": messageId
      ]

      let identifier = "\(category):\(key)"
      let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
      center.add(request) { error in
        DispatchQueue.main.async {
          result(error == nil)
        }
      }
    case "dismissNotification":
      if let args = call.arguments as? [String: Any],
         let key = args["key"] as? String {
        let ids = ["tg:\(key)", "telegram:\(key)", "peer:\(key)", "system:\(key)"]
        #if !os(tvOS)
        center.removeDeliveredNotifications(withIdentifiers: ids)
        #endif
        center.removePendingNotificationRequests(withIdentifiers: ids)
      }
      result(true)
    case "dismissAllNotifications":
      #if !os(tvOS)
      center.removeAllDeliveredNotifications()
      #endif
      center.removeAllPendingNotificationRequests()
      DispatchQueue.main.async {
        UIApplication.shared.applicationIconBadgeNumber = 0
        result(true)
      }
    case "setBadgeCount":
      let count = (call.arguments as? [String: Any])?["count"] as? Int ?? 0
      DispatchQueue.main.async {
        UIApplication.shared.applicationIconBadgeNumber = max(0, count)
        result(true)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    #if os(tvOS)
    completionHandler([.badge])
    #else
    if #available(iOS 14.0, *) {
      completionHandler([.banner, .list, .sound])
    } else {
      completionHandler([.alert, .sound])
    }
    #endif
  }

  override func userNotificationCenter(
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
    DispatchQueue.main.async { [weak self] in
      self?.notificationsChannel?.invokeMethod("onNotificationTapped", arguments: payload)
    }
    completionHandler()
  }

  private func finishQrScan(_ text: String?) {
    let cb = pendingQrResult
    pendingQrResult = nil
    cb?(text)
  }

  private func startIosCameraQrScan(from presenter: UIViewController, result: @escaping FlutterResult) {
    #if os(tvOS)
    result(nil)
    #else
    pendingQrResult = result
    let vc = IosQrCameraScannerViewController(
      onCodeScanned: { [weak self] code in
        self?.finishQrScan(code)
      },
      onPickGallery: { [weak self] in
        guard let self = self else { return }
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        picker.delegate = self
        presenter.present(picker, animated: true)
      }
    )
    vc.modalPresentationStyle = .fullScreen
    presenter.present(vc, animated: true)
    #endif
  }

  private func startIosGalleryQrScan(from presenter: UIViewController, result: @escaping FlutterResult) {
    #if os(tvOS)
    result(nil)
    #else
    pendingQrResult = result
    let picker = UIImagePickerController()
    picker.sourceType = .photoLibrary
    picker.delegate = self
    presenter.present(picker, animated: true)
    #endif
  }

  #if !os(tvOS)
  func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any]) {
    picker.dismiss(animated: true)
    guard let image = info[.originalImage] as? UIImage,
          let ciImage = CIImage(image: image) else {
      finishQrScan("")
      return
    }
    let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
    let features = detector?.features(in: ciImage) ?? []
    for feature in features {
      if let qr = feature as? CIQRCodeFeature, let msg = qr.messageString, !msg.isEmpty {
        finishQrScan(msg.trimmingCharacters(in: .whitespacesAndNewlines))
        return
      }
    }
    finishQrScan("")
  }

  func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
    picker.dismiss(animated: true)
    finishQrScan(nil)
  }
  #endif

  private func finishIosPickFiles(_ items: [[String: Any]]?) {
    let cb = pendingPickFilesResult
    pendingPickFilesResult = nil
    DispatchQueue.main.async {
      cb?(items)
    }
  }

  private func startIosPickFiles(
    from presenter: UIViewController,
    mediaOnly: Bool,
    allowMultiple: Bool,
    result: @escaping FlutterResult
  ) {
    #if os(tvOS)
    result(nil)
    #else
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(nil)
        return
      }
      self.pendingPickFilesResult = result
      var topVC: UIViewController = presenter
      while let presented = topVC.presentedViewController {
        topVC = presented
      }

      if mediaOnly {
        if #available(iOS 14.0, *) {
          var config = PHPickerConfiguration(photoLibrary: .shared())
          config.filter = .any(of: [.videos, .images])
          config.selectionLimit = allowMultiple ? 0 : 1
          let picker = PHPickerViewController(configuration: config)
          picker.delegate = self
          topVC.present(picker, animated: true)
          return
        }
      }

      let docPicker: UIDocumentPickerViewController
      if #available(iOS 14.0, *) {
        let types: [UTType] = mediaOnly ? [.movie, .video, .image, .audio] : [.item]
        docPicker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
      } else {
        let types = mediaOnly ? ["public.movie", "public.image", "public.audio"] : ["public.item"]
        docPicker = UIDocumentPickerViewController(documentTypes: types, in: .import)
      }
      docPicker.allowsMultipleSelection = allowMultiple
      docPicker.delegate = self
      topVC.present(docPicker, animated: true)
    }
    #endif
  }
}

#if !os(tvOS)
extension AppDelegate: UIDocumentPickerDelegate {
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      var out: [[String: Any]] = []
      let fm = FileManager.default
      let tmpDir = fm.temporaryDirectory
      for url in urls {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
          if accessed {
            url.stopAccessingSecurityScopedResource()
          }
        }
        let rawName = url.lastPathComponent.isEmpty ? "传输文件_\(Int(Date().timeIntervalSince1970))" : url.lastPathComponent
        let safeName = rawName.replacingOccurrences(of: "/", with: "_")
        let dest = tmpDir.appendingPathComponent("peer_\(UUID().uuidString.prefix(8))_\(safeName)")
        do {
          if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
          }
          try fm.copyItem(at: url, to: dest)
          let attrs = try fm.attributesOfItem(atPath: dest.path)
          let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
          out.append([
            "name": rawName,
            "path": dest.path,
            "size": size
          ])
        } catch {
          if fm.fileExists(atPath: url.path) {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            out.append([
              "name": rawName,
              "path": url.path,
              "size": size
            ])
          }
        }
      }
      self?.finishIosPickFiles(out)
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finishIosPickFiles([])
  }
}

@available(iOS 14.0, *)
extension AppDelegate: PHPickerViewControllerDelegate {
  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    if results.isEmpty {
      finishIosPickFiles([])
      return
    }
    let group = DispatchGroup()
    let lock = NSLock()
    var out: [[String: Any]] = []
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory

    for item in results {
      let provider = item.itemProvider
      let typeId: String
      if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
        typeId = UTType.movie.identifier
      } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
        typeId = UTType.image.identifier
      } else if let firstType = provider.registeredTypeIdentifiers.first {
        typeId = firstType
      } else {
        continue
      }
      group.enter()
      provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
        defer { group.leave() }
        guard let srcUrl = url else { return }
        let ext = srcUrl.pathExtension
        let suggested = provider.suggestedName ?? ""
        var fileName = suggested.isEmpty ? srcUrl.lastPathComponent : (ext.isEmpty || suggested.lowercased().hasSuffix(".\(ext.lowercased())") ? suggested : "\(suggested).\(ext)")
        if fileName.isEmpty {
          fileName = "媒体_\(Int(Date().timeIntervalSince1970)).\(ext.isEmpty ? "bin" : ext)"
        }
        let safeName = fileName.replacingOccurrences(of: "/", with: "_")
        let dest = tmpDir.appendingPathComponent("peer_media_\(UUID().uuidString.prefix(8))_\(safeName)")
        do {
          if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
          }
          try fm.copyItem(at: srcUrl, to: dest)
          let attrs = try fm.attributesOfItem(atPath: dest.path)
          let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
          lock.lock()
          out.append([
            "name": fileName,
            "path": dest.path,
            "size": size
          ])
          lock.unlock()
        } catch {}
      }
    }

    group.notify(queue: .main) { [weak self] in
      self?.finishIosPickFiles(out)
    }
  }
}

extension AppDelegate: UIDocumentInteractionControllerDelegate {
  func documentInteractionControllerViewControllerForPreview(_ controller: UIDocumentInteractionController) -> UIViewController {
    var topVC: UIViewController = window?.rootViewController ?? UIViewController()
    while let presented = topVC.presentedViewController {
      topVC = presented
    }
    return topVC
  }
}
#endif

extension AppDelegate {
  fileprivate func openIosLocalFile(
    from presenter: UIViewController,
    path: String,
    showChooser: Bool,
    result: @escaping FlutterResult
  ) {
    let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanPath.isEmpty, FileManager.default.fileExists(atPath: cleanPath) else {
      result(false)
      return
    }
    #if os(tvOS)
    result(false)
    #else
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(false)
        return
      }
      var topVC: UIViewController = presenter
      while let presented = topVC.presentedViewController {
        topVC = presented
      }
      let fileURL = URL(fileURLWithPath: cleanPath)
      let docController = UIDocumentInteractionController(url: fileURL)
      docController.delegate = self
      self.activeDocController = docController

      if !showChooser {
        if docController.presentPreview(animated: true) {
          result(true)
          return
        }
      }

      let anchorRect = CGRect(
        x: topVC.view.bounds.midX - 1,
        y: topVC.view.bounds.midY - 1,
        width: 2,
        height: 2
      )
      if docController.presentOptionsMenu(from: anchorRect, in: topVC.view, animated: true) {
        result(true)
        return
      }

      let activityVC = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
      if let popover = activityVC.popoverPresentationController {
        popover.sourceView = topVC.view
        popover.sourceRect = anchorRect
      }
      topVC.present(activityVC, animated: true)
      result(true)
    }
    #endif
  }
}

#if !os(tvOS)
class IosQrCameraScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  private let session = AVCaptureSession()
  private var previewLayer: AVCaptureVideoPreviewLayer?
  private let onCodeScanned: (String?) -> Void
  private let onPickGallery: () -> Void
  private var didFinish = false

  init(onCodeScanned: @escaping (String?) -> Void, onPickGallery: @escaping () -> Void) {
    self.onCodeScanned = onCodeScanned
    self.onPickGallery = onPickGallery
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black

    guard let videoDevice = AVCaptureDevice.default(for: .video),
          let videoInput = try? AVCaptureDeviceInput(device: videoDevice),
          session.canAddInput(videoInput) else {
      setupOverlayUI()
      return
    }
    session.addInput(videoInput)

    let metadataOutput = AVCaptureMetadataOutput()
    if session.canAddOutput(metadataOutput) {
      session.addOutput(metadataOutput)
      metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
      if metadataOutput.availableMetadataObjectTypes.contains(.qr) {
        metadataOutput.metadataObjectTypes = [.qr]
      }
    }

    let preview = AVCaptureVideoPreviewLayer(session: session)
    preview.frame = view.layer.bounds
    preview.videoGravity = .resizeAspectFill
    view.layer.addSublayer(preview)
    previewLayer = preview

    setupOverlayUI()
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      self?.session.startRunning()
    }
  }

  private func setupOverlayUI() {
    let titleLabel = UILabel()
    titleLabel.text = "扫描代理订阅 / 节点二维码"
    titleLabel.textColor = .white
    titleLabel.font = UIFont.boldSystemFont(ofSize: 17)
    titleLabel.textAlignment = .center
    titleLabel.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(titleLabel)

    let boxView = UIView()
    boxView.layer.borderColor = UIColor.systemTeal.cgColor
    boxView.layer.borderWidth = 2.5
    boxView.layer.cornerRadius = 16
    boxView.backgroundColor = UIColor.systemTeal.withAlphaComponent(0.08)
    boxView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(boxView)

    let galleryBtn = UIButton(type: .system)
    galleryBtn.setTitle("从相册识别", for: .normal)
    galleryBtn.setTitleColor(.white, for: .normal)
    galleryBtn.backgroundColor = UIColor.systemBlue
    galleryBtn.layer.cornerRadius = 20
    galleryBtn.contentEdgeInsets = UIEdgeInsets(top: 10, left: 22, bottom: 10, right: 22)
    galleryBtn.addTarget(self, action: #selector(handleGalleryTap), for: .touchUpInside)
    galleryBtn.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(galleryBtn)

    let cancelBtn = UIButton(type: .system)
    cancelBtn.setTitle("取消关闭", for: .normal)
    cancelBtn.setTitleColor(.white, for: .normal)
    cancelBtn.backgroundColor = UIColor.darkGray
    cancelBtn.layer.cornerRadius = 20
    cancelBtn.contentEdgeInsets = UIEdgeInsets(top: 10, left: 22, bottom: 10, right: 22)
    cancelBtn.addTarget(self, action: #selector(handleCancelTap), for: .touchUpInside)
    cancelBtn.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(cancelBtn)

    NSLayoutConstraint.activate([
      titleLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
      titleLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      boxView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      boxView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      boxView.widthAnchor.constraint(equalToConstant: 250),
      boxView.heightAnchor.constraint(equalToConstant: 250),
      galleryBtn.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -32),
      galleryBtn.trailingAnchor.constraint(equalTo: view.centerXAnchor, constant: -10),
      cancelBtn.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -32),
      cancelBtn.leadingAnchor.constraint(equalTo: view.centerXAnchor, constant: 10),
    ])
  }

  @objc private func handleGalleryTap() {
    guard !didFinish else { return }
    didFinish = true
    session.stopRunning()
    dismiss(animated: true) { [weak self] in
      self?.onPickGallery()
    }
  }

  @objc private func handleCancelTap() {
    guard !didFinish else { return }
    didFinish = true
    session.stopRunning()
    dismiss(animated: true) { [weak self] in
      self?.onCodeScanned(nil)
    }
  }

  func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
    guard !didFinish,
          let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
          let text = obj.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
          !text.isEmpty else { return }
    didFinish = true
    session.stopRunning()
    dismiss(animated: true) { [weak self] in
      self?.onCodeScanned(text)
    }
  }
}
#endif

#if canImport(CallKit) && !os(tvOS)
extension AppDelegate: CXProviderDelegate {
  func providerDidReset(_ provider: CXProvider) {
    activeCallUUID = nil
  }

  func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    action.fulfill()
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.utilsChannel?.invokeMethod("onSystemCallAction", arguments: [
        "action": "accepted",
        "peer": self.activeCallPeer,
        "accountId": self.activeCallAccountId
      ])
    }
  }

  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    action.fulfill()
    activeCallUUID = nil
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.utilsChannel?.invokeMethod("onSystemCallAction", arguments: [
        "action": "ended",
        "peer": self.activeCallPeer,
        "accountId": self.activeCallAccountId
      ])
    }
  }
}
#endif

// MARK: - In-process MyDouyin local HTTP engine (optional libmydouyinweb.a c-archive via dlsym)
extension AppDelegate {
  private typealias MyDouyinStartFn = @convention(c) (
    UnsafePointer<CChar>?,
    UnsafePointer<CChar>?,
    UnsafePointer<CChar>?,
    UnsafePointer<CChar>?
  ) -> UnsafeMutablePointer<CChar>?
  private typealias MyDouyinStopFn = @convention(c) () -> Void
  private typealias MyDouyinIsRunningFn = @convention(c) () -> Int32
  private typealias MyDouyinFreeFn = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void

  private func myDouyinStartSymbol() -> MyDouyinStartFn? {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "MyDouyinStartLocal") else {
      return nil
    }
    return unsafeBitCast(sym, to: MyDouyinStartFn.self)
  }

  private func myDouyinStopSymbol() -> MyDouyinStopFn? {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "MyDouyinStopLocal") else {
      return nil
    }
    return unsafeBitCast(sym, to: MyDouyinStopFn.self)
  }

  private func myDouyinIsRunningSymbol() -> MyDouyinIsRunningFn? {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "MyDouyinIsRunning") else {
      return nil
    }
    return unsafeBitCast(sym, to: MyDouyinIsRunningFn.self)
  }

  private func myDouyinFreeSymbol() -> MyDouyinFreeFn? {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "MyDouyinFreeString") else {
      return nil
    }
    return unsafeBitCast(sym, to: MyDouyinFreeFn.self)
  }

  private func handleMyDouyinLocalMethodCall(call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isAvailable":
      let available = myDouyinStartSymbol() != nil
      result([
        "available": available,
        "path": available ? "embedded://libmydouyinweb.a" : ""
      ])
    case "status":
      let running = (myDouyinIsRunningSymbol()?() ?? 0) == 1
      let available = myDouyinStartSymbol() != nil
      result([
        "running": running,
        "port": myDouyinLocalPort,
        "binaryFound": available,
        "path": available ? "embedded://libmydouyinweb.a" : ""
      ])
    case "stop":
      DispatchQueue.global(qos: .utility).async { [weak self] in
        self?.myDouyinStopSymbol()?()
        DispatchQueue.main.async {
          result(true)
        }
      }
    case "start":
      guard let startFn = myDouyinStartSymbol() else {
        result(
          FlutterError(
            code: "not_bundled",
            message: "当前 iOS 安装包未内置 libmydouyinweb.a 本地核心",
            details: nil
          )
        )
        return
      }
      let freeFn = myDouyinFreeSymbol()
      let args = (call.arguments as? [String: Any]) ?? [:]
      let port = min(max((args["port"] as? Int) ?? 18081, 1024), 65535)
      let password = (args["password"] as? String) ?? ""
      let dataDirArg = ((args["dataDir"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let defaultDir = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)
        .first?
        .appendingPathComponent("mydouyin_data", isDirectory: true)
        .path ?? NSTemporaryDirectory()
      let dataDir = dataDirArg.isEmpty ? defaultDir : dataDirArg
      try? FileManager.default.createDirectory(
        atPath: dataDir,
        withIntermediateDirectories: true,
        attributes: nil
      )
      myDouyinLocalPort = port
      let addr = "127.0.0.1:\(port)"
      DispatchQueue.global(qos: .userInitiated).async {
        let errPtr = addr.withCString { addrC in
          dataDir.withCString { dataC in
            password.withCString { passC in
              "".withCString { proxyC in
                startFn(addrC, dataC, passC, proxyC)
              }
            }
          }
        }
        var errText = ""
        if let ptr = errPtr {
          errText = String(cString: ptr)
          freeFn?(ptr)
        }
        DispatchQueue.main.async {
          if errText.isEmpty {
            result([
              "started": true,
              "port": port,
              "path": "embedded://libmydouyinweb.a",
              "dataDir": dataDir
            ])
          } else {
            result(FlutterError(code: "start_failed", message: errText, details: nil))
          }
        }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
