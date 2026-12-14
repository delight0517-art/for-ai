import Cocoa
import FlutterMacOS
import AVFoundation
import Speech

@main
class AppDelegate: FlutterAppDelegate {
  private var googleConfigChannel: FlutterMethodChannel?
  private var iCloudBoardChannel: FlutterMethodChannel?
  private var clipboardImageChannel: FlutterMethodChannel?
  private var voiceNotesChannel: FlutterMethodChannel?
  private var voiceEngine: AVAudioEngine?
  private var voiceRequest: SFSpeechAudioBufferRecognitionRequest?
  private var voiceTask: SFSpeechRecognitionTask?
  private var activeVoiceNoteID: String?

  private static let boardFileName = "memo_squares_board.json"

  override func applicationWillFinishLaunching(_ notification: Notification) {
    if let bundleId = Bundle.main.bundleIdentifier {
      let currentPid = ProcessInfo.processInfo.processIdentifier
      let duplicates = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
        .filter { $0.processIdentifier != currentPid }
      if let existing = duplicates.first {
        existing.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        NSApp.terminate(nil)
        return
      }
    }
    super.applicationWillFinishLaunching(notification)
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      mainFlutterWindow?.makeKeyAndOrderFront(nil)
    } else {
      mainFlutterWindow?.orderFrontRegardless()
    }
    return false
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    NSWindow.allowsAutomaticWindowTabbing = false
    if let flutterViewController = mainFlutterWindow?.contentViewController as? FlutterViewController {
      let messenger = flutterViewController.engine.binaryMessenger

      let channel = FlutterMethodChannel(
        name: "appmemo/google_config",
        binaryMessenger: messenger
      )
      channel.setMethodCallHandler { [weak self] call, result in
        switch call.method {
        case "isConfigured":
          result(self?.isGoogleSignInConfigured() ?? false)
        case "googleConfigStatus":
          result(self?.googleConfigStatus() ?? [
            "hasUrlScheme": false,
            "hasPlistClientId": false
          ])
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      googleConfigChannel = channel

      let iCloudCh = FlutterMethodChannel(
        name: "appmemo/icloud_board",
        binaryMessenger: messenger
      )
      iCloudCh.setMethodCallHandler { [weak self] call, result in
        self?.handleICloudBoardCall(call, result: result)
      }
      iCloudBoardChannel = iCloudCh

      let clipboardCh = FlutterMethodChannel(
        name: "appmemo/clipboard_image",
        binaryMessenger: messenger
      )
      clipboardCh.setMethodCallHandler { call, result in
        AppDelegate.handleClipboardImageCall(call, result: result)
      }
      clipboardImageChannel = clipboardCh

      let voiceCh = FlutterMethodChannel(
        name: "appmemo/voice_notes",
        binaryMessenger: messenger
      )
      voiceCh.setMethodCallHandler { [weak self] call, result in
        switch call.method {
        case "start":
          guard let args = call.arguments as? [String: Any],
                let noteID = args["noteId"] as? String, !noteID.isEmpty else {
            result(FlutterError(code: "invalid_note", message: "음성 노트 정보가 없어요.", details: nil))
            return
          }
          self?.requestVoicePermissions(noteID: noteID, result: result)
        case "stop":
          self?.stopVoiceCapture()
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      voiceNotesChannel = voiceCh
    }
    super.applicationDidFinishLaunching(notification)
  }

  override func applicationWillTerminate(_ notification: Notification) {
    stopVoiceCapture()
    super.applicationWillTerminate(notification)
  }

  private func requestVoicePermissions(noteID: String, result: @escaping FlutterResult) {
    SFSpeechRecognizer.requestAuthorization { [weak self] status in
      DispatchQueue.main.async {
        guard status == .authorized else {
          result(FlutterError(code: "speech_permission", message: "설정에서 음성 인식 권한을 허용해 주세요.", details: nil))
          return
        }
        let authorization = AVCaptureDevice.authorizationStatus(for: .audio)
        if authorization == .authorized {
          self?.beginVoiceCapture(noteID: noteID, result: result)
        } else if authorization == .notDetermined {
          AVCaptureDevice.requestAccess(for: .audio) { allowed in
            DispatchQueue.main.async {
              guard allowed else {
                result(FlutterError(code: "microphone_permission", message: "설정에서 마이크 권한을 허용해 주세요.", details: nil))
                return
              }
              self?.beginVoiceCapture(noteID: noteID, result: result)
            }
          }
        } else {
          result(FlutterError(code: "microphone_permission", message: "설정에서 마이크 권한을 허용해 주세요.", details: nil))
        }
      }
    }
  }

  private func beginVoiceCapture(noteID: String, result: @escaping FlutterResult) {
    stopVoiceCapture()
    guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR")), recognizer.isAvailable else {
      result(FlutterError(code: "speech_unavailable", message: "한국어 음성 인식을 사용할 수 없어요.", details: nil))
      return
    }
    guard recognizer.supportsOnDeviceRecognition else {
      result(FlutterError(code: "on_device_speech_unavailable", message: "이 Mac은 한국어 음성의 기기 내 인식을 지원하지 않아요.", details: nil))
      return
    }

    let engine = AVAudioEngine()
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.requiresOnDeviceRecognition = true
    let input = engine.inputNode
    input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
      request.append(buffer)
    }
    do {
      engine.prepare()
      try engine.start()
    } catch {
      input.removeTap(onBus: 0)
      result(FlutterError(code: "audio_start_failed", message: "마이크를 시작하지 못했어요.", details: error.localizedDescription))
      return
    }

    activeVoiceNoteID = noteID
    voiceEngine = engine
    voiceRequest = request
    voiceTask = recognizer.recognitionTask(with: request) { [weak self] recognition, error in
      DispatchQueue.main.async {
        guard let self, self.activeVoiceNoteID == noteID else { return }
        if let recognition {
          self.voiceNotesChannel?.invokeMethod("transcript", arguments: [
            "noteId": noteID,
            "text": recognition.bestTranscription.formattedString,
            "isFinal": recognition.isFinal
          ])
          if recognition.isFinal { self.finishVoiceTask(noteID: noteID) }
        }
        if let error {
          self.voiceNotesChannel?.invokeMethod("recognitionError", arguments: error.localizedDescription)
          self.finishVoiceTask(noteID: noteID)
        }
      }
    }
    result(true)
  }

  private func stopVoiceCapture() {
    guard activeVoiceNoteID != nil else { return }
    activeVoiceNoteID = nil
    voiceEngine?.inputNode.removeTap(onBus: 0)
    voiceEngine?.stop()
    voiceRequest?.endAudio()
    voiceTask?.finish()
    voiceEngine = nil
    voiceRequest = nil
    voiceTask = nil
  }

  private func finishVoiceTask(noteID: String) {
    guard activeVoiceNoteID == noteID else { return }
    activeVoiceNoteID = nil
    voiceEngine?.inputNode.removeTap(onBus: 0)
    voiceEngine?.stop()
    voiceEngine = nil
    voiceRequest = nil
    voiceTask = nil
  }

  private static let supportedImageExtensions: Set<String> = [
    "png", "jpg", "jpeg", "webp", "gif", "heic", "bmp", "tif", "tiff"
  ]

  private static func pasteboardImageFileURLs(_ pb: NSPasteboard) -> [URL] {
    let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
    guard let urls = pb.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
      return []
    }
    return urls.filter { url in
      url.isFileURL && supportedImageExtensions.contains(url.pathExtension.lowercased())
    }
  }

  private static func pngDataFromNSImage(_ image: NSImage) -> Data? {
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
      return nil
    }
    return png
  }

  private static func pasteboardImages(_ pb: NSPasteboard) -> [Data] {
    // Finder copies image files as URLs. Read every supported file before
    // looking at NSImage representations, which may otherwise be file icons.
    let fileImages = pasteboardImageFileURLs(pb).compactMap { url -> Data? in
      if url.pathExtension.lowercased() == "png",
         let data = try? Data(contentsOf: url), !data.isEmpty {
        return data
      }
      guard let image = NSImage(contentsOf: url) else { return nil }
      return pngDataFromNSImage(image)
    }
    if !fileImages.isEmpty { return fileImages }

    let objectImages = (pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage] ?? [])
      .compactMap(pngDataFromNSImage)
    if !objectImages.isEmpty { return objectImages }

    if let raw = pb.data(forType: .png), !raw.isEmpty { return [raw] }
    if let image = NSImage(pasteboard: pb), let png = pngDataFromNSImage(image) {
      return [png]
    }
    return []
  }

  /// Reads the system pasteboard for an image (raw bytes, Finder image file URL,
  /// or NSImage) and returns it as raw PNG bytes.
  /// Returns `nil` when the pasteboard has no image (text-only, empty, etc).
  private static func handleClipboardImageCall(
    _ call: FlutterMethodCall, result: @escaping FlutterResult
  ) {
    switch call.method {
    case "hasImage":
      let pb = NSPasteboard.general
      let imageTypes: [NSPasteboard.PasteboardType] = [
        .png,
        .tiff,
        NSPasteboard.PasteboardType("public.jpeg"),
        NSPasteboard.PasteboardType("public.heic"),
      ]
      let hasDirectImage = pb.canReadObject(forClasses: [NSImage.self], options: nil) ||
        imageTypes.contains(where: { pb.availableType(from: [$0]) != nil })
      result(hasDirectImage || !pasteboardImageFileURLs(pb).isEmpty)
    case "getImage":
      let pb = NSPasteboard.general
      guard let first = pasteboardImages(pb).first else { result(nil); return }
      result(FlutterStandardTypedData(bytes: first))
    case "getImages":
      result(pasteboardImages(NSPasteboard.general).map { FlutterStandardTypedData(bytes: $0) })
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func iCloudBoardDiagnostics() -> [String: Any] {
    let containerURL = FileManager.default.url(forUbiquityContainerIdentifier: nil)
    let boardURL = memoBoardFileURL()
    var fileExists = false
    var fileSize: Int64 = 0
    if let boardURL, FileManager.default.fileExists(atPath: boardURL.path) {
      fileExists = true
      if let attrs = try? FileManager.default.attributesOfItem(atPath: boardURL.path),
         let n = attrs[.size] as? NSNumber {
        fileSize = n.int64Value
      }
    }
    return [
      "containerAvailable": containerURL != nil,
      "boardFilePath": boardURL?.path as Any,
      "boardFileExists": fileExists,
      "boardFileBytes": fileSize,
      "entitlementsHint": containerURL == nil
        ? "Enable iCloud capability in Xcode Mac Runner target."
        : "OK",
    ]
  }

  private func memoBoardFileURL() -> URL? {
    guard let base = FileManager.default.url(
      forUbiquityContainerIdentifier: nil
    ) else {
      return nil
    }
    let docs = base.appendingPathComponent("Documents", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
    } catch {
      return nil
    }
    return docs.appendingPathComponent(Self.boardFileName, isDirectory: false)
  }

  private func handleICloudBoardCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isAvailable":
      result(memoBoardFileURL() != nil)
    case "lastModifiedMillis":
      guard let url = memoBoardFileURL() else {
        result(-1)
        return
      }
      if !FileManager.default.fileExists(atPath: url.path) {
        result(-1)
        return
      }
      do {
        let u = url
        let vals = try u.resourceValues(forKeys: [.contentModificationDateKey])
        if let d = vals.contentModificationDate {
          result(Int64(d.timeIntervalSince1970 * 1000))
        } else {
          result(-1)
        }
      } catch {
        result(-1)
      }
    case "readText":
      guard let url = memoBoardFileURL() else {
        result(FlutterError(code: "no_container", message: nil, details: nil))
        return
      }
      if !FileManager.default.fileExists(atPath: url.path) {
        result(nil)
        return
      }
      do {
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
      } catch {
        // Non-fatal; file may already be local.
      }
      do {
        let s = try String(contentsOf: url, encoding: .utf8)
        result(s)
      } catch {
        result(FlutterError(code: "read_failed", message: error.localizedDescription, details: nil))
      }
    case "writeText":
      guard let text = call.arguments as? String else {
        result(FlutterError(code: "bad_args", message: "Expected UTF-8 string", details: nil))
        return
      }
      guard let url = memoBoardFileURL() else {
        result(FlutterError(code: "no_container", message: "iCloud container unavailable", details: nil))
        return
      }
      let tmp = url.appendingPathExtension("tmp")
      do {
        try text.write(to: tmp, atomically: true, encoding: .utf8)
        if FileManager.default.fileExists(atPath: url.path) {
          try FileManager.default.removeItem(at: url)
        }
        try FileManager.default.moveItem(at: tmp, to: url)
        result(true)
      } catch {
        try? FileManager.default.removeItem(at: tmp)
        result(FlutterError(code: "write_failed", message: error.localizedDescription, details: nil))
      }
    case "diagnostics":
      result(iCloudBoardDiagnostics())
    case "boardFilePath":
      if let url = memoBoardFileURL() {
        result(url.path)
      } else {
        result(nil)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func isGoogleSignInConfigured() -> Bool {
    let status = googleConfigStatus()
    let hasUrlScheme = (status["hasUrlScheme"] as? Bool) ?? false
    let hasPlistClientId = (status["hasPlistClientId"] as? Bool) ?? false
    return hasUrlScheme && hasPlistClientId
  }

  private func googleConfigStatus() -> [String: Any] {
    guard let info = Bundle.main.infoDictionary else {
      return [
        "hasUrlScheme": false,
        "hasPlistClientId": false
      ]
    }

    let clientId = (info["GIDClientID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let hasPlistClientId = !clientId.isEmpty

    guard let urlTypes = info["CFBundleURLTypes"] as? [[String: Any]] else {
      return [
        "hasUrlScheme": false,
        "hasPlistClientId": hasPlistClientId
      ]
    }
    var hasUrlScheme = false
    for type in urlTypes {
      if let schemes = type["CFBundleURLSchemes"] as? [String] {
        for scheme in schemes {
          if !scheme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            hasUrlScheme = true
            break
          }
        }
      }
    }
    return [
      "hasUrlScheme": hasUrlScheme,
      "hasPlistClientId": hasPlistClientId
    ]
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
