import AVFoundation
import Flutter
import Photos
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    // 先登記網址：冷啟動時 scene(_:willConnectTo:options:) 的網址照登記的順序交給各外掛，排在最前面才一定看得到。
    AppLinks.register(with: engineBridge.pluginRegistry)
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    PasteFiles.register(with: engineBridge.pluginRegistry)
    DropFiles.register(with: engineBridge.pluginRegistry)
    Speech.register(with: engineBridge.pluginRegistry)
    PhotoAlbum.register(with: engineBridge.pluginRegistry)
  }
}

/// 將對話與看圖檢視器中的圖片寫入系統相簿，平台通道 `tap-code/photo-album`（Dart 側見 `lib/platform/photo_album_native.dart`）。
/// 只申請 `.addOnly` 寫入權限（不讀取使用者既有照片）。
final class PhotoAlbum: NSObject {
  static func register(with registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "TapCodePhotoAlbum") else { return }
    let channel = FlutterMethodChannel(name: "tap-code/photo-album", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, reply in
      guard call.method == "saveImage" else {
        reply(FlutterMethodNotImplemented)
        return
      }
      guard
        let map = call.arguments as? [String: Any],
        let typed = map["bytes"] as? FlutterStandardTypedData,
        !typed.data.isEmpty
      else {
        reply(FlutterError(code: "invalid_args", message: "图片内容为空", details: nil))
        return
      }
      let rawName = (map["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let name = rawName.isEmpty ? "image.png" : rawName
      let data = typed.data
      PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
        guard status == .authorized || status == .limited else {
          DispatchQueue.main.async {
            reply(
              FlutterError(
                code: "permission_denied",
                message: "没有权限保存到「照片」，请在「设置 → 隐私与安全性 → 照片」中允许",
                details: nil
              )
            )
          }
          return
        }
        PHPhotoLibrary.shared().performChanges({
          let req = PHAssetCreationRequest.forAsset()
          let opts = PHAssetResourceCreationOptions()
          opts.originalFilename = name
          req.addResource(with: .photo, data: data, options: opts)
        }) { ok, error in
          DispatchQueue.main.async {
            if ok {
              reply(true)
            } else {
              reply(
                FlutterError(
                  code: "save_failed",
                  message: error?.localizedDescription ?? "无法保存图片到系统相册",
                  details: nil
                )
              )
            }
          }
        }
      }
    }
  }
}

/// 朗讀一段文字（設定「连接方式」的「朗读指纹」，Dart 那邊見 lib/platform/speech.dart），平台通道 `tap-code/speech`：
/// `speak` 帶 `{text, language, id}`，先停掉正在念的再念；`stop` 停下。念完或被停下時呼叫 Dart 的 `done`（參數是那一次的
/// id），按鈕才會回到「朗读指纹」。用系統的語音合成，不經網路；第一次朗讀時才建立。
final class Speech: NSObject, AVSpeechSynthesizerDelegate {
  static let shared = Speech()

  private lazy var synthesizer: AVSpeechSynthesizer = {
    let synthesizer = AVSpeechSynthesizer()
    synthesizer.delegate = self
    return synthesizer
  }()
  private var channel: FlutterMethodChannel?
  /// 還沒念完的每一段對應的 id（Dart 那邊的編號）。
  private var ids: [ObjectIdentifier: Int] = [:]
  /// 朗讀前音訊工作階段原本的類別、模式與選項：念完還原，之後檔案預覽裡的影片才會照舊遵守靜音開關。
  private var previous: (category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)?

  static func register(with registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "TapCodeSpeech") else { return }
    let channel = FlutterMethodChannel(name: "tap-code/speech", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, reply in
      switch call.method {
      case "speak":
        guard let map = call.arguments as? [String: Any], let text = map["text"] as? String else {
          reply(FlutterError(code: "invalid_request", message: nil, details: nil))
          return
        }
        let id = (map["id"] as? NSNumber)?.intValue ?? 0
        shared.speak(text, language: map["language"] as? String ?? "zh-CN", id: id)
        reply(nil)
      case "stop":
        shared.synthesizer.stopSpeaking(at: .immediate)
        reply(nil)
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
    shared.channel = channel
  }

  private func speak(_ text: String, language: String, id: Int) {
    synthesizer.stopSpeaking(at: .immediate)
    // 鈴聲開關切到靜音時也要念得出來（使用者按了才念）；念的期間把其他 App 的聲音調小，念完交還。
    let session = AVAudioSession.sharedInstance()
    // 連續按幾次時只記第一次的（之後的已經是朗讀用的設定）。
    if previous == nil {
      previous = (session.category, session.mode, session.categoryOptions)
    }
    try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    try? session.setActive(true)
    let utterance = AVSpeechUtterance(string: text)
    utterance.voice = AVSpeechSynthesisVoice(language: language)
    // 慢一點：逐字核對時跟得上。
    utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.85
    ids[ObjectIdentifier(utterance)] = id
    synthesizer.speak(utterance)
  }

  /// 這一段念完或被停下：告訴 Dart（Dart 只認正在念的那一段的 id）。平台通道要在主執行緒呼叫。
  private func finish(_ utterance: AVSpeechUtterance) {
    DispatchQueue.main.async {
      guard let id = self.ids.removeValue(forKey: ObjectIdentifier(utterance)) else { return }
      if self.ids.isEmpty {
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        if let previous = self.previous {
          try? session.setCategory(previous.category, mode: previous.mode, options: previous.options)
          self.previous = nil
        }
      }
      self.channel?.invokeMethod("done", arguments: id)
    }
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    finish(utterance)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    finish(utterance)
  }
}

/// 把檔案拖進會話畫面（網頁端 SessionView.tsx 的 onDragEnter…onDrop，iPhone 上長按圖片拖進來；Dart 那邊見
/// lib/platform/drop_files.dart），平台通道 `tap-code/drop`。Flutter 畫面加上 UIDropInteraction，收別的 App 拖來的圖片與檔案
/// （「照片」「文件」，iPad 與分割畫面直接拖，iPhone 用另一隻手指切到 Tap-Code）。App 自己畫的東西（對話裡的圖）不是系統的
/// 拖動，由 Dart 自己處理。
/// - 拖動中要當下回答收不收（鬆手時圖片飛回去），不能等 Dart：Dart 把眼前、能輸入的會話畫面的範圍與上方的取消區交過來
///   （`zones`，畫面的點），這裡照它判斷；沒有會話畫面收時（`zones` 是 null）一律不收。引擎登記外掛時畫面可能還沒建好，第一次
///   收到 `zones` 時才接上。
/// - 經過時把位置送過去（`over`），離開、結束時送 `leave`；在收得下的地方鬆手時讀好檔案經 `drop` 交過去（格式跟 PasteFiles 的
///   `paste` 一樣，太大的沒有內容）。
/// 每一項取一種：圖片優先（PNG、JPEG、GIF、WebP 照原樣，HEIC 這類 CLI 讀不了的轉成 JPEG：照片轉成 PNG 常超過上傳的上限），其次
/// 是檔案（PasteFiles 的規則；有檔名的連文字檔也算，「文件」拖來的 .txt、.md 這類）。
final class DropFiles: NSObject, UIDropInteractionDelegate {
  static let shared = DropFiles()

  private var channel: FlutterMethodChannel?
  private var registrar: FlutterPluginRegistrar?
  private weak var host: UIView?
  private var zones: (target: CGRect, cancel: CGRect)?
  private var last: CGPoint?

  static func register(with registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "TapCodeDropFiles") else { return }
    shared.registrar = registrar
    let channel = FlutterMethodChannel(name: "tap-code/drop", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, reply in
      guard call.method == "zones" else {
        reply(FlutterMethodNotImplemented)
        return
      }
      shared.zones = zones(call.arguments)
      shared.attach()
      reply(nil)
    }
    shared.channel = channel
  }

  private static func zones(_ raw: Any?) -> (target: CGRect, cancel: CGRect)? {
    guard let map = raw as? [String: Any] else { return nil }
    func at(_ key: String) -> CGFloat { CGFloat((map[key] as? NSNumber)?.doubleValue ?? 0) }
    return (
      CGRect(x: at("x"), y: at("y"), width: at("width"), height: at("height")),
      CGRect(x: at("cancelX"), y: at("cancelY"), width: at("cancelWidth"), height: at("cancelHeight"))
    )
  }

  /// 接上 Flutter 畫面（只接一次）。
  private func attach() {
    guard host == nil, let view = registrar?.viewController?.view else { return }
    view.addInteraction(UIDropInteraction(delegate: self))
    host = view
  }

  /// 在 [point] 鬆手收不收：在會話畫面上、不在取消區（取消區含邊線，跟 lib/logic/drop_zone.dart 的 phaseAt 一樣）。
  private func accepts(_ point: CGPoint) -> Bool {
    guard let zones, zones.target.contains(point) else { return false }
    let cancel = zones.cancel
    let inCancel = point.x >= cancel.minX && point.x <= cancel.maxX && point.y >= cancel.minY && point.y <= cancel.maxY
    return !inCancel
  }

  /// 一項要讀哪一種（見上面）；不是圖片、檔案的（只有文字、網址）是 nil。
  static func pick(_ provider: NSItemProvider) -> UTType? {
    let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
    let kept: [UTType] = [.png, .jpeg, .gif, .webP]
    if let type = types.first(where: { kept.contains($0) }) ?? types.first(where: { $0.conforms(to: .image) }) {
      return type
    }
    if let type = types.first(where: PasteFiles.isFile) { return type }
    // 「文件」拖來的文字檔有檔名；選取的一段字沒有。
    guard provider.suggestedName?.isEmpty == false else { return nil }
    return types.first { $0.conforms(to: .data) && !$0.conforms(to: .url) }
  }

  func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
    zones != nil && session.items.contains { Self.pick($0.itemProvider) != nil }
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: UIDropSession) {
    last = nil
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
    guard let view = interaction.view else { return UIDropProposal(operation: .cancel) }
    let point = session.location(in: view)
    if point != last {
      last = point
      channel?.invokeMethod("over", arguments: ["x": point.x, "y": point.y])
    }
    return UIDropProposal(operation: accepts(point) ? .copy : .cancel)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) {
    last = nil
    channel?.invokeMethod("leave", arguments: nil)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
    last = nil
    channel?.invokeMethod("leave", arguments: nil)
  }

  func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
    guard let view = interaction.view else { return }
    let point = session.location(in: view)
    guard accepts(point) else { return }
    // 只能在這裡要內容（之後就拿不到）：各項同時讀，讀完照原本的順序交出去。
    let providers = session.items.map(\.itemProvider)
    var files = [[String: Any]?](repeating: nil, count: providers.count)
    let group = DispatchGroup()
    for (index, provider) in providers.enumerated() {
      guard let type = Self.pick(provider) else { continue }
      group.enter()
      Self.load(provider, type) { entry in
        files[index] = entry
        group.leave()
      }
    }
    group.notify(queue: .main) { [weak self] in
      let read = files.compactMap { $0 }
      guard !read.isEmpty else { return }
      self?.channel?.invokeMethod("drop", arguments: ["x": point.x, "y": point.y, "text": "", "files": read])
    }
  }

  /// 讀一項（交給 Dart 的格式，在主執行緒交給 [done]）；讀不到是 nil。系統給的暫存檔只在區塊裡有效：在區塊裡讀好。
  private static func load(_ provider: NSItemProvider, _ type: UTType, done: @escaping ([String: Any]?) -> Void) {
    _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
      var entry: [String: Any]?
      if let url {
        let kept: [UTType] = [.png, .jpeg, .gif, .webP]
        let image = type.conforms(to: .image)
        let convert = image && !kept.contains(type)
        var mime = type.preferredMIMEType ?? "application/octet-stream"
        var ext = type.preferredFilenameExtension ?? url.pathExtension
        let suggested = provider.suggestedName ?? ""
        var name = suggested.isEmpty ? (image ? "image" : url.deletingPathExtension().lastPathComponent) : suggested
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        // 超過上限的不讀內容（轉成 JPEG 的看轉好的大小），Dart 照後端的回應寫「文件太大」。
        var data: Data?
        var tooBig = false
        if convert {
          data = UIImage(contentsOfFile: url.path)?.jpegData(compressionQuality: 0.9)
          mime = "image/jpeg"
          ext = "jpg"
        } else if size > PasteFiles.limit {
          tooBig = true
        } else {
          data = try? Data(contentsOf: url)
        }
        if let read = data, read.count > PasteFiles.limit {
          data = nil
          tooBig = true
        }
        if !ext.isEmpty && (name as NSString).pathExtension.lowercased() != ext.lowercased() { name += ".\(ext)" }
        if let data {
          entry = ["name": name, "type": mime, "data": FlutterStandardTypedData(bytes: data)]
        } else if tooBig {
          entry = ["name": name, "type": mime]
        }
      }
      DispatchQueue.main.async { done(entry) }
    }
  }
}

/// 在輸入卡貼上截圖或檔案（網頁端 Composer.tsx 的 onPaste；Dart 那邊見 lib/platform/paste_files.dart），平台通道
/// `tap-code/paste`：
/// - 長按輸入框的「粘贴」：引擎的文字輸入（FlutterTextInputView）只貼文字，剪貼簿只有圖片時選單裡連「粘贴」都沒有
///   （canPerformAction:withSender: 只看 hasStrings）。這裡把它的這兩個方法換成自己的：輸入卡拿到焦點、要收檔案時（Dart 送
///   `accept`），剪貼簿有檔案就照樣給「粘贴」，按了讀出檔案經 `paste` 交給 Dart；其他情況照引擎原本的做。讀剪貼簿在系統的
///   粘貼動作裡，不會跳出「允许粘贴」的詢問。
/// - 實體鍵盤的 ⌘V：Flutter 自己處理，Dart 經 `read` 來問；剪貼簿沒有檔案時只看類型、不讀內容（不會跳出詢問），照常貼文字。
/// 有文字又只有圖片時照常貼文字（Word、Excel 複製的字也附一張圖；跟 lib/logic/composer.dart 的 pastedFiles 同一條規則）。
final class PasteFiles: NSObject {
  static let shared = PasteFiles()
  /// 後端上傳的上限（server/src/uploads.rs 的 LIMIT）：超過的不讀內容，Dart 照後端的回應寫「文件太大」。
  static let limit = 25 * 1024 * 1024

  private var channel: FlutterMethodChannel?
  private var accepting = false
  private static var originalCan: IMP?
  private static var originalPaste: IMP?

  static func register(with registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "TapCodePasteFiles") else { return }
    shared.attach(registrar.messenger())
    install()
  }

  private func attach(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "tap-code/paste", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      switch call.method {
      case "accept":
        self?.accepting = call.arguments as? Bool ?? false
        reply(nil)
      case "read":
        reply(
          Self.hasFiles()
            ? ["text": Self.text(), "types": Self.boardTypes(), "files": Self.files()]
            : ["text": "", "files": []])
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
    self.channel = channel
  }

  /// 換掉引擎文字輸入的 canPerformAction:withSender: 與 paste:（只換那個類別自己的，不動到 UIKit 的）。
  private static func install() {
    guard let cls = NSClassFromString("FlutterTextInputView") else { return }
    let can = #selector(UIResponder.canPerformAction(_:withSender:))
    let paste = #selector(UIResponderStandardEditActions.paste(_:))
    let canBlock: @convention(block) (AnyObject, Selector, Any?) -> Bool = { view, action, sender in
      if action == paste, shared.accepting, hasFiles() { return true }
      guard let original = originalCan else { return false }
      typealias Can = @convention(c) (AnyObject, Selector, Selector, Any?) -> Bool
      return unsafeBitCast(original, to: Can.self)(view, can, action, sender)
    }
    let pasteBlock: @convention(block) (AnyObject, Any?) -> Void = { view, sender in
      if shared.accepting, let payload = upload() {
        shared.channel?.invokeMethod("paste", arguments: payload)
        return
      }
      guard let original = originalPaste else { return }
      typealias Paste = @convention(c) (AnyObject, Selector, Any?) -> Void
      unsafeBitCast(original, to: Paste.self)(view, paste, sender)
    }
    originalCan = replace(cls, can, imp_implementationWithBlock(canBlock))
    originalPaste = replace(cls, paste, imp_implementationWithBlock(pasteBlock))
  }

  /// 把 [cls] 自己的 [selector] 換成 [imp]，傳回原本的；那個類別自己沒有這個方法時不換（不動到父類別）。
  private static func replace(_ cls: AnyClass, _ selector: Selector, _ imp: IMP) -> IMP? {
    var count: UInt32 = 0
    guard let methods = class_copyMethodList(cls, &count) else { return nil }
    defer { free(methods) }
    for index in 0..<Int(count) where method_getName(methods[index]) == selector {
      return method_setImplementation(methods[index], imp)
    }
    return nil
  }

  /// 剪貼簿有沒有檔案：只看類型（hasImages、types），不讀內容。
  private static func hasFiles() -> Bool {
    let board = UIPasteboard.general
    if board.hasImages { return true }
    return board.types.contains { identifier in UTType(identifier).map(isFile) ?? false }
  }

  /// 收集剪貼簿所有項目的類型識別碼（去重保序），供 Dart 端 `pastedFiles` 判斷檔案 URL 與富文字。
  private static func boardTypes() -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for list in UIPasteboard.general.types(forItemSet: nil) ?? [] {
      for raw in list where seen.insert(raw).inserted { out.append(raw) }
    }
    return out
  }

  private static func hasRtf(_ types: [String]) -> Bool {
    for raw in types {
      let lower = raw.lowercased()
      if lower == "public.rtf" || lower == "public.rtfd" || lower == "com.apple.flat-rtfd"
        || lower == "text/rtf" || lower == "application/rtf"
        || lower.contains("rich text") || lower.contains("rtfd")
      {
        return true
      }
    }
    return false
  }

  private static func hasUrlType(_ types: [String]) -> Bool {
    for raw in types {
      let lower = raw.lowercased()
      if lower == "public.url" || lower == "text/uri-list"
        || lower == "weburlswithtitlespboardtype"
        || lower == "apple web urls with titles pasteboard type"
      {
        return true
      }
    }
    return false
  }

  private static func hasRichText(_ types: [String]) -> Bool {
    if hasRtf(types) { return true }
    for raw in types {
      let lower = raw.lowercased()
      if lower == "public.html" || lower == "text/html" || lower.contains("apple html") {
        return true
      }
    }
    return false
  }

  private static func isSingleUrl(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
      let url = URL(string: trimmed), let scheme = url.scheme?.lowercased()
    else { return false }
    if scheme == "http" || scheme == "https" { return url.host?.isEmpty == false }
    return scheme == "data" || scheme == "blob" || scheme == "file"
  }

  /// 依與 lib/logic/composer.dart 的 `pastedFiles` 及 macos/Runner/AppDelegate.swift 的 `PasteFiles.shouldReadFiles`
  /// 一致的規則產生要上傳的項目（改規則要一起改）；屬於富文字附預覽圖（如 Pages、Numbers、Excel 複製文字或單一網址儲存格）時傳回 nil，交回引擎貼文字。
  private static func upload() -> [String: Any]? {
    guard hasFiles() else { return nil }
    let types = boardTypes()
    let files = files()
    if files.isEmpty { return nil }
    let hasFileUrl = types.contains { raw in
      let lower = raw.lowercased()
      return lower == "public.file-url" || lower == "nsfilenamespboardtype"
    }
    if !hasFileUrl {
      let allImages = files.allSatisfy { ($0["type"] as? String)?.hasPrefix("image/") == true }
      let currentText = text().trimmingCharacters(in: .whitespacesAndNewlines)
      let singleUrlImage = isSingleUrl(currentText) && (!hasRtf(types) || hasUrlType(types))
      if allImages, !currentText.isEmpty, !singleUrlImage, hasRichText(types) {
        return nil
      }
    }
    return ["text": "", "types": types, "files": files]
  }

  private static func text() -> String {
    UIPasteboard.general.hasStrings ? UIPasteboard.general.string ?? "" : ""
  }

  /// 不是文字、網址的檔案（PDF、影片、壓縮檔…）；圖片另外看。
  static func isFile(_ type: UTType) -> Bool {
    if type.conforms(to: .image) || type.conforms(to: .pdf) { return true }
    guard type.isDeclared, !type.isDynamic, type.conforms(to: .data) else { return false }
    return !type.conforms(to: .text) && !type.conforms(to: .url) && !type.conforms(to: .compositeContent)
  }

  /// 剪貼簿每一項各取一種：圖片優先（PNG、JPEG、GIF、WebP 照原樣，HEIC 這類 CLI 讀不了的轉成 PNG），其次是檔案。名稱照
  /// 拷貝的來源給的（沒有時圖片叫 image），補上副檔名。
  private static func files() -> [[String: Any]] {
    let board = UIPasteboard.general
    let providers = board.itemProviders
    var out: [[String: Any]] = []
    for (index, identifiers) in (board.types(forItemSet: nil) ?? []).enumerated() {
      let types = identifiers.compactMap { UTType($0) }
      let kept: [UTType] = [.png, .jpeg, .gif, .webP]
      guard
        let type = types.first(where: { kept.contains($0) })
          ?? types.first(where: { $0.conforms(to: .image) })
          ?? types.first(where: isFile)
      else { continue }
      let set = IndexSet(integer: index)
      guard var data = board.data(forPasteboardType: type.identifier, inItemSet: set)?.first else { continue }
      var mime = type.preferredMIMEType ?? "application/octet-stream"
      var ext = type.preferredFilenameExtension ?? ""
      let image = type.conforms(to: .image)
      if image && !kept.contains(type) {
        guard let png = UIImage(data: data)?.pngData() else { continue }
        data = png
        mime = "image/png"
        ext = "png"
      }
      let suggested = index < providers.count ? providers[index].suggestedName : nil
      var name = suggested?.isEmpty == false ? suggested! : (image ? "image" : "file")
      if !ext.isEmpty && (name as NSString).pathExtension.lowercased() != ext { name += ".\(ext)" }
      if data.count > limit {
        out.append(["name": name, "type": mime])
      } else {
        out.append(["name": name, "type": mime, "data": FlutterStandardTypedData(bytes: data)])
      }
    }
    return out
  }
}

/// 系統交來的 tapcode:// 網址（點 Bark 通知的 url、通用 Webhook 的 appUrl，後端 server/src/push.rs 的 Message::app_link）。
/// iOS 27 照 UIScene 的生命週期交給場景委派：冷啟動時在 scene(_:willConnectTo:options:) 的 urlContexts，已開著時在
/// scene(_:openURLContexts:)；FlutterSceneDelegate 把這兩個轉給外掛登記的場景委派（registrar 的 addSceneDelegate），這裡照
/// 外掛的寫法登記，不改 SceneDelegate。Dart 準備好之前先排著，Dart 用 `take` 一次拿走，之後每收到一個就呼叫 Dart 的 `open`
/// （見 lib/platform/app_link_channel.dart）。Info.plist 關掉 Flutter 自己的深層連結（FlutterDeepLinkingEnabled），不然它把
/// 網址當成路由名稱交給 Navigator。
final class AppLinks: NSObject, FlutterSceneLifeCycleDelegate {
  static let shared = AppLinks()

  private var channel: FlutterMethodChannel?
  private var waiting: [String] = []
  private var ready = false

  static func register(with registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "TapCodeAppLinks") else { return }
    shared.attach(registrar.messenger())
    registrar.addSceneDelegate(shared)
  }

  private func attach(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "tap-code/links", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self, call.method == "take" else {
        reply(FlutterMethodNotImplemented)
        return
      }
      self.ready = true
      reply(self.waiting)
      self.waiting.removeAll()
    }
    self.channel = channel
  }

  /// 只收 tapcode://（其他的照舊交給別的外掛）；收到了傳回 true。
  private func receive(_ contexts: Set<UIOpenURLContext>) -> Bool {
    let links = contexts.map(\.url).filter { $0.scheme?.lowercased() == "tapcode" }
    for url in links {
      if ready, let channel {
        channel.invokeMethod("open", arguments: url.absoluteString)
      } else {
        waiting.append(url.absoluteString)
      }
    }
    return !links.isEmpty
  }

  func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions?
  ) -> Bool {
    guard let contexts = connectionOptions?.urlContexts else { return false }
    _ = receive(contexts)
    // 不算處理了這次連接：後面的外掛照樣拿得到啟動時的其他資訊（快捷操作、接力）。
    return false
  }

  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) -> Bool {
    receive(URLContexts)
  }
}
