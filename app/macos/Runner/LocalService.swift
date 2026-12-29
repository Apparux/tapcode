import Darwin
import Foundation
import FlutterMacOS

/// 只管理登入使用者的 Tap-Code 部署，不接受網址、命令或任意執行檔路徑。
final class LocalService {
  private enum Operation: String {
    case prepareStorage, status, install, update, start, restart, stop, uninstall, login, migrate, configureListen
  }

  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "com.tap-code.local-service")
  private let home = FileManager.default.homeDirectoryForCurrentUser
  private var installer: URL? {
    Bundle.main.url(forResource: "install-local-service", withExtension: "sh")
  }
  // 舊版本的部署工具尚無遷移命令，使用本客戶端簽名內的副本，不必先更新核心。
  private var migrationTool: URL? { Bundle.main.url(forResource: "tap-code", withExtension: "sh") }
  private let name: String
  private let testListen: String?
  private let testUpdateAPI: String?
  private var working = false

  init(messenger: FlutterBinaryMessenger) {
    #if DEBUG
      let env = ProcessInfo.processInfo.environment
      let testName = env["TAP_CODE_TEST_LOCAL_INSTANCE"] ?? ""
      name = testName.range(of: "^tap-local-test-[a-z0-9-]+$", options: .regularExpression) == nil
        ? "tap-code" : testName
      let port = env["TAP_CODE_TEST_LOCAL_PORT"].flatMap(Int.init)
      testListen = name != "tap-code" ? port.flatMap { (1024...65535).contains($0) ? "127.0.0.1:\($0)" : nil } : nil
      let testAPI = env["TAP_CODE_TEST_LOCAL_UPDATE_API"]
      testUpdateAPI = name != "tap-code" && URL(string: testAPI ?? "")?.host == "127.0.0.1" ? testAPI : nil
    #else
      name = "tap-code"
      testListen = nil
      testUpdateAPI = nil
    #endif
    channel = FlutterMethodChannel(name: "tap-code/local-service", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self, let op = Operation(rawValue: call.method) else { reply(FlutterMethodNotImplemented); return }
      guard !self.working else { reply(FlutterError(code: "busy", message: "请等待当前操作完成", details: nil)); return }
      let arguments = call.arguments as? [String: Any]
      let preview = arguments?["preview"] as? Bool == true
      let installChannel = arguments?["channel"] as? String
      let devRepo = arguments?["devRepo"] as? String
      let devToken = arguments?["devToken"] as? String
      let listenAddress = arguments?["address"] as? String
      self.working = true
      self.queue.async {
        let result: Any
        do {
          result = try self.perform(
            op,
            preview: preview,
            installChannel: installChannel,
            devRepo: devRepo,
            devToken: devToken,
            listenAddress: listenAddress
          )
        } catch {
          result = FlutterError(code: "local-service", message: error.localizedDescription, details: nil)
        }
        DispatchQueue.main.async {
          self.working = false
          reply(result)
        }
      }
    }
  }

  private var current: URL { home.appendingPathComponent(".local/share/\(name)/current") }
  private var config: URL { home.appendingPathComponent(".config/\(name)") }
  private var script: URL { current.appendingPathComponent("tap-code") }
  private var installed: Bool {
    FileManager.default.isExecutableFile(atPath: current.appendingPathComponent("tap-code-server").path)
  }

  private func setting(_ key: String) -> String? {
    let text = try? String(contentsOf: config.appendingPathComponent("server.env"), encoding: .utf8)
    return text?.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("\(key)=") })
      .map { String($0.dropFirst(key.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
  }

  private var hosted: Bool {
    let appFile = config.appendingPathComponent("service-app")
    let app = (try? String(contentsOf: appFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    return app?.isEmpty == false
  }

  private var job: String {
    "gui/\(getuid())/com.tap-code.\(hosted ? "app." : "")\(name)"
  }

  /// 判斷目前安裝的部署工具是否具備新卸載引擎（會移除部署設定並支援非互動確認參數）。
  /// 未安裝或腳本無法讀取時回傳 nil，讓介面改用中性文案。
  private func detectManagedUninstall() -> Bool? {
    guard installed, FileManager.default.isReadableFile(atPath: script.path),
      let source = try? String(contentsOf: script, encoding: .utf8) else { return nil }
    return source.contains("--confirm-name")
      || source.contains("# tap-code-capability: uninstall-inherited-lock-v1")
  }

  private func status() -> [String: Any] {
    let manifest = current.appendingPathComponent("release.json")
    let release = (try? Data(contentsOf: manifest)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    let service = try? run("/bin/launchctl", ["print", job])
    let running = service?.code == 0 && service?.output.split(separator: "\n").contains("\tstate = running") == true
    let configuredAddress = setting("TAP_CODE_LISTEN") ?? "127.0.0.1:3001"
    let lan = privateIPv4Interfaces()
    var info: [String: Any] = [
      "installed": installed,
      "serviceMode": installed ? (hosted ? "app" : "launchAgent") : "none",
      "canMigrate": installed && hosted && migrationTool != nil,
      "running": running,
      "version": release?["serverVersion"] as? String ?? release?["version"] as? String ?? "",
      "address": configuredAddress,
      "lanAddresses": lan.addresses,
      "lanInterfaces": lan.interfaces,
      "canInstall": installer != nil,
    ]
    if let available = isListenAddressAvailable(configuredAddress, running: running) {
      info["addressAvailable"] = available
    }
    if let managed = detectManagedUninstall() {
      info["managedUninstall"] = managed
    }
    return info
  }

  private func perform(
    _ op: Operation,
    preview: Bool,
    installChannel: String? = nil,
    devRepo: String? = nil,
    devToken: String? = nil,
    listenAddress: String? = nil
  ) throws -> [String: Any] {
    if op == .prepareStorage {
      try prepareStorage()
      return [:]
    }
    if op == .status { return status() }
    if op == .configureListen { return try configureListen(listenAddress) }
    if op == .migrate {
      guard installed, hosted, let migrationTool else { throw Failure("未找到可迁移的旧版托管应用") }
      let output = try checked("/bin/bash", [migrationTool.path, "--name", name, "migrate-launch-agent"])
      return withNote(status(), output)
    }
    if op == .login {
      var info = status()
      guard info["installed"] as? Bool == true, info["running"] as? Bool == true,
        let port = (info["address"] as? String).flatMap(extractPort(from:)),
        (1...65535).contains(port) else { throw Failure("请先启动本机执行内核") }
      let token = try run("/bin/bash", [script.path, "--name", name, "token", "create", "--label", "Mac · Tap Code"])
      guard token.code == 0, let created = try JSONSerialization.jsonObject(with: Data(token.stdout.utf8)) as? [String: Any],
        let secret = created["token"] as? String, let id = created["id"] as? String else {
        throw Failure("无法创建本机登录凭据")
      }
      let key = "LocalServiceLogin.\(name)"
      if let old = UserDefaults.standard.string(forKey: key), old != id {
        _ = try? run("/bin/bash", [script.path, "--name", name, "token", "revoke", old])
      }
      UserDefaults.standard.set(id, forKey: key)
      info["address"] = "http://127.0.0.1:\(port)"
      info["credential"] = secret
      return info
    }
    var output = ""
    var uninstalledWithManagedEngine: Bool?
    if op == .install {
      guard !installed else { throw Failure("本机执行内核已安装，请选择更新或启动") }
      guard let installer else { throw Failure("此构建未包含安装程序，请使用发布版客户端") }
      let targetChannel = installChannel == "dev" ? "dev" : ((preview || installChannel == "preview") ? "preview" : "stable")
      var args = [installer.path, "--name", name, "--no-app"]
      var extraEnv: [String: String] = [:]
      if targetChannel == "dev" {
        let trimmedRepo = (devRepo ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedRepo.range(of: "^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", options: .regularExpression) != nil else {
          throw Failure("请填写私有仓库地址（格式：owner/repo）")
        }
        args.append("--dev")
        extraEnv["TAP_CODE_REPO"] = trimmedRepo
        let trimmedToken = (devToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
          extraEnv["TAP_CODE_GITHUB_TOKEN"] = trimmedToken
        }
      } else {
        if targetChannel == "preview" { args.append("--preview") }
        if testUpdateAPI == nil {
          extraEnv["TAP_CODE_REPO"] = "tapaixx/Tap-Code"
          extraEnv["TAP_CODE_NO_GH"] = "1"
        }
      }
      if let testListen { args += ["--listen", testListen] }
      try checked("/bin/bash", args, extraEnvironment: extraEnv, isolatePublicCredentials: targetChannel != "dev")
    } else {
      guard installed, FileManager.default.isReadableFile(atPath: script.path) else {
        throw Failure("未找到本机执行内核的部署工具")
      }
      switch op {
      case .stop, .start:
        // 舊版部署尚無 start／stop；沿用相同的 LaunchAgent／App 註冊方式，不改動部署檔。
        let source = (try? String(contentsOf: script, encoding: .utf8)) ?? ""
        if source.contains("cmd_stop()") {
          try checked("/bin/bash", [script.path, "--name", name, op.rawValue])
        } else if op == .start {
          if !job.contains("/com.tap-code.app.") { try checked("/bin/launchctl", ["enable", job]) }
          try checked("/bin/bash", [script.path, "--name", name, "restart"])
        } else if try run("/bin/launchctl", ["print", job]).code == 0 {
          if job.contains("/com.tap-code.app.") {
            let app = try String(contentsOf: config.appendingPathComponent("service-app"), encoding: .utf8)
              .trimmingCharacters(in: .whitespacesAndNewlines)
            try checked(URL(fileURLWithPath: app).appendingPathComponent("Contents/MacOS/Tap-Code").path,
              ["--unregister", name])
          } else {
            try checked("/bin/launchctl", ["bootout", job])
          }
        }
      case .uninstall:
        // 先檢查部署工具是否具備新卸載引擎（比照 .stop/.start 讀腳本原始碼，置於停止服務之前）。
        // 新引擎自行檢查 python3 與處理停止／失敗恢復，不得預先停掉服務，且須帶非互動確認參數；
        // 舊引擎不認得 --yes／--confirm-name，照舊先停止後以無參數 uninstall 執行。
        let managedUninstall = detectManagedUninstall() ?? false
        uninstalledWithManagedEngine = managedUninstall
        if managedUninstall {
          try checkedUninstall(
            "/bin/bash",
            [script.path, "--name", name, "uninstall", "--yes", "--confirm-name", name],
            stoppedBefore: false
          )
        } else {
          _ = try perform(.stop, preview: false)
          try checkedUninstall("/bin/bash", [script.path, "--name", name, "uninstall"], stoppedBefore: true)
        }
      default:
        output = try checked("/bin/bash", [script.path, "--name", name, op.rawValue])
      }
      if op == .stop {
        for _ in 0..<40 {
          if try run("/bin/launchctl", ["print", job]).code != 0 { return status() }
          Thread.sleep(forTimeInterval: 0.25)
        }
        throw Failure("本机执行内核尚未停止，请稍后重试")
      }
    }
    // 更新時還由旧版托管应用代管的部署先遷移（scripts/tap-code.sh 的 migrate_before_apply）：結果交給面板顯示。
    if op == .update { return withNote(status(), output) }
    var info = status()
    // 卸載完成後部署工具已被移除，status() 無法再讀腳本；附帶本次實際執行的引擎類型，供面板照實顯示完成文案。
    if let managed = uninstalledWithManagedEngine {
      info["managedUninstall"] = managed
    }
    return info
  }

  /// 部署腳本遷移到系統服務、移除舊版托管應用之後寫的結果：最後一行「已迁移到系统服务…」（含要使用者自己做的事：
  /// 「登录时打开」要到系統設定移除；沒移乾淨時的 retire-app），與移除時的提醒（tap-code: warning: 開頭、說旧版托管应用的；
  /// 結果那一行的「见上方提示」指的就是它們）。只交這幾行給介面，其他輸出不交；沒有遷移時（已是最新、已遷移過）不加。
  /// 較新版部署腳本寫「旧版托管应用」，較早版寫「旧托管应用」（更新時可能執行不同版本），
  /// 所以照共同的「托管应用」挑。
  private func withNote(_ info: [String: Any], _ output: String) -> [String: Any] {
    let lines = output.split(whereSeparator: \.isNewline).map(String.init)
    guard let result = lines.last(where: { $0.hasPrefix("已迁移到系统服务") }) else { return info }
    let prefix = "tap-code: warning: "
    let warnings = lines.filter { $0.hasPrefix(prefix) }
      .map { String($0.dropFirst(prefix.count)) }
      .filter { $0.contains("托管应用") || $0.hasPrefix("未能删除") }
    var info = info
    info["note"] = (warnings + [result]).joined(separator: "\n")
    return info
  }

  private func prepareStorage() throws {
    guard let id = Bundle.main.bundleIdentifier else { return }
    let files = FileManager.default
    let library = home.appendingPathComponent("Library", isDirectory: true)
    let folder = library.appendingPathComponent("Application Support/\(id)", isDirectory: true)
    try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    let marker = folder.appendingPathComponent("container-migrated")
    if files.fileExists(atPath: marker.path) { return }
    // 舊資料保留在容器。先確認系統允許讀它；被拒絕時不寫完成記號，下次仍可重試。
    let old = library.appendingPathComponent("Containers/\(id)/Data/Library/Application Support/\(id)")
    let oldFiles: [String]
    do { oldFiles = try files.contentsOfDirectory(atPath: old.path) }
    catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
      oldFiles = []
    }
    for name in ["prefs.json", "drafts.json", "away.json", "servers", "tap-code.installed", "themes.json"] {
      let target = folder.appendingPathComponent(name)
      if oldFiles.contains(name) && !files.fileExists(atPath: target.path) {
        let data = try Data(contentsOf: old.appendingPathComponent(name))
        try data.write(to: target, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
      }
    }
    try Data().write(to: marker, options: .atomic)
  }

  private struct Failure: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  /// 執行並確認結束碼是 0；傳回輸出（最後 64 KB，只給 withNote 挑已知的那幾行）。
  @discardableResult
  private func checked(
    _ path: String,
    _ args: [String],
    extraEnvironment: [String: String] = [:],
    isolatePublicCredentials: Bool = false
  ) throws -> String {
    let result = try run(path, args, extraEnvironment: extraEnvironment, isolatePublicCredentials: isolatePublicCredentials)
    guard result.code == 0 else {
      // 部署失敗輸出可含 CLI 的私人資料，只顯示已知原因，不把原始日誌交給介面。
      // 優先辨識安裝腳本對私有倉未登入、尚無正式版與匿名配額用完的固定原因句，確保畫面上直接顯示原因。
      if let authReason = privateRepoAuthMessage(from: result.output) {
        throw Failure(authReason)
      }
      if result.output.contains("tap-code: 尚未发布正式版。") {
        throw Failure("尚未发布正式版。如需安装预览版，请将安装频道切换为「预览版」后重试。")
      }
      if result.output.contains("tap-code: 未能找到可安装的版本。") {
        throw Failure("当前频道尚未发布适用于此平台的执行内核版本。如使用私有仓库开发版，请开启开发环境并填写私有仓库与访问令牌。")
      }
      if result.output.contains("tap-code: GitHub 的匿名查询次数已用完") {
        throw Failure("GitHub 的匿名查询次数已用完，请约一小时后再试，或登录 gh 后重试。")
      }
      // 新版部署腳本輸出簡體中文訊息，舊版腳本仍是英文，兩種都認。中文只比對下載失敗的
      // 固定整句開頭，不把「执行内核无法下载发布版本」這類非網路問題當成網路失敗。
      let downloadFailures = [
        "tap-code: 无法下载更新", "tap-code: 未能下载安装包", "tap-code: 未能下载校验文件",
        "tap-code: GitHub CLI 未能下载安装包",
      ]
      if result.output.contains("Cannot download") || result.output.contains("GitHub 拒绝访问")
        || downloadFailures.contains(where: { result.output.contains($0) }) {
        throw Failure("无法下载版本。请检查网络；私有仓库需要在本机登录 GitHub CLI（gh auth login）。")
      }
      if let taken = portTakenMessage(from: result.output) {
        throw Failure(taken)
      }
      if result.output.contains("health check") || result.output.contains("未通过健康检查") {
        throw Failure("本机执行内核未通过健康检查。请查看内核日志，确认端口未被占用。")
      }
      throw Failure("操作失败（退出码 \(result.code)）。请检查系统登录项与执行内核日志。")
    }
    return result.output
  }

  /// 僅白名單提取 `scripts/install.sh` 印出的「私有仓库需要登录」固定原因句（只接受合法 owner/repo 名稱），
  /// 避免將任意腳本輸出透出至介面。
  private func privateRepoAuthMessage(from output: String) -> String? {
    let prefix = "tap-code: "
    let patterns = [
      "^tap-code: 无法访问 [A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+：私有仓库需要登录。请在终端执行 gh auth login 后重试。$",
      "^tap-code: 无法访问 [A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+：私有仓库访问被拒绝，请检查私有仓库名称与 GitHub 访问令牌权限。$",
    ]
    for rawLine in output.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if patterns.contains(where: { line.range(of: $0, options: .regularExpression) != nil }) {
        return String(line.dropFirst(prefix.count))
      }
    }
    return nil
  }

  private struct ParsedListen {
    let formatted: String
    let host: String
    let port: UInt16
  }

  private func extractPort(from address: String) -> Int? {
    guard let colon = address.lastIndex(of: ":") else { return nil }
    let portText = address[address.index(after: colon)...]
    guard !portText.isEmpty, portText.allSatisfy({ $0 >= "0" && $0 <= "9" }),
      let port = Int(portText), (1...65535).contains(port) else { return nil }
    return port
  }

  /// 列舉本機已啟用網路介面上的 RFC 1918 私有 IPv4 位址與對應介面名稱（排除迴環與 Apple 近場直連虛擬介面，實體／Wi-Fi 介面優先）。
  private func privateIPv4Interfaces() -> (addresses: [String], interfaces: [String: String]) {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let head = first else { return ([], [:]) }
    defer { freeifaddrs(head) }

    var primary: [String] = []
    var secondary: [String] = []
    var interfaces: [String: String] = [:]
    var seen = Set<String>()
    var cursor: UnsafeMutablePointer<ifaddrs>? = head
    while let entry = cursor {
      defer { cursor = entry.pointee.ifa_next }
      let flags = entry.pointee.ifa_flags
      guard (flags & UInt32(IFF_UP)) != 0, (flags & UInt32(IFF_LOOPBACK)) == 0,
        let addr = entry.pointee.ifa_addr, Int32(addr.pointee.sa_family) == AF_INET else { continue }
      let ifName = String(cString: entry.pointee.ifa_name)
      if ifName.hasPrefix("awdl") || ifName.hasPrefix("llw") || ifName.hasPrefix("utun") { continue }
      let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
      let hostOrder = UInt32(bigEndian: sin.sin_addr.s_addr)
      let b0 = (hostOrder >> 24) & 0xff
      let b1 = (hostOrder >> 16) & 0xff
      let isPrivate = b0 == 10 || (b0 == 172 && (16...31).contains(b1)) || (b0 == 192 && b1 == 168)
      guard isPrivate else { continue }
      var rawAddr = sin.sin_addr
      var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      guard inet_ntop(AF_INET, &rawAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
      let ip = String(cString: buffer)
      guard seen.insert(ip).inserted else { continue }
      interfaces[ip] = ifName
      if ifName.hasPrefix("en") {
        primary.append(ip)
      } else {
        secondary.append(ip)
      }
    }
    return (primary + secondary, interfaces)
  }

  private func probeIPv4HostAvailable(_ addr4: in_addr) -> Bool? {
    let hostOrder = UInt32(bigEndian: addr4.s_addr)
    if hostOrder == 0 { return true }
    let b0 = (hostOrder >> 24) & 0xff
    if b0 == 0 || b0 >= 224 { return nil }
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { _ = Darwin.close(fd) }
    var sin = sockaddr_in()
    sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    sin.sin_family = sa_family_t(AF_INET)
    sin.sin_port = 0
    sin.sin_addr = addr4
    let rc = withUnsafePointer(to: &sin) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    if rc == 0 { return true }
    if errno == EADDRNOTAVAIL { return false }
    return nil
  }

  /// 測試設定檔中的監聽位址（支援 IPv4 與 IPv6 單播／萬用／迴環）目前能否在本機綁定；僅 `EADDRNOTAVAIL` 視為網卡已失效（false），格式無效回傳 nil。
  private func isListenAddressAvailable(_ rawAddress: String, running: Bool) -> Bool? {
    if running { return true }
    if rawAddress.contains(where: \.isNewline) { return nil }
    let trimmed = rawAddress.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty { return true }
    if trimmed.contains(where: \.isWhitespace) { return nil }

    if trimmed.hasPrefix("[") {
      guard let closeIdx = trimmed.range(of: "]:")?.lowerBound else { return nil }
      let portStart = trimmed.index(closeIdx, offsetBy: 2)
      let portText = trimmed[portStart...]
      guard !portText.isEmpty, portText.allSatisfy({ $0 >= "0" && $0 <= "9" }),
        let portNum = Int(portText), (0...65535).contains(portNum) else { return nil }
      let inside = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
      if inside.isEmpty || inside.contains("[") || inside.contains("]") { return nil }
      let ipv6Text: String
      var scopeId: UInt32 = 0
      if let pct = inside.firstIndex(of: "%") {
        let zone = String(inside[inside.index(after: pct)...])
        if pct == inside.startIndex || zone.isEmpty || zone.contains("%") { return nil }
        ipv6Text = String(inside[..<pct])
        let idx = zone.withCString { Darwin.if_nametoindex($0) }
        if idx != 0 {
          scopeId = idx
        } else if let numeric = UInt32(zone), numeric > 0 {
          scopeId = numeric
        } else {
          return false
        }
      } else {
        ipv6Text = inside
      }
      var addr6 = in6_addr()
      guard ipv6Text.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 else { return nil }
      let bytes = withUnsafeBytes(of: addr6) { Array($0) }
      guard bytes.count == 16, bytes[0] != 0xff else { return nil }
      let allZero = bytes.allSatisfy { $0 == 0 }
      if allZero {
        return scopeId == 0 ? true : nil
      }
      let isLoopback6 = bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1
      if isLoopback6 && scopeId != 0 { return nil }
      let isV4Mapped = bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff
      if isV4Mapped {
        if scopeId != 0 { return nil }
        let hostOrder = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
        var addr4 = in_addr()
        addr4.s_addr = hostOrder.bigEndian
        return probeIPv4HostAvailable(addr4)
      }
      let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
      guard fd >= 0 else { return nil }
      defer { _ = Darwin.close(fd) }
      var sin6 = sockaddr_in6()
      sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
      sin6.sin6_family = sa_family_t(AF_INET6)
      sin6.sin6_port = 0
      sin6.sin6_addr = addr6
      sin6.sin6_scope_id = scopeId
      let rc = withUnsafePointer(to: &sin6) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
      }
      if rc == 0 { return true }
      if errno == EADDRNOTAVAIL { return false }
      return nil
    }

    let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2 else { return nil }
    let hostText = String(parts[0])
    let portText = String(parts[1])
    guard !portText.isEmpty, portText.allSatisfy({ $0 >= "0" && $0 <= "9" }),
      let portNum = Int(portText), (0...65535).contains(portNum) else { return nil }
    var addr4 = in_addr()
    guard hostText.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 else { return nil }
    return probeIPv4HostAvailable(addr4)
  }

  /// 驗證並正規化 `IPv4:PORT`（包含 `0.0.0.0`），拒絕 IPv6、主機名、換行、空白、廣播與多播位址。
  private func parseListenAddress(_ raw: String) throws -> ParsedListen {
    if raw.contains(where: \.isNewline) {
      throw Failure("不能包含换行")
    }
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else {
      throw Failure("请输入监听地址")
    }
    if trimmed.contains(where: \.isWhitespace) {
      throw Failure("格式有误，请输入 IPv4:端口（例如 192.168.1.20:3001）")
    }
    let lower = trimmed.lowercased()
    if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
      throw Failure("格式有误，请直接填写 IPv4:端口，无需包含 http://")
    }
    let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
    if trimmed.contains("[") || trimmed.contains("]") || parts.count > 2 {
      throw Failure("格式有误，仅支持 IPv4 地址与端口（例如 192.168.1.20:3001）")
    }
    guard parts.count == 2 else {
      throw Failure("格式有误，请输入 IPv4:端口（例如 192.168.1.20:3001）")
    }
    let hostText = String(parts[0])
    let portText = String(parts[1])
    guard !portText.isEmpty, portText.allSatisfy({ $0 >= "0" && $0 <= "9" }),
      let portNum = Int(portText), (1...65535).contains(portNum) else {
      throw Failure("端口格式有误，范围须为 1–65535")
    }
    var addr4 = in_addr()
    guard hostText.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 else {
      throw Failure("格式有误，请输入有效的 IPv4 地址与端口")
    }
    let hostOrder = UInt32(bigEndian: addr4.s_addr)
    let b0 = (hostOrder >> 24) & 0xff
    if b0 == 0 && hostOrder != 0 {
      throw Failure("不支持 0.0.0.0 以外的 0.x.x.x 地址")
    }
    if b0 >= 224 {
      throw Failure("不支持广播、多播或保留地址")
    }
    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    guard inet_ntop(AF_INET, &addr4, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
      throw Failure("格式有误，请输入有效的 IPv4:端口")
    }
    let canon = String(cString: buffer)
    return ParsedListen(formatted: "\(canon):\(portNum)", host: canon, port: UInt16(portNum))
  }

  /// 預先測試綁定，立即回報埠被佔用、介面不存在或特權埠權限不足，避免等待 30 秒健康檢查逾時。
  /// 當新舊設定同埠且運行中的執行內核本身已持有完全相同的監聽位址時，[ignoreAddrInUse] 允許略過自身佔用產生的 `EADDRINUSE`，
  /// 仍可立即攔截本機不存在的網卡位址（`EADDRNOTAVAIL`）或權限不足（`EACCES`／`EPERM`）。
  private func probeListenBind(_ parsed: ParsedListen, ignoreAddrInUse: Bool = false, pairedFor: String? = nil) throws {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    defer { _ = Darwin.close(fd) }
    var reuse: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
    var sin = sockaddr_in()
    sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    sin.sin_family = sa_family_t(AF_INET)
    sin.sin_port = parsed.port.bigEndian
    _ = parsed.host.withCString { inet_pton(AF_INET, $0, &sin.sin_addr) }
    let rc = withUnsafePointer(to: &sin) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard rc == 0 else {
      let err = errno
      if err == EADDRINUSE {
        if ignoreAddrInUse { return }
        if let pairedTarget = pairedFor {
          throw Failure("本机回环地址 \(parsed.formatted) 已被其他程序占用，无法应用 \(pairedTarget)（本机客户端需通过 \(parsed.formatted) 连接执行内核）。请改用其他端口，或停止占用该端口的程序。")
        }
        throw Failure("监听地址 \(parsed.formatted) 已被其他程序占用，\(name) 未能启动。请改用其他端口，或停止占用该端口的程序。")
      }
      if err == EADDRNOTAVAIL {
        throw Failure("本机没有网络地址 \(parsed.host)，无法监听 \(parsed.formatted)。请选择当前可用的局域网地址。")
      }
      if err == EACCES || err == EPERM {
        throw Failure("无权限监听 \(parsed.formatted)，请改用 1024–65535 之间的端口。")
      }
      throw Failure("无法监听 \(parsed.formatted)（系统错误码 \(err)）。")
    }
  }

  private func isSymbolicLink(_ url: URL) -> Bool {
    var st = Darwin.stat()
    guard Darwin.lstat(url.path, &st) == 0 else { return false }
    return (st.st_mode & S_IFMT) == S_IFLNK
  }

  /// 同時涵蓋 launchd／GUI 的每使用者 `TMPDIR`（`/var/folders/.../T`）與無 `TMPDIR` 的 SSH 終端退回的 `/tmp`，按路徑字典序固定取鎖順序避免死鎖。
  private var deployLockURLs: [URL] {
    let envTmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? ""
    let candidates = [envTmp, NSTemporaryDirectory(), "/tmp"]
    var byPath: [String: URL] = [:]
    let uid = geteuid()
    let fileName = "\(name)-\(uid)-deploy.lock"
    for rawDir in candidates where !rawDir.isEmpty {
      let resolvedDir = URL(fileURLWithPath: rawDir, isDirectory: true).resolvingSymlinksInPath()
      let lockURL = resolvedDir.appendingPathComponent(fileName, isDirectory: false)
      byPath[lockURL.path] = lockURL
    }
    return byPath.values.sorted { $0.path < $1.path }
  }

  private func writeAllBytes(_ data: Data, to fd: Int32) -> Bool {
    if data.isEmpty { return true }
    return data.withUnsafeBytes { rawBuffer in
      guard let base = rawBuffer.baseAddress else { return true }
      var offset = 0
      while offset < rawBuffer.count {
        let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
        if written > 0 {
          offset += written
        } else if written < 0 && errno == EINTR {
          continue
        } else {
          return false
        }
      }
      return true
    }
  }

  private func withSingleDeployLock<T>(at lockURL: URL, deadline: Date, _ body: () throws -> T) throws -> T {
    let uid = geteuid()
    let lockPath = lockURL.path
    let lockDirPath = "\(lockPath).d"
    let pidPath = "\(lockDirPath)/pid"

    try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    var st = Darwin.stat()
    if Darwin.lstat(lockPath, &st) == 0 {
      guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == uid else {
        throw Failure("部署锁的位置或所有者不符合。")
      }
    }
    let lockFd = Darwin.open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW, mode_t(0o600))
    guard lockFd >= 0 else {
      throw Failure("无法确认部署锁。")
    }
    var flockAcquired = false
    var dirAcquired = false
    defer {
      if dirAcquired {
        _ = Darwin.unlink(pidPath)
        _ = Darwin.rmdir(lockDirPath)
      }
      if flockAcquired {
        _ = flock(lockFd, LOCK_UN)
      }
      _ = Darwin.close(lockFd)
    }
    guard Darwin.fstat(lockFd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == uid else {
      throw Failure("部署锁的位置或所有者不符合。")
    }

    while true {
      if !flockAcquired {
        if flock(lockFd, LOCK_EX | LOCK_NB) == 0 {
          flockAcquired = true
        } else if errno != EWOULDBLOCK {
          throw Failure("无法获取部署锁。")
        }
      }
      if flockAcquired {
        if Darwin.mkdir(lockDirPath, mode_t(0o700)) == 0 {
          dirAcquired = true
          let pidFd = Darwin.open(pidPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
          if pidFd >= 0 {
            _ = writeAllBytes(Data("\(getpid())\n".utf8), to: pidFd)
            _ = Darwin.close(pidFd)
          }
          break
        }
        if errno != EEXIST {
          throw Failure("无法创建部署锁目录。")
        }
        var dirSt = Darwin.stat()
        guard Darwin.lstat(lockDirPath, &dirSt) == 0, (dirSt.st_mode & S_IFMT) == S_IFDIR, dirSt.st_uid == uid else {
          throw Failure("部署锁的位置或所有者不符合。")
        }
        var pidSt = Darwin.stat()
        if Darwin.lstat(pidPath, &pidSt) == 0 {
          guard (pidSt.st_mode & S_IFMT) == S_IFREG, pidSt.st_uid == uid else {
            throw Failure("部署锁的位置或所有者不符合。")
          }
          if let ownerText = (try? String(contentsOfFile: pidPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let ownerPid = Int32(ownerText), ownerPid > 0,
            Darwin.kill(ownerPid, 0) != 0, errno == ESRCH {
            _ = Darwin.unlink(pidPath)
            if Darwin.rmdir(lockDirPath) == 0 {
              continue
            }
          }
        }
        // 暫時釋放檔案鎖後再等待，確保所有競爭者固定按 flock -> mkdir 順序取鎖。
        _ = flock(lockFd, LOCK_UN)
        flockAcquired = false
      }
      if Date() >= deadline {
        throw Failure("\(name) 的另一项部署或维护操作仍在进行，请稍后重试。")
      }
      Thread.sleep(forTimeInterval: 0.2)
    }

    return try body()
  }

  /// 取得與 `scripts/tap-code.sh` `lock_deploy` 相容的跨程序部署鎖（同時涵蓋 `flock` 檔案鎖、`.lock.d` 目錄鎖，以及 `TMPDIR` 與無 `TMPDIR` 的 `/tmp` 路徑）。
  /// 僅於讀寫 `server.env` 期間持有，呼叫 `tap-code restart` 前必須釋放，以免子程序等待同一把鎖造成死鎖。
  private func withDeployLock<T>(timeoutSeconds: TimeInterval = 10, _ body: () throws -> T) throws -> T {
    let urls = deployLockURLs
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    func acquireNext(_ index: Int) throws -> T {
      if index >= urls.count {
        return try body()
      }
      return try withSingleDeployLock(at: urls[index], deadline: deadline) {
        try acquireNext(index + 1)
      }
    }
    return try acquireNext(0)
  }

  /// 更新 `server.env` 中的單一設定項，保留檔案內所有既有註解、空白行與其他設定項。
  private func updatedServerEnv(_ previousData: Data?, key: String, value: String) throws -> Data {
    let entry = "\(key)=\(value)"
    guard let previousData else {
      return Data("\(entry)\n".utf8)
    }
    guard let text = String(data: previousData, encoding: .utf8) else {
      throw Failure("配置文件编码有误，请检查 ~/.config/\(name)/server.env")
    }
    let rawLines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
    var lines: [String] = []
    var replaced = false
    for (index, rawLine) in rawLines.enumerated() {
      // 略過 split 產生的檔尾空字串，統一在結尾補一個換行。
      if index == rawLines.count - 1 && rawLine.isEmpty { continue }
      let line = String(rawLine)
      if line.hasPrefix("\(key)=") {
        if !replaced {
          lines.append(entry)
          replaced = true
        }
      } else {
        lines.append(line)
      }
    }
    if !replaced {
      lines.append(entry)
    }
    return Data((lines.joined(separator: "\n") + "\n").utf8)
  }

  /// 在同一設定目錄以 0600 權限直接建立暫存檔（O_CREAT | O_EXCL | O_NOFOLLOW），落盤後以 POSIX rename 原子替換 `server.env`。
  private func writeEnvAtomically(_ data: Data, to envURL: URL) throws {
    let files = FileManager.default
    if isSymbolicLink(config) || isSymbolicLink(envURL) {
      throw Failure("配置文件路径包含不安全的符号链接")
    }
    try files.createDirectory(at: config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    if isSymbolicLink(config) || isSymbolicLink(envURL) {
      throw Failure("配置文件路径包含不安全的符号链接")
    }
    let tempURL = config.appendingPathComponent(".server.env.\(UUID().uuidString)")
    var fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    guard fd >= 0 else {
      throw Failure("无法创建本机执行内核配置文件")
    }
    var renamed = false
    defer {
      if fd >= 0 { _ = Darwin.close(fd) }
      if !renamed { _ = Darwin.unlink(tempURL.path) }
    }
    guard writeAllBytes(data, to: fd), Darwin.fsync(fd) == 0 else {
      throw Failure("无法写入本机执行内核配置文件")
    }
    let closeRc = Darwin.close(fd)
    fd = -1
    guard closeRc == 0, Darwin.rename(tempURL.path, envURL.path) == 0 else {
      throw Failure("无法保存本机执行内核配置文件")
    }
    renamed = true
  }

  private func extractEnvSetting(_ key: String, from data: Data?) -> String? {
    guard let data, let text = String(data: data, encoding: .utf8) else { return nil }
    return text.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("\(key)=") })
      .map { String($0.dropFirst(key.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
  }

  private func removedServerEnvKey(_ previousData: Data?, key: String) throws -> Data? {
    guard let previousData else { return nil }
    guard let text = String(data: previousData, encoding: .utf8) else {
      throw Failure("配置文件编码有误，请检查 ~/.config/\(name)/server.env")
    }
    let rawLines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
    var lines: [String] = []
    for (index, rawLine) in rawLines.enumerated() {
      if index == rawLines.count - 1 && rawLine.isEmpty { continue }
      let line = String(rawLine)
      if !line.hasPrefix("\(key)=") {
        lines.append(line)
      }
    }
    if lines.isEmpty { return nil }
    return Data((lines.joined(separator: "\n") + "\n").utf8)
  }

  /// 在部署鎖內重新讀取目前 `server.env`，僅將 `TAP_CODE_LISTEN` 改回舊值（保留重啟期間其他命令寫入的設定項）；若期間部署已被卸載則不重建設定檔。
  @discardableResult
  private func restoreServerEnv(previousListen: String?, hadEnvFile: Bool, at envURL: URL) -> Bool {
    let restored: Bool? = try? withDeployLock(timeoutSeconds: 5) { () -> Bool in
      guard self.installed, FileManager.default.fileExists(atPath: self.config.path) else {
        return false
      }
      if self.isSymbolicLink(self.config) || self.isSymbolicLink(envURL) {
        throw Failure("配置文件路径包含不安全的符号链接")
      }
      let currentExists = FileManager.default.fileExists(atPath: envURL.path)
      let currentData = currentExists ? try Data(contentsOf: envURL) : nil
      if let previousListen {
        let updated = try self.updatedServerEnv(currentData, key: "TAP_CODE_LISTEN", value: previousListen)
        try self.writeEnvAtomically(updated, to: envURL)
      } else {
        let stripped = try self.removedServerEnvKey(currentData, key: "TAP_CODE_LISTEN")
        if !hadEnvFile, stripped == nil {
          if currentExists {
            try FileManager.default.removeItem(at: envURL)
          }
        } else {
          try self.writeEnvAtomically(stripped ?? Data(), to: envURL)
        }
      }
      return true
    }
    return restored == true
  }

  /// 擷取 `tap-code.sh` 埠被占用訊息的第一句（「监听地址 … 已被其他程序占用，… 未能启动」），不含句尾句號與命令列指引。
  private func portTakenHead(from output: String) -> String? {
    for rawLine in output.split(whereSeparator: \.isNewline) {
      var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.hasPrefix("tap-code: ") {
        line = String(line.dropFirst("tap-code: ".count))
      }
      guard line.contains("已被其他程序占用") else { continue }
      let head = line.firstIndex(of: "。").map { String(line[..<$0]) }
        ?? line.trimmingCharacters(in: CharacterSet(charactersIn: "。"))
      if !head.isEmpty { return head }
    }
    return nil
  }

  private func portTakenMessage(from output: String) -> String? {
    guard let head = portTakenHead(from: output) else { return nil }
    if !installed {
      return "\(head)。请停止占用该端口的程序后重试。"
    }
    return "\(head)。请改用其他端口，或停止占用该端口的程序。"
  }

  private var serviceLogURL: URL {
    if let configured = setting("TAP_CODE_DATA_DIR"), !configured.isEmpty {
      return URL(fileURLWithPath: configured).appendingPathComponent("logs/server.log")
    }
    return home.appendingPathComponent(".local/share/\(name)/data/logs/server.log")
  }

  private func currentFileSize(of url: URL) -> UInt64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
  }

  /// 讀取本次重啟寫入 `server.log` 的區段，優先取最後一個在「== … 正在启动 」標頭後已有實質輸出的啟動區段，避免最後一次重試剛印標頭尚未輸出錯誤時漏判。
  private func readLaunchLogSlice(since previousSize: UInt64, maxBytes: UInt64 = 16384) -> String {
    guard let reader = try? FileHandle(forReadingFrom: serviceLogURL) else { return "" }
    defer { try? reader.close() }
    guard let end = try? reader.seekToEnd(), end > 0 else { return "" }
    let notRotated = end >= previousSize
    let baseOffset = notRotated ? previousSize : 0
    let startOffset = end > maxBytes && end - maxBytes > baseOffset ? end - maxBytes : baseOffset
    guard (try? reader.seek(toOffset: startOffset)) != nil,
      let data = try? reader.readToEnd() else { return "" }
    let text = String(decoding: data, as: UTF8.self)
    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    let headers = lines.indices.filter { lines[$0].hasPrefix("== ") && lines[$0].contains(" 正在启动 ") }
    guard !headers.isEmpty else {
      return notRotated ? text : ""
    }
    for (idx, headerPos) in headers.enumerated().reversed() {
      let nextPos = idx + 1 < headers.count ? headers[idx + 1] : lines.endIndex
      let bodyLines = lines[lines.index(after: headerPos)..<nextPos]
      if bodyLines.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
        return lines[headerPos..<nextPos].joined(separator: "\n")
      }
    }
    return lines[headers.last!...].joined(separator: "\n")
  }

  private func diagnoseListenFailure(
    _ output: String,
    logSlice: String,
    parsed: ParsedListen,
    envRestored: Bool,
    serviceRestored: Bool
  ) -> String {
    let restoreNote: String
    if !envRestored {
      restoreNote = "未能自动还原配置文件，请检查 ~/.config/\(name)/server.env"
    } else if !serviceRestored {
      restoreNote = "已恢复原监听设置，但本机执行内核未能重新启动，请查看内核日志"
    } else {
      restoreNote = "已恢复原监听设置"
    }
    if let head = portTakenHead(from: output) {
      return "\(head)，\(restoreNote)。请改用其他端口，或停止占用该端口的程序。"
    }
    if logSlice.contains("Address already in use") || logSlice.contains("os error 48") {
      return "监听地址 \(parsed.formatted) 已被其他程序占用，\(name) 未能启动，\(restoreNote)。请改用其他端口，或停止占用该端口的程序。"
    }
    if logSlice.contains("Can't assign requested address") || logSlice.contains("os error 49") {
      return "本机没有网络地址 \(parsed.host)，\(name) 未能启动，\(restoreNote)。请选择当前可用的局域网地址。"
    }
    if logSlice.contains("Permission denied") || logSlice.contains("os error 13") {
      return "无权限监听 \(parsed.formatted)，\(restoreNote)。请改用 1024–65535 之间的端口。"
    }
    return "应用监听地址 \(parsed.formatted) 失败，\(restoreNote)。请查看内核日志，确认端口未被占用。"
  }

  /// 經部署鎖原子寫入 `server.env` 的 `TAP_CODE_LISTEN`，並在內核運行中（或 LaunchAgent 已載入但因原網卡失效而未能啟動）時重啟套用；失敗時自動還原設定與原服務。
  private func configureListen(_ rawAddress: String?) throws -> [String: Any] {
    guard installed, FileManager.default.isReadableFile(atPath: script.path) else {
      throw Failure("未找到本机执行内核的部署工具")
    }
    let parsed = try parseListenAddress(rawAddress ?? "")
    let current = status()
    let wasRunning = current["running"] as? Bool == true
    let serviceLoaded = (try? run("/bin/launchctl", ["print", job]))?.code == 0
    let shouldRestart = wasRunning || serviceLoaded
    let currentAddress = current["address"] as? String ?? "127.0.0.1:3001"
    let currentPort = extractPort(from: currentAddress)
    let envURL = config.appendingPathComponent("server.env")
    if isSymbolicLink(config) || isSymbolicLink(envURL) {
      throw Failure("配置文件路径包含不安全的符号链接")
    }

    // 同一監聽地址已寫入且服務已在運行（或使用者明確停止）時直接回傳，避免多餘重啟。
    if setting("TAP_CODE_LISTEN") == parsed.formatted && currentAddress == parsed.formatted && (wasRunning || !serviceLoaded) {
      return current
    }

    let currentParsed = try? parseListenAddress(currentAddress)
    let unknownRunningSelfOnSamePort: Bool
    let selfBoundIPv4Hosts: Set<String>
    if wasRunning, currentPort == Int(parsed.port) {
      if let currentHost = currentParsed?.host {
        unknownRunningSelfOnSamePort = false
        if currentHost == "0.0.0.0" || currentHost.hasPrefix("127.") {
          selfBoundIPv4Hosts = [currentHost]
        } else {
          // 運行中的內核在單一非迴環 IPv4 位址啟動時，loopback_twin 亦同時綁定 127.0.0.1:<port>。
          selfBoundIPv4Hosts = [currentHost, "127.0.0.1"]
        }
      } else {
        // 終端手改的非 IPv4 位址（例如 [::]:3001 雙棧監聽）可能已涵蓋同埠 IPv4 位址。
        unknownRunningSelfOnSamePort = true
        selfBoundIPv4Hosts = []
      }
    } else {
      unknownRunningSelfOnSamePort = false
      selfBoundIPv4Hosts = []
    }
    let ignorePrimaryInUse = unknownRunningSelfOnSamePort || selfBoundIPv4Hosts.contains(parsed.host)
    try probeListenBind(parsed, ignoreAddrInUse: ignorePrimaryInUse)
    if parsed.host != "127.0.0.1" {
      // macOS 在 SO_REUSEADDR 下允許萬用位址或單播位址與已被其他程序綁定的 127.0.0.1:<port> 並存；
      // 額外預檢本機迴環位址，避免套用成功後客戶端連向佔用 127.0.0.1:<port> 的其他程序。
      let loopback = ParsedListen(
        formatted: "127.0.0.1:\(parsed.port)",
        host: "127.0.0.1",
        port: parsed.port
      )
      let ignoreLoopbackInUse = unknownRunningSelfOnSamePort || selfBoundIPv4Hosts.contains("127.0.0.1")
      try probeListenBind(loopback, ignoreAddrInUse: ignoreLoopbackInUse, pairedFor: parsed.formatted)
    }

    let (hadEnvFile, previousListen) = try withDeployLock { () -> (Bool, String?) in
      let exists = FileManager.default.fileExists(atPath: envURL.path)
      let existing = exists ? try Data(contentsOf: envURL) : nil
      let oldListen = self.extractEnvSetting("TAP_CODE_LISTEN", from: existing)
      let updatedData = try self.updatedServerEnv(existing, key: "TAP_CODE_LISTEN", value: parsed.formatted)
      try self.writeEnvAtomically(updatedData, to: envURL)
      return (exists, oldListen)
    }

    if shouldRestart {
      let logOffsetBefore = currentFileSize(of: serviceLogURL)
      let result = try run("/bin/bash", [script.path, "--name", name, "restart"])
      if result.code != 0 {
        let failedLogSlice = readLaunchLogSlice(since: logOffsetBefore)
        let envRestored = restoreServerEnv(previousListen: previousListen, hadEnvFile: hadEnvFile, at: envURL)
        var serviceRestored = !wasRunning
        if wasRunning && envRestored {
          let restoreResult = try? run("/bin/bash", [script.path, "--name", name, "restart"])
          serviceRestored = restoreResult?.code == 0 && (status()["running"] as? Bool == true)
        }
        let reason = diagnoseListenFailure(
          result.output,
          logSlice: failedLogSlice,
          parsed: parsed,
          envRestored: envRestored,
          serviceRestored: serviceRestored
        )
        throw Failure(reason)
      }
    }
    return status()
  }

  /// 執行卸載並確認結束碼是 0。
  /// 例外前提：一般 `checked()` 基於私密保護不將原始日誌交給介面；卸載引擎不輸出憑據或密鑰（僅輸出路徑、
  /// 數量與錯誤原因），且為了讓使用者看到 macOS 缺少 python3／Command Line Tools 等失敗原因，優先擷取以
  /// `tap-code:` 開頭的引擎錯誤行，無該前綴行時才退回取 stderr 尾端（最多 4 行、400 字）。
  private func checkedUninstall(_ path: String, _ args: [String], stoppedBefore: Bool) throws {
    let result = try run(path, args)
    guard result.code == 0 else {
      let tagged = prefixedLines(result.stderr, prefix: "tap-code:", count: 4, maxChars: 400)
      let detail = !tagged.isEmpty ? tagged : tailLines(result.stderr, count: 4, maxChars: 400)
      let fallback = detail.isEmpty ? tailLines(result.output, count: 3, maxChars: 400) : detail
      let stoppedHint = stoppedBefore ? "\n执行内核已停止，可在面板启动。" : ""
      if !fallback.isEmpty {
        throw Failure("卸载失败（退出码 \(result.code)）：\(fallback)\(stoppedHint)")
      }
      throw Failure("卸载失败（退出码 \(result.code)）。请检查系统登录项与执行内核日志。\(stoppedHint)")
    }
  }

  private func prefixedLines(_ text: String, prefix: String, count: Int, maxChars: Int) -> String {
    let lines = text.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { $0.hasPrefix(prefix) }
    guard !lines.isEmpty else { return "" }
    let joined = lines.suffix(count).joined(separator: "\n")
    if joined.count <= maxChars { return joined }
    return String(joined.suffix(maxChars))
  }

  private func tailLines(_ text: String, count: Int, maxChars: Int) -> String {
    let lines = text.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    guard !lines.isEmpty else { return "" }
    let joined = lines.suffix(count).joined(separator: "\n")
    if joined.count <= maxChars { return joined }
    return String(joined.suffix(maxChars))
  }

  private func readTail(of url: URL, limit: UInt64) throws -> String {
    let reader = try FileHandle(forReadingFrom: url)
    defer { try? reader.close() }
    let end = try reader.seekToEnd()
    try reader.seek(toOffset: end > limit ? end - limit : 0)
    return String(decoding: try reader.readToEnd() ?? Data(), as: UTF8.self)
  }

  private func run(
    _ path: String,
    _ args: [String],
    extraEnvironment: [String: String] = [:],
    isolatePublicCredentials: Bool = false
  ) throws -> (code: Int32, output: String, stdout: String, stderr: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    var environment = ProcessInfo.processInfo.environment
    for key in environment.keys.filter({ $0.hasPrefix("TAP_CODE_") || $0 == "XDG_DATA_HOME" || $0 == "XDG_CONFIG_HOME" }) {
      environment.removeValue(forKey: key)
    }
    environment["HOME"] = home.path
    if !isolatePublicCredentials {
      for key in ["TAP_CODE_UPDATE_REPO", "TAP_CODE_GITHUB_TOKEN"] {
        if let value = setting(key), !value.isEmpty { environment[key] = value }
      }
    }
    for (key, value) in extraEnvironment where !value.isEmpty {
      environment[key] = value
    }
    if let testUpdateAPI { environment["TAP_CODE_UPDATE_API"] = testUpdateAPI }
    let fallback = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    environment["PATH"] = setting("PATH").map { "\($0):\(fallback)" } ?? fallback
    #if DEBUG
      if name != "tap-code", let fixture = installer?.deletingLastPathComponent().appendingPathComponent("local-service-test-bin"),
        FileManager.default.fileExists(atPath: fixture.path) {
        environment["PATH"] = fixture.path + ":" + (environment["PATH"] ?? fallback)
      }
    #endif
    environment["GH_PROMPT_DISABLED"] = "1"
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    // 更新可能重開舊的托管 App；子程序若沿用管道，讀到 EOF 會等到它退出。
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tap-local-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let outPath = directory.appendingPathComponent("output")
    let errPath = directory.appendingPathComponent("stderr")
    try Data().write(to: outPath)
    try Data().write(to: errPath)
    let outHandle = try FileHandle(forUpdating: outPath)
    let errHandle = try FileHandle(forUpdating: errPath)
    defer {
      try? outHandle.close()
      try? errHandle.close()
    }
    process.standardOutput = outHandle
    process.standardError = errHandle
    try process.run()
    process.waitUntilExit()
    let stdout = try readTail(of: outPath, limit: 65536)
    let stderr = try readTail(of: errPath, limit: 65536)
    let combined = stderr.isEmpty ? stdout : (stdout.isEmpty ? stderr : stdout + "\n" + stderr)
    return (process.terminationStatus, combined, stdout, stderr)
  }
}
