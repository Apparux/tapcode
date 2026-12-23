import Cocoa
import FlutterMacOS
import UserNotifications

/// 主視窗：第一次打開內容 1280×860、置中，最小 720×520，標題「Tap Code」（與 Configs/AppInfo.xcconfig 的 PRODUCT_NAME 一致），
/// 不併成分頁；位置與大小記在 "Main"，下次打開照上次的。寬度不到 768 時頁面換成手機版的排法（跟網頁端一樣）。
class MainFlutterWindow: NSWindow {
  private var localService: LocalService?
  private var selfUpdater: SelfUpdater?
  private var windowChrome: WindowChrome?
  fileprivate var lastLeftMouseDown: NSEvent?
  /// 視窗標題。FlutterAppDelegate 在 applicationWillFinishLaunching 會把它換成 App 的名稱（CFBundleDisplayName），
  /// AppDelegate 在那之後設為固定標題。
  static let fixedTitle = "Tap Code"

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    styleMask.insert(.fullSizeContentView)
    titlebarAppearsTransparent = true
    titleVisibility = .hidden
    isMovableByWindowBackground = false
    WindowChrome.applyCachedAppearance(to: self)
    // 設 contentViewController 會照它的頁面改視窗大小：先設好視窗樣式與控制器，再照記下的或預設的大小擺。
    self.contentViewController = flutterViewController
    title = Self.fixedTitle
    minSize = NSSize(width: 720, height: 520)
    tabbingMode = .disallowed
    if !setFrameUsingName("Main") {
      setContentSize(NSSize(width: 1280, height: 860))
      center()
    }
    setFrameAutosaveName("Main")

    // 先登記網址（點通知打開的 tapcode://）：冷啟動時 application(_:open:) 照登記的順序交給各外掛，排在最前面才一定看得到。
    AppLinks.register(with: flutterViewController.registrar(forPlugin: "TapCodeAppLinks"))
    RegisterGeneratedPlugins(registry: flutterViewController)
    localService = LocalService(messenger: flutterViewController.engine.binaryMessenger)
    selfUpdater = SelfUpdater(messenger: flutterViewController.engine.binaryMessenger)
    // 自更新重啟後寫入目前建置號供 tap-code-updater 確認新版已啟動並存活。
    SelfUpdater.recordLaunchedBuild()
    windowChrome = WindowChrome(window: self, messenger: flutterViewController.engine.binaryMessenger)
    // 在輸入卡貼上截圖或檔案（AppDelegate.swift 的 PasteFiles）。
    PasteFiles.register(messenger: flutterViewController.engine.binaryMessenger)
    // 把檔案拖進會話畫面（AppDelegate.swift 的 DropFiles）。
    DropFiles.register(controller: flutterViewController)
    // 系統通知（AppDelegate.swift 的 SystemNotices）：委派要在 App 啟動完成之前設好，點通知打開 App 時才交得到。
    SystemNotices.register(messenger: flutterViewController.engine.binaryMessenger)
    // 朗讀指紋（AppDelegate.swift 的 Speech）。
    Speech.register(messenger: flutterViewController.engine.binaryMessenger)
    #if DEBUG
      DebugHooks.attach(window: self, controller: flutterViewController)
    #endif

    super.awakeFromNib()
  }

  override func sendEvent(_ event: NSEvent) {
    switch event.type {
    case .leftMouseDown:
      lastLeftMouseDown = event
    case .leftMouseUp:
      lastLeftMouseDown = nil
    default:
      break
    }
    super.sendEvent(event)
  }
}

/// 視窗頂端與主題整合：將紅黃綠標準視窗按鈕垂直置中於應用頂列並回報按鈕區域、全螢幕狀態與系統雙擊間隔，處理頂列空白處拖動視窗
/// （結束後補送放開事件予 Flutter）、依系統偏好雙擊縮放或最小化，並同步與快取視窗深淺及不透明底色。
final class WindowChrome {
  private static let cachedDarkKey = "TapCodeWindowDark"
  private static let cachedBgKey = "TapCodeWindowBg"
  private static let defaultTargetCenterY = 23.0

  private struct Metrics: Equatable {
    let leading: Double
    let height: Double
    let centerY: Double
    let fullScreen: Bool
    let doubleClickIntervalMs: Int

    var dictionary: [String: Any] {
      [
        "leading": leading,
        "height": height,
        "centerY": centerY,
        "fullScreen": fullScreen,
        "doubleClickIntervalMs": doubleClickIntervalMs,
      ]
    }
  }

  private weak var window: MainFlutterWindow?
  private let channel: FlutterMethodChannel
  private var observers: [NSObjectProtocol] = []
  private var titlebarObservers: [NSObjectProtocol] = []
  private weak var observedTitlebarView: NSView?
  private weak var observedCloseButton: NSView?
  private var isLayingOutButtons = false
  private var pendingAsyncLayout = false
  private var targetCenterY: Double = WindowChrome.defaultTargetCenterY
  private var lastReported: Metrics?

  static func applyCachedAppearance(to window: NSWindow) {
    let defaults = UserDefaults.standard
    if defaults.object(forKey: cachedDarkKey) != nil {
      let dark = defaults.bool(forKey: cachedDarkKey)
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }
    if let number = defaults.object(forKey: cachedBgKey) as? NSNumber {
      window.backgroundColor = opaqueColor(argb: number.int64Value)
    }
  }

  private static func opaqueColor(argb: Int64) -> NSColor {
    let raw = UInt32(truncatingIfNeeded: argb)
    let r = CGFloat((raw >> 16) & 0xFF) / 255.0
    let g = CGFloat((raw >> 8) & 0xFF) / 255.0
    let b = CGFloat(raw & 0xFF) / 255.0
    return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
  }

  init(window: MainFlutterWindow, messenger: FlutterBinaryMessenger) {
    self.window = window
    self.channel = FlutterMethodChannel(name: "tap-code/window-chrome", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    let names: [Notification.Name] = [
      NSWindow.didBecomeKeyNotification,
      NSWindow.willEnterFullScreenNotification,
      NSWindow.didEnterFullScreenNotification,
      NSWindow.willExitFullScreenNotification,
      NSWindow.didExitFullScreenNotification,
      NSWindow.didResizeNotification,
      NSWindow.didChangeScreenNotification,
    ]
    for name in names {
      let token = NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
        [weak self] notification in
        self?.notifyIfChanged()
        if notification.name == NSWindow.didEnterFullScreenNotification
          || notification.name == NSWindow.didExitFullScreenNotification
        {
          DispatchQueue.main.async { [weak self] in
            self?.notifyIfChanged()
          }
        }
      }
      observers.append(token)
    }
    layoutTrafficLights()
    DispatchQueue.main.async { [weak self] in
      self?.notifyIfChanged()
    }
  }

  deinit {
    for token in observers {
      NotificationCenter.default.removeObserver(token)
    }
    for token in titlebarObservers {
      NotificationCenter.default.removeObserver(token)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "state":
      let metrics = currentMetrics()
      lastReported = metrics
      result(metrics.dictionary)
    case "startDrag":
      startDrag()
      result(nil)
    case "doubleClick":
      doubleClick()
      result(nil)
    case "appearance":
      let args = call.arguments as? [String: Any] ?? [:]
      let dark = args["dark"] as? Bool ?? true
      let colorNumber = args["color"] as? NSNumber
      let centerNumber = args["centerY"] as? NSNumber
      applyAppearance(dark: dark, argb: colorNumber?.int64Value, centerY: centerNumber?.doubleValue)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func notifyIfChanged() {
    let metrics = currentMetrics()
    guard metrics != lastReported else { return }
    lastReported = metrics
    channel.invokeMethod("changed", arguments: metrics.dictionary)
  }

  private static func currentDoubleClickIntervalMs() -> Int {
    max(100, Int((NSEvent.doubleClickInterval * 1000.0).rounded()))
  }

  /// 將標準紅黃綠視窗按鈕垂直置中於應用頂列（距視窗上緣 `targetCenterY`），並加高標題列容器使懸停追蹤區完整涵蓋按鈕。
  private func layoutTrafficLights() {
    guard !isLayingOutButtons,
      let window = self.window,
      !window.styleMask.contains(.fullScreen),
      let closeButton = window.standardWindowButton(.closeButton),
      let titlebarView = closeButton.superview
    else { return }

    observeTitlebarIfNeeded(titlebarView: titlebarView, closeButton: closeButton)

    isLayingOutButtons = true
    defer { isLayingOutButtons = false }

    let clampedCenterY = min(max(targetCenterY, 14.0), 40.0)
    let barHeight = CGFloat(max(28.0, ceil(clampedCenterY * 2.0)))
    let frameSize = window.frame.size
    guard frameSize.width > 0, frameSize.height >= barHeight else { return }

    let barRectInWindow = NSRect(
      x: 0,
      y: frameSize.height - barHeight,
      width: frameSize.width,
      height: barHeight
    )
    let themeFrame = window.contentView?.superview
    if let container = titlebarView.superview,
      container !== themeFrame,
      let containerParent = container.superview
    {
      let wanted = containerParent.convert(barRectInWindow, from: nil)
      if abs(container.frame.origin.y - wanted.origin.y) > 0.5
        || abs(container.frame.height - wanted.height) > 0.5
        || abs(container.frame.width - wanted.width) > 0.5
      {
        container.frame = wanted
      }
    }
    if let tbParent = titlebarView.superview {
      let wanted = tbParent.convert(barRectInWindow, from: nil)
      if abs(titlebarView.frame.origin.y - wanted.origin.y) > 0.5
        || abs(titlebarView.frame.height - wanted.height) > 0.5
        || abs(titlebarView.frame.width - wanted.width) > 0.5
      {
        titlebarView.frame = wanted
      }
    }

    let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    var moved = false
    for type in types {
      guard let button = window.standardWindowButton(type),
        let parent = button.superview
      else { continue }
      let rectInWindow = button.convert(button.bounds, to: nil)
      if rectInWindow.width <= 0 || rectInWindow.height <= 0 { continue }
      let targetMinY = frameSize.height - CGFloat(clampedCenterY) - rectInWindow.height / 2.0
      let wantedInWindow = NSRect(
        x: rectInWindow.origin.x,
        y: targetMinY,
        width: rectInWindow.width,
        height: rectInWindow.height
      )
      let wantedFrame = parent.convert(wantedInWindow, from: nil)
      if abs(button.frame.origin.x - wantedFrame.origin.x) > 0.25
        || abs(button.frame.origin.y - wantedFrame.origin.y) > 0.25
      {
        button.setFrameOrigin(wantedFrame.origin)
        button.updateTrackingAreas()
        moved = true
      }
    }
    if moved {
      titlebarView.updateTrackingAreas()
      titlebarView.needsDisplay = true
    }
  }

  private func observeTitlebarIfNeeded(titlebarView: NSView, closeButton: NSView) {
    if observedTitlebarView === titlebarView && observedCloseButton === closeButton {
      return
    }
    for token in titlebarObservers {
      NotificationCenter.default.removeObserver(token)
    }
    titlebarObservers.removeAll()
    observedTitlebarView = titlebarView
    observedCloseButton = closeButton

    for view in [titlebarView, closeButton] {
      view.postsFrameChangedNotifications = true
      let token = NotificationCenter.default.addObserver(
        forName: NSView.frameDidChangeNotification,
        object: view,
        queue: .main
      ) { [weak self] _ in
        guard let self = self, !self.isLayingOutButtons, !self.pendingAsyncLayout else { return }
        self.pendingAsyncLayout = true
        DispatchQueue.main.async { [weak self] in
          guard let self = self else { return }
          self.pendingAsyncLayout = false
          self.notifyIfChanged()
        }
      }
      titlebarObservers.append(token)
    }
  }

  private func currentMetrics() -> Metrics {
    let intervalMs = Self.currentDoubleClickIntervalMs()
    guard let window = self.window else {
      return Metrics(leading: 0, height: 0, centerY: 0, fullScreen: false, doubleClickIntervalMs: intervalMs)
    }
    if window.styleMask.contains(.fullScreen) {
      return Metrics(leading: 0, height: 0, centerY: 0, fullScreen: true, doubleClickIntervalMs: intervalMs)
    }
    layoutTrafficLights()
    let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    var unionRect: NSRect?
    for type in types {
      guard let button = window.standardWindowButton(type), !button.isHidden else { continue }
      let rect = button.convert(button.bounds, to: nil)
      if rect.width <= 0 || rect.height <= 0 { continue }
      unionRect = unionRect.map { $0.union(rect) } ?? rect
    }
    guard let rect = unionRect else {
      return Metrics(leading: 0, height: 0, centerY: 0, fullScreen: false, doubleClickIntervalMs: intervalMs)
    }
    let minX = max(0, Double(rect.minX))
    let maxX = max(0, Double(rect.maxX))
    let leading = ceil(maxX + max(6.0, minX))
    let frameHeight = Double(window.frame.height)
    let top = max(0, frameHeight - Double(rect.maxY))
    let bottom = max(0, frameHeight - Double(rect.minY))
    let centerY = ((top + bottom) / 2.0 * 10.0).rounded() / 10.0
    let layoutTop = max(0, frameHeight - Double(window.contentLayoutRect.maxY))
    let height = ceil(max(layoutTop, bottom + top))
    return Metrics(
      leading: leading,
      height: height,
      centerY: centerY,
      fullScreen: false,
      doubleClickIntervalMs: intervalMs
    )
  }

  private func startDrag() {
    guard let window = self.window, !window.styleMask.contains(.fullScreen) else { return }
    // 快速甩動時 leftMouseUp 可能早於平台通道抵達；左鍵未按著時不啟動拖動，亦不合成按下事件。
    guard (NSEvent.pressedMouseButtons & 1) != 0,
      let downEvent = window.lastLeftMouseDown
    else {
      window.lastLeftMouseDown = nil
      return
    }
    window.lastLeftMouseDown = nil
    window.performDrag(with: downEvent)
    // performDrag 由視窗伺服器接管拖動迴圈，結束時常吞掉 leftMouseUp；補送放開事件使 Flutter 指標狀態歸位。
    if (NSEvent.pressedMouseButtons & 1) == 0 {
      synthesizeLeftMouseUp(in: window, eventNumber: downEvent.eventNumber)
    }
  }

  private func synthesizeLeftMouseUp(in window: NSWindow, eventNumber: Int) {
    guard let rootView = window.contentViewController?.view else { return }
    let targetView = Self.findFlutterView(in: rootView) ?? rootView
    let location = window.mouseLocationOutsideOfEventStream
    guard
      let upEvent = NSEvent.mouseEvent(
        with: .leftMouseUp,
        location: location,
        modifierFlags: NSEvent.modifierFlags,
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber,
        context: nil,
        eventNumber: eventNumber,
        clickCount: 1,
        pressure: 0.0
      )
    else { return }
    targetView.mouseUp(with: upEvent)
  }

  private static func findFlutterView(in view: NSView) -> NSView? {
    if String(describing: type(of: view)) == "FlutterView" { return view }
    for child in view.subviews {
      if let found = findFlutterView(in: child) { return found }
    }
    return nil
  }

  private func doubleClick() {
    guard let window = self.window, !window.styleMask.contains(.fullScreen) else { return }
    let defaults = UserDefaults.standard
    if let rawAction = defaults.string(forKey: "AppleActionOnDoubleClick") {
      let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      switch action {
      case "none", "false", "0":
        return
      case "minimize":
        if window.styleMask.contains(.miniaturizable) {
          window.performMiniaturize(nil)
        }
      default:
        if window.styleMask.contains(.resizable) {
          window.performZoom(nil)
        }
      }
      return
    }
    if defaults.object(forKey: "AppleMiniaturizeOnDoubleClick") != nil,
      defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick")
    {
      if window.styleMask.contains(.miniaturizable) {
        window.performMiniaturize(nil)
      }
      return
    }
    if window.styleMask.contains(.resizable) {
      window.performZoom(nil)
    }
  }

  private func applyAppearance(dark: Bool, argb: Int64?, centerY: Double?) {
    guard let window = self.window else { return }
    let defaults = UserDefaults.standard
    if defaults.object(forKey: Self.cachedDarkKey) == nil || defaults.bool(forKey: Self.cachedDarkKey) != dark {
      defaults.set(dark, forKey: Self.cachedDarkKey)
    }
    let targetName: NSAppearance.Name = dark ? .darkAqua : .aqua
    if window.appearance?.name != targetName {
      window.appearance = NSAppearance(named: targetName)
    }
    if let argb = argb {
      if (defaults.object(forKey: Self.cachedBgKey) as? NSNumber)?.int64Value != argb {
        defaults.set(NSNumber(value: argb), forKey: Self.cachedBgKey)
      }
      window.backgroundColor = Self.opaqueColor(argb: argb)
    }
    if let centerY = centerY, centerY > 0, abs(centerY - targetCenterY) > 0.1 {
      targetCenterY = centerY
    }
    notifyIfChanged()
  }
}

#if DEBUG
  /// 只在 debug 版（`flutter test integration_test/… -d macos` 跑的那一版；發佈版沒有這段）：SSH 看不到畫面、送不了按鍵，
  /// 讓驗收的測試（integration_test/macos_desktop_test.dart）問視窗與選單的樣子、改視窗大小，並經 AppKit 送按鍵事件：
  /// 合成 NSEvent 照實際按鍵的順序送（選單的快捷鍵、FlutterViewController 的 performKeyEquivalent、文字輸入外掛都走到），
  /// 不是只在 Flutter 裡模擬（見 [dispatch]）。
  enum DebugHooks {
    private static var channels: [FlutterMethodChannel] = []
    /// 上一次按鍵每個事件走了哪條路（事件種類:post／view／menu／send），找問題用。
    private static var trace = ""

    static func attach(window: NSWindow, controller: FlutterViewController) {
      let channel = FlutterMethodChannel(name: "tap-code/debug", binaryMessenger: controller.engine.binaryMessenger)
      channel.setMethodCallHandler { call, result in
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "window":
          let content = window.contentView?.bounds.size ?? window.contentLayoutRect.size
          result([
            "title": window.title,
            "width": content.width,
            "height": content.height,
            "minWidth": window.minSize.width,
            "minHeight": window.minSize.height,
            "tabbing": window.tabbingMode == .disallowed,
            "autosave": window.frameAutosaveName,
            "scale": window.backingScaleFactor,
            "key": window.isKeyWindow,
            "fullSizeContentView": window.styleMask.contains(.fullSizeContentView),
            "titleVisibilityHidden": window.titleVisibility == .hidden,
            "titlebarTransparent": window.titlebarAppearsTransparent,
            "responder": window.firstResponder.map { String(describing: type(of: $0)) } ?? "",
            "menus": (NSApp.mainMenu?.items ?? []).map { item -> [String] in
              let menu = item.submenu
              return [menu?.title ?? item.title]
                + (menu?.items ?? []).map { $0.isSeparatorItem ? "-" : shortcut($0) }
            },
          ])
        case "app":
          // App 的名稱（SSH 看不到 Finder 與程序坞）：.app 的檔名、Info.plist 的兩個名稱、執行檔，Finder 照
          // LaunchServices 顯示的名稱，與程序坞、强制退出列出的名稱。
          let bundle = Bundle.main
          let names: [String: String] = [
            "bundle": bundle.bundleURL.lastPathComponent,
            "bundleName": bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "",
            "displayName": bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "",
            "executable": bundle.executableURL?.lastPathComponent ?? "",
            "finderName": FileManager.default.displayName(atPath: bundle.bundlePath),
            "runningName": NSRunningApplication.current.localizedName ?? "",
          ]
          result(names)
        case "resize":
          let width = args["width"] as? Double ?? 1280
          let height = args["height"] as? Double ?? 860
          window.setContentSize(NSSize(width: width, height: height))
          result(nil)
        case "key":
          focusFlutter(window, controller)
          post(
            window: window, code: UInt16(args["code"] as? Int ?? 0), chars: args["chars"] as? String ?? "",
            plain: args["plain"] as? String ?? "", mods: args["mods"] as? [String] ?? [])
          result(trace)
        case "menu":
          // 點選單列的一項（「编辑 → 粘贴」這類）：照選單項目的動作交給第一回應者，跟滑鼠點一樣（不經按鍵）。
          focusFlutter(window, controller)
          result(performMenu(args["title"] as? String ?? "", in: window))
        case "click":
          // 在網頁框（WKWebView）裡點一下：Flutter 的測試手勢送不到平台的框（macOS 的滑鼠事件直接交給 WKWebView）。
          let x = args["x"] as? Double ?? 0
          let y = args["y"] as? Double ?? 0
          result(click(window: window, x: x, y: y))
        case "drop":
          // 把檔案拖進會話畫面（AppDelegate.swift 的 DropFiles）：SSH 叫不出真的滑鼠拖放，照拖放的順序直接問蓋在畫面上的那一層：
          // [points] 每一點經過一次（[enter] 時第一點是進來），[end] 是 drop（在最後一點鬆手）、exit（離開）或 hold（停在那裡，
          // 下一次接著拖）。檔案放在只給這次用的剪貼簿，不動使用者的剪貼簿。傳回每一步的回答（copy、none，鬆手時 dropped、refused）。
          let paths = args["paths"] as? [String] ?? []
          let points = (args["points"] as? [[Double]] ?? []).map { NSPoint(x: $0[0], y: $0[1]) }
          result(
            fakeDrop(
              window: window, controller: controller, paths: paths, points: points,
              enter: args["enter"] as? Bool ?? true, end: args["end"] as? String ?? "drop"))
        case "tipStyle":
          // 系統的提示（NSView.toolTip，網頁端 title 在 Mac 上的樣子）用的字型與延遲：跟 App 自己畫的說明（ui/title_tip.dart）
          // 對照。SSH 叫起的 App 不在前景、沒有實體滑鼠事件，系統的提示不會彈出（NSApp.sendEvent 只送給這個
          // 程序的 CGEvent、工作階段的 CGEvent，加上 allowsToolTipsWhenApplicationIsInactive），只能問設定。
          result(tipStyle())
        case "notices":
          // 系統通知（AppDelegate.swift 的 SystemNotices）：SSH 無法截取螢幕、點不到通知，問通知中心裡這個 App 的通知、權限與
          // 程序坞圖示上的數字。
          UNUserNotificationCenter.current().getNotificationSettings { settings in
            UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
              let list = delivered.sorted { $0.date < $1.date }.map { notice -> [String: Any] in
                let content = notice.request.content
                return [
                  "id": notice.request.identifier, "title": content.title, "body": content.body,
                  "category": content.categoryIdentifier,
                  "info": content.userInfo.reduce(into: [String: String]()) { info, entry in
                    if let key = entry.key as? String, let value = entry.value as? String { info[key] = value }
                  },
                ]
              }
              DispatchQueue.main.async {
                result([
                  "status": settings.authorizationStatus.rawValue, "alert": settings.alertSetting.rawValue,
                  "delivered": list, "badge": NSApp.dockTile.badgeLabel ?? "",
                ])
              }
            }
          }
        case "noticeProvisional":
          // 測試用的「提供時不打擾」權限：不跳出要權限的提示（SSH 按不到「允许」），通知直接進通知中心。真的要權限見設定的
          // 「系统通知」（request）。
          UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge, .provisional]) {
            granted, error in
            DispatchQueue.main.async { result(granted ? "granted" : (error?.localizedDescription ?? "denied")) }
          }
        case "noticeRespond":
          // 點通知中心裡的一則（[action] 是 open、allow、deny），跟真的點走同一條路（SystemNotices.respond）。
          let id = args["id"] as? String ?? ""
          let action = switch args["action"] as? String ?? "" {
          case "allow": SystemNotices.allowAction
          case "deny": SystemNotices.denyAction
          default: UNNotificationDefaultActionIdentifier
          }
          UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            DispatchQueue.main.async {
              guard let notice = delivered.first(where: { $0.request.identifier == id }) else { return result(false) }
              SystemNotices.shared.respond(notice.request.content, action: action)
              result(true)
            }
          }
        case "noticeClear":
          // 測試做完：清掉這個 App 留在通知中心的通知與程序坞圖示上的數字。
          UNUserNotificationCenter.current().removeAllDeliveredNotifications()
          NSApp.dockTile.badgeLabel = nil
          result(nil)
        case "hide":
          // 隱藏 App（⌘H）：Flutter 的生命週期變成 hidden，工作區報給後端不在眼前（後端才送通知）。
          NSApp.hide(nil)
          result(nil)
        case "active":
          result(["active": NSApp.isActive, "hidden": NSApp.isHidden, "key": window.isKeyWindow])
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      channels.append(channel)
    }

    /// 實際按鍵之前使用者一定點過視窗，AppKit 那時把點到的 FlutterView 設成第一回應者；測試的點擊只在 Flutter 裡模擬、
    /// 沒有經過 AppKit，第一回應者還是視窗本身，按鍵沒有人收：照實際的情況先設好（文字輸入外掛當第一回應者時不動）。
    private static func focusFlutter(_ window: NSWindow, _ controller: FlutterViewController) {
      if let responder = window.firstResponder as? NSView, responder.isDescendant(of: controller.view) { return }
      if let view = flutterView(in: controller.view) { window.makeFirstResponder(view) }
    }

    private static func flutterView(in view: NSView) -> NSView? {
      if String(describing: type(of: view)) == "FlutterView" { return view }
      for child in view.subviews {
        if let found = flutterView(in: child) { return found }
      }
      return nil
    }

    /// 滑鼠在 ([x], [y]) 按下、放開（視窗內容的左上角起算的點，跟 Flutter 的邏輯座標一樣）：找出那一點最上面的 view
    /// （網頁框是 WKWebView 的子 view），直接交給它。SSH 叫起來的 App 不在前景、視窗不是 key window，NSWindow.sendEvent 的
    /// 第一下只會讓視窗變成 key，不交給 view。傳回收到的 view 的類別（找問題用）。
    private static func click(window: NSWindow, x: Double, y: Double) -> String {
      guard let content = window.contentView else { return "" }
      let local = NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y)
      let inWindow = content.convert(local, to: nil)
      // hitTest 收的是上一層的座標。
      let inSuper = content.superview?.convert(inWindow, from: nil) ?? inWindow
      guard let target = content.hitTest(inSuper) else { return "" }
      let time = ProcessInfo.processInfo.systemUptime
      let types: [NSEvent.EventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp]
      for type in types {
        guard
          let event = NSEvent.mouseEvent(
            with: type, location: inWindow, modifierFlags: [], timestamp: time, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1,
            pressure: type == .leftMouseDown ? 1 : 0)
        else { continue }
        switch type {
        case .mouseMoved: target.mouseMoved(with: event)
        case .leftMouseDown: target.mouseDown(with: event)
        default: target.mouseUp(with: event)
        }
      }
      return String(describing: Swift.type(of: target))
    }

    /// 照拖放的順序問 [DropView]（見上面的 "drop"）：[points] 是視窗內容左上角起算的點（跟 Flutter 的邏輯座標一樣）。
    private static func fakeDrop(
      window: NSWindow, controller: FlutterViewController, paths: [String], points: [NSPoint], enter: Bool, end: String
    ) -> [String] {
      guard let view = controller.view.subviews.compactMap({ $0 as? DropView }).first, let content = window.contentView
      else { return ["no-view"] }
      let board = NSPasteboard(name: NSPasteboard.Name("com.tap-code.drop-test"))
      board.clearContents()
      board.writeObjects(paths.map { URL(fileURLWithPath: $0) as NSURL })
      func info(_ point: NSPoint) -> FakeDrag {
        let local = NSPoint(x: point.x, y: content.isFlipped ? point.y : content.bounds.height - point.y)
        return FakeDrag(window: window, board: board, location: content.convert(local, to: nil))
      }
      var answers: [String] = []
      for (index, point) in points.enumerated() {
        let operation = index == 0 && enter ? view.draggingEntered(info(point)) : view.draggingUpdated(info(point))
        answers.append(operation.contains(.copy) ? "copy" : "none")
      }
      guard let last = points.last else { return answers }
      switch end {
      case "exit":
        view.draggingExited(info(last))
      case "drop":
        let release = info(last)
        let dropped = view.prepareForDragOperation(release) && view.performDragOperation(release)
        answers.append(dropped ? "dropped" : "refused")
        view.draggingEnded(release)
      default:
        // 停在那裡：剪貼簿留著，下一次接著拖。
        return answers
      }
      board.releaseGlobally()
      return answers
    }

    /// 測試用的拖放資訊（NSDraggingInfo）：只有位置與剪貼簿是真的，其他照預設回答。
    private final class FakeDrag: NSObject, NSDraggingInfo {
      init(window: NSWindow, board: NSPasteboard, location: NSPoint) {
        draggingDestinationWindow = window
        draggingPasteboard = board
        draggingLocation = location
      }

      let draggingDestinationWindow: NSWindow?
      let draggingPasteboard: NSPasteboard
      let draggingLocation: NSPoint
      var draggingSourceOperationMask: NSDragOperation { .copy }
      var draggedImageLocation: NSPoint { draggingLocation }
      var draggedImage: NSImage? { nil }
      var draggingSource: Any? { nil }
      var draggingSequenceNumber: Int { 1 }
      func slideDraggedImage(to screenPoint: NSPoint) {}
      var draggingFormation: NSDraggingFormation = .default
      var animatesToDestination = false
      var numberOfValidItemsForDrop = 1
      func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
      ) {}
      var springLoadingHighlight: NSSpringLoadingHighlight { .none }
      func resetSpringLoading() {}
    }

    /// 系統的提示用的字型（NSFont.toolTipsFont）與第一次浮出前的延遲：使用者自己設過（defaults 的 NSInitialToolTipDelay，
    /// 毫秒）就照它，沒設時問 NSToolTipManager（私有的類別，問得到才回；只在 debug 版）。
    private static func tipStyle() -> [String: Any] {
      let font = NSFont.toolTipsFont(ofSize: 0)
      var style: [String: Any] = [
        "font": font.fontName,
        "family": font.familyName ?? "",
        "fontSize": font.pointSize,
        "userDelay": UserDefaults.standard.object(forKey: "NSInitialToolTipDelay") ?? NSNull(),
      ]
      // NSToolTipManager（私有）：+sharedToolTipManager 拿到那一份，名稱裡有 delay、回傳 double 的讀出來（秒）。
      let sharedSelector = NSSelectorFromString("sharedToolTipManager")
      if let managerClass = NSClassFromString("NSToolTipManager"),
        let sharedMethod = class_getClassMethod(managerClass, sharedSelector)
      {
        typealias Shared = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        let shared = unsafeBitCast(method_getImplementation(sharedMethod), to: Shared.self)
        if let manager = shared(managerClass, sharedSelector)?.takeUnretainedValue(),
          let instanceClass = object_getClass(manager)
        {
          // 名稱裡有 delay、不帶參數、回傳 double 的都讀出來（版本不同名稱可能不同）。
          var count: UInt32 = 0
          if let methods = class_copyMethodList(instanceClass, &count) {
            var delays: [String: Double] = [:]
            for index in 0..<Int(count) {
              let method = methods[index]
              let selector = method_getName(method)
              let name = NSStringFromSelector(selector)
              guard name.lowercased().contains("delay"), !name.contains(":"),
                let encoding = method_getTypeEncoding(method), String(cString: encoding).hasPrefix("d")
              else { continue }
              typealias Getter = @convention(c) (AnyObject, Selector) -> Double
              delays[name] = unsafeBitCast(method_getImplementation(method), to: Getter.self)(manager, selector)
            }
            free(methods)
            // 沒有這種方法時看成員變數（double 或 float，名稱裡有 delay）。
            var ivarCount: UInt32 = 0
            if let ivars = class_copyIvarList(instanceClass, &ivarCount) {
              let base = Unmanaged.passUnretained(manager).toOpaque()
              for index in 0..<Int(ivarCount) {
                let ivar = ivars[index]
                guard let rawName = ivar_getName(ivar), let rawType = ivar_getTypeEncoding(ivar) else { continue }
                let name = String(cString: rawName)
                let kind = String(cString: rawType)
                guard name.lowercased().contains("delay") else { continue }
                let at = base.advanced(by: ivar_getOffset(ivar))
                switch kind {
                case "d": delays[name] = at.load(as: Double.self)
                case "f": delays[name] = Double(at.load(as: Float.self))
                default: delays[name + ":" + kind] = -1
                }
              }
              free(ivars)
            }
            style["delays"] = delays
          }
        }
      }
      return style
    }

    /// 照名稱找到選單列裡的一項，照視窗在前景時的樣子交給視窗的第一回應者：先問它能不能按（選單變灰的檢查），能按才送出
    /// 那一項的動作。SSH 叫起的 App 視窗不是 key window，選單自己找不到第一回應者（一律變灰）。按不了、找不到傳回 false。
    private static func performMenu(_ title: String, in window: NSWindow) -> Bool {
      for top in NSApp.mainMenu?.items ?? [] {
        guard let item = top.submenu?.items.first(where: { $0.title == title }), let action = item.action else { continue }
        guard let target = NSApp.target(forAction: action, to: window.firstResponder, from: item) as AnyObject? else {
          return false
        }
        let enabled =
          (target as? NSMenuItemValidation)?.validateMenuItem(item)
          ?? (target as? NSUserInterfaceValidations)?.validateUserInterfaceItem(item) ?? true
        guard enabled else { return false }
        return NSApp.sendAction(action, to: target, from: item)
      }
      return false
    }

    /// 選單項目的名稱加上快捷鍵（「关闭 ⌘W」）。
    private static func shortcut(_ item: NSMenuItem) -> String {
      // 系統加的替代項目（按著修飾鍵才出現）與藏起來的不算：前面加「~」。
      let mark = item.isAlternate || item.isHidden ? "~" : ""
      guard !item.keyEquivalent.isEmpty else { return mark + item.title }
      let flags = item.keyEquivalentModifierMask
      var keys = ""
      if flags.contains(.function) { keys += "🌐" }
      if flags.contains(.control) { keys += "⌃" }
      if flags.contains(.option) { keys += "⌥" }
      if flags.contains(.shift) { keys += "⇧" }
      if flags.contains(.command) { keys += "⌘" }
      return "\(mark)\(item.title) \(keys)\(item.keyEquivalent.uppercased())"
    }

    /// 按下、放開一個鍵：先按修飾鍵（flagsChanged），再按那個鍵，最後依反序放開修飾鍵。修飾鍵的旗標跟實際按鍵一樣帶上
    /// 分左右的位元（NX_DEVICELCMDKEYMASK 這類）與 0x100：Flutter 照分左右的位元判斷按了哪一顆，只有 .command 的話收不到
    /// ⌘ 按下（若未設定修飾旗標，⌘K 會變成一般 K）。方向鍵跟實際的一樣帶 .function、.numericPad。
    private static func post(window: NSWindow, code: UInt16, chars: String, plain: String, mods: [String]) {
      let modifiers: [(String, NSEvent.ModifierFlags, UInt16, UInt)] = [
        ("ctrl", .control, 59, 0x1), ("alt", .option, 58, 0x20), ("shift", .shift, 56, 0x2), ("cmd", .command, 55, 0x8),
      ]
      let pressed = modifiers.filter { mods.contains($0.0) }
      var flags = NSEvent.ModifierFlags(rawValue: 0x100)
      var events: [NSEvent] = []
      func add(_ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags, _ chars: String, _ plain: String) {
        if let event = NSEvent.keyEvent(
          with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: plain,
          isARepeat: false, keyCode: code)
        {
          events.append(event)
        }
      }
      for (_, flag, key, side) in pressed {
        flags.insert(flag)
        flags.insert(NSEvent.ModifierFlags(rawValue: side))
        add(.flagsChanged, key, flags, "", "")
      }
      let keyFlags = (123...126).contains(code) ? flags.union([.function, .numericPad]) : flags
      add(.keyDown, code, keyFlags, chars, plain)
      add(.keyUp, code, keyFlags, chars, plain)
      for (_, flag, key, side) in pressed.reversed() {
        flags.remove(flag)
        flags.remove(NSEvent.ModifierFlags(rawValue: side))
        add(.flagsChanged, key, flags, "", "")
      }
      trace = events.map { "\($0.type.rawValue):\(dispatch($0, in: window))" }.joined(separator: " ")
    }

    /// 視窗在前景時照常排進事件佇列（NSApp.sendEvent 送給前景的視窗）。SSH 叫起來的 App 不能自己換到前景（macOS 14 起
    /// 要使用者點過，`flutter test` 也印「Failed to foreground app」），佇列裡的按鍵沒有視窗收：照 NSApp.sendEvent 的順序
    /// 直接送。帶 ⌘、⌃ 的先問視窗裡的元件（performKeyEquivalent：Flutter 的頁面與文字輸入外掛在這裡先拿到），沒用掉再問
    /// 選單，都沒用掉才當一般的按鍵送給第一回應者。
    @discardableResult
    private static func dispatch(_ event: NSEvent, in window: NSWindow) -> String {
      if window.isKeyWindow {
        NSApp.postEvent(event, atStart: false)
        return "post"
      }
      if event.type == .keyDown, !event.modifierFlags.intersection([.command, .control]).isEmpty {
        if window.performKeyEquivalent(with: event) { return "view" }
        if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return "menu" }
      }
      window.sendEvent(event)
      return "send"
    }
  }
#endif
