import AVFoundation
import Cocoa
import FlutterMacOS
import UniformTypeIdentifiers
import UserNotifications

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationWillFinishLaunching(_ notification: Notification) {
    super.applicationWillFinishLaunching(notification)
    // 範本的選單是英文，還有 Find、Spelling 這類用不到的項目：換成跟 `macos/` 的 Tap-Code.app 一樣的簡體中文選單
    // （App 的名稱換成這個 App 自己的，見 MainMenu.appName）。
    NSApp.mainMenu = MainMenu.build()
    // super 會依 CFBundleDisplayName 設定主視窗標題，此處統一固定為 MainFlutterWindow.fixedTitle（「Tap Code」）。
    mainFlutterWindow?.title = MainFlutterWindow.fixedTitle
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}

/// 系統交來的 tapcode:// 網址（點 Bark 通知的 url、通用 Webhook 的 appUrl，後端 server/src/push.rs 的 Message::app_link；Mac 上
/// 用 `open tapcode://…` 也一樣）：FlutterAppDelegate 把 application(_:open:) 轉給外掛登記的 handleOpenURLs（registrar 的
/// addApplicationDelegate），冷啟動時也是。MainFlutterWindow 建好引擎時照外掛的寫法登記。Dart 準備好之前先排著，Dart 用 `take`
/// 一次拿走，之後每收到一個就呼叫 Dart 的 `open`（見 lib/platform/app_link_channel.dart）。`macos/` 的 Tap-Code.app（托管服務）
/// 沒有登記網址，兩個 App 不衝突。
final class AppLinks: NSObject, FlutterAppLifecycleDelegate {
  static let shared = AppLinks()

  private var channel: FlutterMethodChannel?
  private var waiting: [String] = []
  private var ready = false

  static func register(with registrar: FlutterPluginRegistrar) {
    shared.attach(registrar.messenger)
    registrar.addApplicationDelegate(shared)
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

  /// 只收 tapcode://（其他的照舊交給別的外掛）；收到了傳回 true。Objective-C 的 handleOpenURLs:，Swift 裡叫 handleOpen(_:)。
  func handleOpen(_ urls: [URL]) -> Bool {
    let links = urls.filter { $0.scheme?.lowercased() == "tapcode" }
    for url in links {
      if ready, let channel {
        channel.invokeMethod("open", arguments: url.absoluteString)
      } else {
        waiting.append(url.absoluteString)
      }
    }
    return !links.isEmpty
  }
}

/// 主選單（照 `macos/Sources/TapCode/AppDelegate.swift` 的 MainMenu，拿掉這裡沒有的「重新载入」「查看日志」）：App、编辑、
/// 显示、窗口；系統另外加的（自动填充、听写、表情与符号、全部关闭，與「进入全屏幕」的 🌐F）照系統的。按鍵先交給 Flutter
/// （FlutterViewController 的 performKeyEquivalent），Flutter 沒有用掉的才輪到選單，所以 ⌘F、⌘K 這類 App 自己的快捷鍵
/// 不會被選單搶走。
enum MainMenu {
  /// App 選單與「关于」「隐藏」「退出」寫的名稱：Info.plist 的 CFBundleName（AppInfo.xcconfig 的 PRODUCT_NAME，
  /// 「Tap Code」），跟 Finder、程序坞顯示的名稱一致。
  static let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Tap Code"

  static func build() -> NSMenu {
    let main = NSMenu()

    let appMenu = submenu(of: main, title: appName)
    appMenu.addItem(
      withTitle: "关于 \(appName)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
      keyEquivalent: "")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "隐藏 \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    appMenu.addItem(
      withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h"
    ).keyEquivalentModifierMask = [.command, .option]
    appMenu.addItem(
      withTitle: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "退出 \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

    let edit = submenu(of: main, title: "编辑")
    edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
      .keyEquivalentModifierMask = [.command, .shift]
    edit.addItem(.separator())
    edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

    let view = submenu(of: main, title: "显示")
    view.addItem(withTitle: "进入全屏幕", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
      .keyEquivalentModifierMask = [.command, .control]

    let window = submenu(of: main, title: "窗口")
    window.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    window.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
    window.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    NSApp.windowsMenu = window

    return main
  }

  private static func submenu(of main: NSMenu, title: String) -> NSMenu {
    let item = NSMenuItem()
    let menu = NSMenu(title: title)
    item.submenu = menu
    main.addItem(item)
    return menu
  }
}

/// 在輸入卡貼上截圖或檔案（網頁端 Composer.tsx 的 onPaste；Dart 那邊見 lib/platform/paste_files.dart），平台通道
/// `tap-code/paste`：
/// - ⌘V：Flutter 先收到（PasteTextIntent），Dart 經 `read` 來問剪貼簿裡的檔案、文字與類型清單，依規則上傳或貼上文字。
/// - 選單列的「编辑 → 粘贴」：引擎的文字輸入（FlutterTextInputPlugin，NSTextView）未將父類別 paste: 的結果送回 Flutter。
///   這裡統一攔截並經 `tap-code/paste` 的 `menuPaste` 交給 Dart，由 Dart 對目前聚焦元件觸發 `PasteTextIntent`，與 ⌘V 走同一條路徑
///   （會話輸入卡由 `_PasteAction` 問 `read` 決定上傳或貼文字，一般文字欄位走 Flutter 原生貼上並保留組字範圍）。
/// 檔案：Finder 拷貝的項目（一般檔案讀內容、超過上限不讀內容、資料夾標記 `directory: true` 供頁面提示「不支持上传文件夹」）；
/// 截圖、拷貝的圖片（PNG、JPEG、GIF 保持原樣，TIFF 等轉成 PNG）。貼上時主執行緒僅檢查剪貼簿類型、變更計數與檔案網址，讀檔、讀取圖片
/// 位元組與 TIFF 轉碼皆在背景佇列 [ioQueue] 執行。
final class PasteFiles: NSObject {
  static let shared = PasteFiles()
  /// 後端上傳的上限（server/src/uploads.rs 的 LIMIT）：超過的不讀內容，Dart 照後端的回應寫「文件太大」。
  static let limit = 25 * 1024 * 1024
  /// 讀檔與圖片轉碼的背景佇列（避免大圖或大檔阻塞主執行緒）。
  fileprivate static let ioQueue = DispatchQueue(label: "com.tap-code.paste-io", qos: .userInitiated)

  fileprivate struct RawImage {
    let type: UTType
    let data: Data
  }

  private var channel: FlutterMethodChannel?
  private var accepting = false
  private static var originalValidate: [Selector: IMP] = [:]

  static func register(messenger: FlutterBinaryMessenger) {
    shared.attach(messenger)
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
        Self.readClipboard { payload in reply(payload) }
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
    self.channel = channel
  }

  /// 引擎的文字輸入（NSTextView）的 paste: 與選單項目的檢查：剪貼簿只有截圖、檔案時 NSTextView 原本讓「粘贴」變灰，
  /// 輸入卡要收檔案時維持可按；點下後一律經 `tap-code/paste` 的 `menuPaste` 交由 Dart 觸發 `PasteTextIntent`（與 ⌘V 同一條路徑）。
  private static func install() {
    guard let cls = NSClassFromString("FlutterTextInputPlugin") else { return }
    let paste = #selector(NSText.paste(_:))
    let pasteBlock: @convention(block) (AnyObject, Any?) -> Void = { _, _ in
      shared.channel?.invokeMethod("menuPaste", arguments: nil)
    }
    _ = override(cls, paste, pasteBlock)
    for validate in [#selector(NSMenuItemValidation.validateMenuItem(_:)), NSSelectorFromString("validateUserInterfaceItem:")] {
      let block: @convention(block) (AnyObject, AnyObject) -> Bool = { view, item in
        if (item as? NSValidatedUserInterfaceItem)?.action == paste {
          if shared.accepting && hasFiles() { return true }
          if NSPasteboard.general.availableType(from: [.string]) != nil { return true }
        }
        guard let original = originalValidate[validate] else { return false }
        typealias Validate = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        return unsafeBitCast(original, to: Validate.self)(view, validate, item)
      }
      if let original = override(cls, validate, block) { originalValidate[validate] = original }
    }
  }

  /// 替 [cls] 換上 [selector] 的 [block]：那個類別自己沒有（用父類別的）時加一個只屬於它的，不動到其他 NSTextView；以後引擎
  /// 自己有了就換掉它的。傳回原本的實作（照原本的做時呼叫它）；父類別也沒有這個方法時不換。
  private static func override(_ cls: AnyClass, _ selector: Selector, _ block: Any) -> IMP? {
    guard let method = class_getInstanceMethod(cls, selector) else { return nil }
    let imp = imp_implementationWithBlock(block)
    let inherited = method_getImplementation(method)
    if class_addMethod(cls, selector, imp, method_getTypeEncoding(method)) { return inherited }
    guard let own = class_getInstanceMethod(cls, selector) else { return nil }
    return method_setImplementation(own, imp)
  }

  /// 剪貼簿有沒有檔案或圖片（只看類型，不讀內容）。
  private static func hasFiles() -> Bool {
    let board = NSPasteboard.general
    return board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
      || board.canReadItem(withDataConformingToTypes: [UTType.image.identifier])
  }

  private static func text() -> String {
    NSPasteboard.general.string(forType: .string) ?? ""
  }

  /// 收集剪貼簿所有項目的類型識別碼（去重保序），供 Dart 端 `pastedFiles` 判斷檔案 URL 與富文字。
  private static func boardTypes(_ board: NSPasteboard = .general) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for item in board.pasteboardItems ?? [] {
      for type in item.types {
        if seen.insert(type.rawValue).inserted { out.append(type.rawValue) }
      }
    }
    return out
  }

  /// 剪貼簿是否帶有 RTF 富文字格式（與 lib/logic/composer.dart 的 hasClipboardRtf 一致）。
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

  /// 剪貼簿是否帶有明確的網址類型（Safari「拷贝图像」會附 public.url 等，與 lib/logic/composer.dart 的 hasClipboardUrlType 一致）。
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

  /// 剪貼簿是否帶有富文字格式（與 lib/logic/composer.dart 的 hasClipboardRichText 一致）。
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

  /// 純文字是否僅為單一網址（與 lib/logic/composer.dart 的 isSinglePasteUrl 一致）。
  private static func isSingleUrl(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
      let url = URL(string: trimmed), let scheme = url.scheme?.lowercased()
    else { return false }
    if scheme == "http" || scheme == "https" { return url.host?.isEmpty == false }
    return scheme == "data" || scheme == "blob" || scheme == "file"
  }

  /// 先只看類型與文字預檢是否需要讀檔或轉碼圖片（與 lib/logic/composer.dart 的 pastedFiles 及
  /// ios/Runner/AppDelegate.swift 的 PasteFiles.upload 共用同一套規則，改規則要一起改）。
  private static func shouldReadFiles(urls: [URL], hasImage: Bool, types: [String], text: String) -> Bool {
    if !urls.isEmpty { return true }
    guard hasImage else { return false }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return true }
    if isSingleUrl(trimmed) && (!hasRtf(types) || hasUrlType(types)) { return true }
    return !hasRichText(types)
  }

  /// 在主執行緒檢查剪貼簿類型與變更計數，需要讀檔、讀取圖片位元組或 TIFF 轉 PNG 時排入背景佇列 [ioQueue]，完成後在主執行緒回呼 [done]。
  private static func readClipboard(done: @escaping ([String: Any]) -> Void) {
    let board = NSPasteboard.general
    let changeCount = board.changeCount
    let currentText = text()
    let types = boardTypes(board)
    let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    let hasImage = urls.isEmpty && board.canReadItem(withDataConformingToTypes: [UTType.image.identifier])
    guard shouldReadFiles(urls: urls, hasImage: hasImage, types: types, text: currentText) else {
      done(["text": currentText, "types": types, "files": [[String: Any]]()])
      return
    }
    let imageSpecs: [(Int, UTType)] = urls.isEmpty
      ? (board.pasteboardItems ?? []).enumerated().compactMap { index, item in
        guard let type = preferredImageType(item) else { return nil }
        return (index, type)
      }
      : []
    ioQueue.async {
      let files: [[String: Any]]
      if !urls.isEmpty {
        files = urls.compactMap(entry)
      } else {
        let general = NSPasteboard.general
        let items = general.changeCount == changeCount ? (general.pasteboardItems ?? []) : []
        files = imageSpecs.compactMap { index, type in
          guard index < items.count,
            let data = items[index].data(forType: NSPasteboard.PasteboardType(type.identifier))
          else { return nil }
          return encodeImage(RawImage(type: type, data: data))
        }
      }
      DispatchQueue.main.async {
        done(["text": currentText, "types": types, "files": files])
      }
    }
  }

  /// 一個本機檔案或資料夾（交給 Dart 的格式）：資料夾標記 `directory: true`；超過上限的不讀內容。拖進會話畫面（DropFiles）也用。
  static func entry(_ url: URL) -> [String: Any]? {
    let resolved = url.resolvingSymlinksInPath()
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) else { return nil }
    if isDir.boolValue {
      return ["name": url.lastPathComponent, "type": "", "directory": true]
    }
    let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey])
    guard values?.isRegularFile == true else { return nil }
    let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension)
    let mime = type?.preferredMIMEType ?? "application/octet-stream"
    if (values?.fileSize ?? 0) > limit { return ["name": url.lastPathComponent, "type": mime] }
    guard let data = try? Data(contentsOf: resolved) else { return nil }
    return ["name": url.lastPathComponent, "type": mime, "data": FlutterStandardTypedData(bytes: data)]
  }

  /// 挑選 [NSPasteboardItem] 首選的圖片類型（PNG、JPEG、GIF 優先，其次其他圖片格式，不讀取位元組）。
  fileprivate static func preferredImageType(_ item: NSPasteboardItem) -> UTType? {
    let kept: [UTType] = [.png, .jpeg, .gif]
    let types = item.types.compactMap { UTType($0.rawValue) }
    return types.first(where: { kept.contains($0) }) ?? types.first(where: { $0.conforms(to: .image) })
  }

  /// 從拖放剪貼簿項目取出圖片原始位元組（draggingPasteboard 在 performDragOperation 返回後可能釋放，故拖放圖片於主執行緒取 Data、背景佇列轉 PNG）。
  fileprivate static func rawImage(_ item: NSPasteboardItem) -> RawImage? {
    guard let type = preferredImageType(item),
      let data = item.data(forType: NSPasteboard.PasteboardType(type.identifier))
    else { return nil }
    return RawImage(type: type, data: data)
  }

  /// 將圖片原始位元組整理成上傳格式（PNG、JPEG、GIF 保持原樣，TIFF 等在背景佇列轉成 PNG）。
  fileprivate static func encodeImage(_ raw: RawImage) -> [String: Any]? {
    let kept: [UTType] = [.png, .jpeg, .gif]
    var data = raw.data
    var mime = raw.type.preferredMIMEType ?? "image/png"
    var ext = raw.type.preferredFilenameExtension ?? "png"
    if !kept.contains(raw.type) {
      guard let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else { return nil }
      data = png
      mime = "image/png"
      ext = "png"
    }
    let name = "image.\(ext == "jpeg" ? "jpg" : ext)"
    if data.count > limit { return ["name": name, "type": mime] }
    return ["name": name, "type": mime, "data": FlutterStandardTypedData(bytes: data)]
  }
}

/// 把檔案拖進會話畫面（網頁端 SessionView.tsx 的 onDragEnter…onDrop；Dart 那邊見 lib/platform/drop_files.dart），平台通道
/// `tap-code/drop`。主視窗的 Flutter 畫面上蓋一層 [DropView]：只收拖放，滑鼠事件照常交給 Flutter（hitTest 傳回 nil；AppKit 找拖放
/// 的目標不經 hitTest）。
/// - 拖動中要當下回答收不收（游標的「+」、鬆手後圖示滑回去），不能等 Dart：Dart 把當前顯示、能輸入的會話畫面的範圍與上方的取消區
///   交過來（`zones`，視窗內容左上角起算的點），這裡照它判斷；沒有會話畫面收時（`zones` 是 null）一律不收。
/// - 經過時把位置送過去（`over`，Dart 照同一份範圍顯示提示），離開、結束時送 `leave`；在收得下的地方鬆手時於背景佇列讀好檔案經
///   `drop` 交過去（格式跟 PasteFiles 的 `paste` 一樣，太大的沒有內容，資料夾標記 `directory: true` 供頁面顯示提示）。
/// 收的東西：Finder 拖來的項目；檔案承諾（「照片」、郵件附件這類，先存進暫存資料夾再讀，讀完刪掉）；只有圖片資料的（瀏覽器拖來的圖）。
final class DropFiles: NSObject {
  static let shared = DropFiles()

  private var channel: FlutterMethodChannel?
  fileprivate var zones: (target: NSRect, cancel: NSRect)?
  private let promises = OperationQueue()

  static func register(controller: FlutterViewController) {
    let channel = FlutterMethodChannel(name: "tap-code/drop", binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { call, reply in
      guard call.method == "zones" else {
        reply(FlutterMethodNotImplemented)
        return
      }
      shared.zones = zones(call.arguments)
      reply(nil)
    }
    shared.channel = channel
    let view = DropView(frame: controller.view.bounds)
    view.autoresizingMask = [.width, .height]
    controller.view.addSubview(view)
  }

  private static func zones(_ raw: Any?) -> (target: NSRect, cancel: NSRect)? {
    guard let map = raw as? [String: Any] else { return nil }
    func at(_ key: String) -> CGFloat { CGFloat((map[key] as? NSNumber)?.doubleValue ?? 0) }
    return (
      NSRect(x: at("x"), y: at("y"), width: at("width"), height: at("height")),
      NSRect(x: at("cancelX"), y: at("cancelY"), width: at("cancelWidth"), height: at("cancelHeight"))
    )
  }

  /// 在 [point] 鬆手收不收：在會話畫面上、不在取消區（取消區含邊線，跟 lib/logic/drop_zone.dart 的 phaseAt 一樣）。
  fileprivate func accepts(_ point: NSPoint) -> Bool {
    guard let zones, zones.target.contains(point) else { return false }
    let cancel = zones.cancel
    let inCancel = point.x >= cancel.minX && point.x <= cancel.maxX && point.y >= cancel.minY && point.y <= cancel.maxY
    return !inCancel
  }

  fileprivate func over(_ point: NSPoint) {
    guard zones != nil else { return }
    channel?.invokeMethod("over", arguments: ["x": point.x, "y": point.y])
  }

  fileprivate func leave() {
    channel?.invokeMethod("leave", arguments: nil)
  }

  fileprivate func drop(_ point: NSPoint, _ info: NSDraggingInfo) {
    read(info) { [weak self] files in
      guard !files.isEmpty else { return }
      self?.channel?.invokeMethod("drop", arguments: ["x": point.x, "y": point.y, "text": "", "files": files])
    }
  }

  /// 讀出拖進來的檔案：檔案網址、檔案承諾、只有圖片資料的，依序排好交給 [done]（在主執行緒）。
  fileprivate func read(_ info: NSDraggingInfo, done: @escaping ([[String: Any]]) -> Void) {
    read(board: info.draggingPasteboard, receivers: receivers(info), done: done)
  }

  /// 拖進來的檔案承諾：同一項也有檔案網址時用網址（不另外存一份）。
  private func receivers(_ info: NSDraggingInfo) -> [NSFilePromiseReceiver] {
    var receivers: [NSFilePromiseReceiver] = []
    info.enumerateDraggingItems(
      options: [], for: nil, classes: [NSURL.self, NSFilePromiseReceiver.self],
      searchOptions: [.urlReadingFileURLsOnly: true]
    ) { item, _, _ in
      if let receiver = item.item as? NSFilePromiseReceiver { receivers.append(receiver) }
    }
    return receivers
  }

  fileprivate func read(
    board: NSPasteboard, receivers: [NSFilePromiseReceiver], done: @escaping ([[String: Any]]) -> Void
  ) {
    let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    // 只有圖片資料的：沒有檔案網址、不是檔案承諾的那幾項（主執行緒先取原始位元組，背景佇列做讀檔與轉碼）。
    let promised = Set(NSFilePromiseReceiver.readableDraggedTypes)
    let rawImages = (board.pasteboardItems ?? []).filter { item in
      !item.types.contains(.fileURL) && !item.types.contains { promised.contains($0.rawValue) }
    }.compactMap(PasteFiles.rawImage)
    guard !receivers.isEmpty else {
      PasteFiles.ioQueue.async {
        let files = urls.compactMap(PasteFiles.entry)
        let images = rawImages.compactMap(PasteFiles.encodeImage)
        DispatchQueue.main.async { done(files + images) }
      }
      return
    }
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("tap-code-drop", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var files = [[String: Any]?](repeating: nil, count: urls.count)
    var images = [[String: Any]?](repeating: nil, count: rawImages.count)
    var received: [[String: Any]] = []
    var pendingPromises: [(id: Int, name: String)] = []
    var nextPromiseId = 0
    var finished = false
    let group = DispatchGroup()
    if !urls.isEmpty || !rawImages.isEmpty {
      group.enter()
      PasteFiles.ioQueue.async {
        for (index, url) in urls.enumerated() {
          let item = PasteFiles.entry(url)
          DispatchQueue.main.async {
            if !finished { files[index] = item }
          }
        }
        for (index, raw) in rawImages.enumerated() {
          let item = PasteFiles.encodeImage(raw)
          DispatchQueue.main.async {
            if !finished { images[index] = item }
          }
        }
        DispatchQueue.main.async { group.leave() }
      }
    }
    func finish(timedOut: Bool) {
      guard !finished else { return }
      finished = true
      try? FileManager.default.removeItem(at: folder)
      var promised = received
      if timedOut {
        for pending in pendingPromises {
          promised.append(["name": pending.name, "type": "", "error": "读取拖入的文件超时"])
        }
      }
      pendingPromises.removeAll()
      done(files.compactMap { $0 } + promised + images.compactMap { $0 })
    }
    for receiver in receivers {
      // 一個承諾可能有好幾個檔（每個檔叫一次下面的區塊）。
      let names = receiver.fileNames
      let count = max(receiver.fileTypes.count, names.count, 1)
      var ids: [Int] = []
      for index in 0..<count {
        let id = nextPromiseId
        nextPromiseId += 1
        let name = index < names.count && !names[index].isEmpty ? names[index] : "文件"
        pendingPromises.append((id: id, name: name))
        ids.append(id)
        group.enter()
      }
      receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: promises) { url, error in
        // 在暫存資料夾刪掉之前讀好（讀檔在承諾的佇列上，不卡畫面）。
        let item = error == nil ? PasteFiles.entry(url) : nil
        let failedName = url.lastPathComponent
        DispatchQueue.main.async {
          guard !ids.isEmpty, !finished else { return }
          let id = ids.removeFirst()
          let fallbackName = pendingPromises.first(where: { $0.id == id })?.name ?? "文件"
          pendingPromises.removeAll { $0.id == id }
          if let item {
            received.append(item)
          } else {
            let name = !failedName.isEmpty ? failedName : fallbackName
            received.append(["name": name, "type": "", "error": "无法读取拖入的文件"])
          }
          group.leave()
        }
      }
    }
    group.notify(queue: .main) { finish(timedOut: false) }
    // 來源的 App 一直沒有交出檔案時不無限等：一分鐘後交出已經讀好的檔案，並將尚未兌現的承諾標為逾時供頁面提示。
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { finish(timedOut: true) }
  }
}

/// 蓋在 Flutter 畫面上、只收拖放的一層（見 [DropFiles]）。
final class DropView: NSView {
  private var last: NSPoint?

  override init(frame: NSRect) {
    super.init(frame: frame)
    var types: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff]
    types += NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    registerForDraggedTypes(types)
  }

  required init?(coder: NSCoder) { nil }

  // 滑鼠事件照常交給下面的 Flutter 畫面（拖放的目標 AppKit 另外找，不經這裡）。
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// 視窗內容左上角起算的點（跟 Flutter 的邏輯座標一樣）。
  fileprivate func point(_ info: NSDraggingInfo) -> NSPoint {
    let local = convert(info.draggingLocation, from: nil)
    return NSPoint(x: local.x, y: isFlipped ? local.y : bounds.height - local.y)
  }

  private func update(_ info: NSDraggingInfo) -> NSDragOperation {
    let at = point(info)
    if at != last {
      last = at
      DropFiles.shared.over(at)
    }
    return DropFiles.shared.accepts(at) ? .copy : []
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    last = nil
    return update(sender)
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { update(sender) }

  override func draggingExited(_ sender: NSDraggingInfo?) {
    last = nil
    DropFiles.shared.leave()
  }

  override func draggingEnded(_ sender: NSDraggingInfo) {
    last = nil
    DropFiles.shared.leave()
  }

  override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
    DropFiles.shared.accepts(point(sender))
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    let at = point(sender)
    guard DropFiles.shared.accepts(at) else { return false }
    DropFiles.shared.drop(at, sender)
    return true
  }
}

/// 系統通知（Dart 那邊見 lib/state/desktop_notices.dart、lib/platform/notice_channel.dart），平台通道 `tap-code/notify`，照
/// `macos/Sources/TapCode/Notifier.swift`：Dart 連著後端的通知串流，收到一則交給這裡用 UNUserNotificationCenter 顯示（`show`：同一個
/// 識別碼的取代舊的，等你批准的帶「允许」「拒绝」）；程序坞圖示寫卡在你身上的會話數，換到 App 時拿掉。`permission`、`request` 問、要
/// 通知權限。點擊通知時把視窗叫到前面、交給 Dart 打開那個會話；按下「允许」「拒绝」時不打開視窗，交給 Dart 回應（`tap`）。點通知打開 App
/// 的那一次 Dart 還沒接上：先排著，Dart 用 `take` 一次拿走（跟 AppLinks 一樣）。委派要在 App 啟動完成之前設好（MainFlutterWindow
/// 建好引擎時），點通知打開 App 時系統才交得到。
final class SystemNotices: NSObject, UNUserNotificationCenterDelegate {
  static let shared = SystemNotices()

  /// 通知上的按鈕（識別碼）。
  static let approvalCategory = "approval"
  static let allowAction = "allow"
  static let denyAction = "deny"

  private var channel: FlutterMethodChannel?
  private var waiting: [[String: Any]] = []
  private var ready = false

  static func register(messenger: FlutterBinaryMessenger) {
    let center = UNUserNotificationCenter.current()
    center.delegate = shared
    center.setNotificationCategories([
      UNNotificationCategory(
        identifier: approvalCategory,
        actions: [
          UNNotificationAction(identifier: allowAction, title: "允许", options: []),
          UNNotificationAction(identifier: denyAction, title: "拒绝", options: [.destructive]),
        ],
        intentIdentifiers: [], options: []),
    ])
    let channel = FlutterMethodChannel(name: "tap-code/notify", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, reply in shared.handle(call, reply) }
    shared.channel = channel
    // 換到 App：程序坞圖示上的數字是通知帶來的，使用者已看到 App，拿掉，下一則通知再寫（跟舊的托管 App 一樣）。
    NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { _ in NSApp.dockTile.badgeLabel = nil }
  }

  private func handle(_ call: FlutterMethodCall, _ reply: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let center = UNUserNotificationCenter.current()
    switch call.method {
    case "take":
      ready = true
      reply(waiting)
      waiting.removeAll()
    case "permission":
      center.getNotificationSettings { settings in
        let status = Self.permission(settings.authorizationStatus)
        DispatchQueue.main.async { reply(status) }
      }
    case "request":
      center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
        center.getNotificationSettings { settings in
          let status = Self.permission(settings.authorizationStatus)
          DispatchQueue.main.async { reply(status) }
        }
      }
    case "show":
      if let badge = args["badge"] as? Int {
        NSApp.dockTile.badgeLabel = badge > 0 ? "\(badge)" : nil
      }
      let content = UNMutableNotificationContent()
      content.title = args["title"] as? String ?? ""
      content.body = args["body"] as? String ?? ""
      content.sound = .default
      content.userInfo = args["info"] as? [String: String] ?? [:]
      let id = args["id"] as? String ?? UUID().uuidString
      content.threadIdentifier = id
      if args["actions"] as? Bool == true { content.categoryIdentifier = Self.approvalCategory }
      center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
        DispatchQueue.main.async { reply(error?.localizedDescription) }
      }
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  /// 權限照網頁的寫法：default（還沒問過）、denied、granted（「提供時不打擾」也算）。
  private static func permission(_ status: UNAuthorizationStatus) -> String {
    switch status {
    case .notDetermined: return "default"
    case .denied: return "denied"
    default: return "granted"
    }
  }

  /// 點擊通知、按下按鈕（測試時 DebugHooks 也從這裡走）：點通知時把視窗叫到前面；都交給 Dart（還沒接上就先排著）。
  func respond(_ content: UNNotificationContent, action: String) {
    let name: String
    switch action {
    case Self.allowAction: name = "allow"
    case Self.denyAction: name = "deny"
    case UNNotificationDefaultActionIdentifier: name = "open"
    default: return
    }
    if name == "open" {
      NSApp.activate(ignoringOtherApps: true)
      if let window = NSApp.windows.first(where: { $0 is MainFlutterWindow }) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
      }
    }
    let tap: [String: Any] = [
      "action": name, "title": content.title,
      "info": content.userInfo.reduce(into: [String: String]()) { info, entry in
        if let key = entry.key as? String, let value = entry.value as? String { info[key] = value }
      },
    ]
    if ready, let channel {
      channel.invokeMethod("tap", arguments: tap)
    } else {
      waiting.append(tap)
    }
  }

  // MARK: UNUserNotificationCenterDelegate

  /// App 在前景時也顯示（後端只在 App 不在眼前時才送；設定裡的「测试通知」是在前景時按的）。
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .list, .sound])
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let content = response.notification.request.content
    let action = response.actionIdentifier
    DispatchQueue.main.async {
      self.respond(content, action: action)
      completionHandler()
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

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "tap-code/speech", binaryMessenger: messenger)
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
