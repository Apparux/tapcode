import Darwin
import Foundation

/// 退出後原子替換小程序（隨 App 內嵌於 Contents/Helpers/tap-code-updater，啟動前由主程式複製至快取目錄）。
/// 等候主程式退出、以 renamex_np(..., RENAME_SWAP)
/// （不支援時退回同卷兩步 rename）交換新舊版、刷新 LaunchServices、重開新版並以 launched-build 確認存活，
/// 失敗時自動換回舊版並寫入 last-update-error.json。

private struct UpdatePlan: Codable {
  let parentPid: Int32
  let targetApp: String
  let stagedApp: String
  let stageDir: String
  let bundleId: String
  let appName: String
  let oldBuild: Int
  let newBuild: Int
  let cacheDir: String
  let launchedBuildFile: String
  let lastErrorFile: String
  let logFile: String
  let installerPath: String?
}

private struct LastUpdateError: Codable {
  let code: String
  let message: String
  let oldBuild: Int
  let newBuild: Int
  let timestamp: String
  let canOpenInstaller: Bool
  let installerPath: String?
}

private let lsregisterPath =
  "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
private let procPidPathMaxSize = 4 * Int(MAXPATHLEN)

@_silgen_name("proc_listallpids")
private func darwinProcListAllPids(_ buffer: UnsafeMutableRawPointer?, _ buffersize: Int32) -> Int32

@_silgen_name("proc_pidpath")
private func darwinProcPidPath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer?, _ buffersize: UInt32) -> Int32

private func isoNow() -> String {
  let formatter = ISO8601DateFormatter()
  formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
  return formatter.string(from: Date())
}

private final class Logger {
  private let path: String

  init(path: String) {
    self.path = path
  }

  func log(_ message: String) {
    let line = "[\(isoNow())] [updater pid=\(getpid())] \(message)\n"
    let url = URL(fileURLWithPath: path)
    let dir = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    guard let data = line.data(using: .utf8) else { return }
    if FileManager.default.fileExists(atPath: path) {
      if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
        try? handle.synchronize()
      }
    } else {
      try? data.write(to: url, options: .atomic)
    }
  }
}

private struct CommandOutput {
  let exitCode: Int32
  let stdout: String
  let stderr: String
}

private func runCommand(_ executable: String, _ arguments: [String]) -> CommandOutput {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: executable)
  process.arguments = arguments
  // LaunchServices／程序坞啟動的 GUI 應用預設無 LANG，BSD ps 會將「客户端」等非 ASCII UTF-8 位元組以 vis(3) 轉義成 M-eM-.M-"。
  var env = ProcessInfo.processInfo.environment
  env["LC_ALL"] = "en_US.UTF-8"
  env["LANG"] = "en_US.UTF-8"
  process.environment = env
  let outPipe = Pipe()
  let errPipe = Pipe()
  process.standardOutput = outPipe
  process.standardError = errPipe
  do {
    try process.run()
  } catch {
    return CommandOutput(exitCode: -1, stdout: "", stderr: "\(error)")
  }
  // 必須在 waitUntilExit 之前並行讀空 stdout 與 stderr，避免 ps -axo 等輸出寫滿 64 KiB 管線緩衝造成死鎖。
  var outData = Data()
  var errData = Data()
  let group = DispatchGroup()
  group.enter()
  DispatchQueue.global(qos: .utility).async {
    outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    group.leave()
  }
  group.enter()
  DispatchQueue.global(qos: .utility).async {
    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    group.leave()
  }
  group.wait()
  process.waitUntilExit()
  return CommandOutput(
    exitCode: process.terminationStatus,
    stdout: String(data: outData, encoding: .utf8) ?? "",
    stderr: String(data: errData, encoding: .utf8) ?? ""
  )
}

private func canonicalPath(_ path: String) -> String {
  URL(fileURLWithPath: path)
    .standardizedFileURL
    .resolvingSymlinksInPath()
    .path
    .precomposedStringWithCanonicalMapping
}

private struct RunningInstance {
  let uid: uid_t
  let pid: pid_t
}

/// 查詢指定 PID 的有效使用者 UID，若程序不存在或已成殭屍程序（SZOMB）則回傳 nil。
private func processOwnerUid(_ pid: pid_t) -> uid_t? {
  var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
  var info = kinfo_proc()
  var size = MemoryLayout<kinfo_proc>.stride
  guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else {
    return nil
  }
  if Int32(info.kp_proc.p_stat) == SZOMB {
    return nil
  }
  return info.kp_eproc.e_ucred.cr_uid
}

/// 直接向 Darwin 核心查詢指定 PID 的真實 UTF-8 執行檔路徑（不受 LANG／LC_ALL 與 BSD ps 的 vis 轉義影響）。
private func kernelExecutablePath(of pid: pid_t) -> String? {
  var buf = [CChar](repeating: 0, count: procPidPathMaxSize)
  let len = buf.withUnsafeMutableBytes { raw in
    darwinProcPidPath(pid, raw.baseAddress, UInt32(raw.count))
  }
  guard len > 0 else { return nil }
  return String(cString: buf).precomposedStringWithCanonicalMapping
}

/// 掃描目前執行中之程序，找出執行檔位於 targetApp/Contents/MacOS/ 下的所有實例（排除指定 PID）。
/// 優先透過 XNU 核心 libproc `proc_listallpids` + `proc_pidpath` 直接取得原始 UTF-8 路徑；
/// 另以顯式 UTF-8 環境的 `/bin/ps` 補充跨系統使用者的程序（非 root 下 `proc_pidpath` 無法讀取其他 UID 的路徑）。
private func runningInstances(of targetApp: String, excluding excludedPids: Set<pid_t>) -> [RunningInstance] {
  let prefix = canonicalPath(targetApp) + "/Contents/MacOS/"
  let rawPrefix = URL(fileURLWithPath: targetApp)
    .standardizedFileURL
    .path
    .precomposedStringWithCanonicalMapping + "/Contents/MacOS/"
  let matchesBundle = { (execPath: String) -> Bool in
    let nfc = execPath.precomposedStringWithCanonicalMapping
    return nfc.hasPrefix(rawPrefix) || canonicalPath(nfc).hasPrefix(prefix)
  }

  var byPid: [pid_t: uid_t] = [:]
  let myUid = getuid()

  let estimated = darwinProcListAllPids(nil, 0)
  if estimated > 0 {
    var pids = [pid_t](repeating: 0, count: Int(estimated) + 64)
    let byteCount = Int32(pids.count * MemoryLayout<pid_t>.stride)
    let actualBytes = pids.withUnsafeMutableBytes { raw in
      darwinProcListAllPids(raw.baseAddress, byteCount)
    }
    if actualBytes > 0 {
      let count = min(pids.count, Int(actualBytes) / MemoryLayout<pid_t>.stride)
      for i in 0..<count {
        let pid = pids[i]
        guard pid > 0, !excludedPids.contains(pid) else { continue }
        guard let execPath = kernelExecutablePath(of: pid), matchesBundle(execPath) else { continue }
        let uid = processOwnerUid(pid) ?? myUid
        byPid[pid] = uid
      }
    }
  }

  let output = runCommand("/bin/ps", ["-axo", "uid=,pid=,comm="])
  if output.exitCode == 0 {
    for rawLine in output.stdout.split(whereSeparator: \.isNewline) {
      let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty else { continue }
      let parts = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
      guard parts.count == 3,
        let uidVal = UInt32(parts[0]),
        let pidVal = Int32(parts[1])
      else { continue }
      if excludedPids.contains(pidVal) || byPid[pidVal] != nil { continue }
      let comm = String(parts[2]).trimmingCharacters(in: .whitespaces)
      if matchesBundle(comm) {
        byPid[pidVal] = uid_t(uidVal)
      }
    }
  }
  return byPid.map { RunningInstance(uid: $0.value, pid: $0.key) }
}

private func isRealDirectory(_ path: String) -> (ok: Bool, dev: dev_t, err: Int32) {
  var st = stat()
  if lstat(path, &st) != 0 {
    return (false, 0, errno)
  }
  let isDir = (st.st_mode & S_IFMT) == S_IFDIR
  return (isDir, st.st_dev, 0)
}

private func writeLastError(_ plan: UpdatePlan, code: String, message: String, logger: Logger) {
  let installerExists: Bool = {
    guard let path = plan.installerPath, !path.isEmpty else { return false }
    return FileManager.default.fileExists(atPath: path)
  }()
  let payload = LastUpdateError(
    code: code,
    message: message,
    oldBuild: plan.oldBuild,
    newBuild: plan.newBuild,
    timestamp: isoNow(),
    canOpenInstaller: installerExists,
    installerPath: installerExists ? plan.installerPath : nil
  )
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
  guard let data = try? encoder.encode(payload) else {
    logger.log("ERROR failed to encode last-update-error.json")
    return
  }
  let url = URL(fileURLWithPath: plan.lastErrorFile)
  let dir = url.deletingLastPathComponent()
  try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  do {
    try data.write(to: url, options: .atomic)
    _ = chmod(plan.lastErrorFile, 0o600)
    logger.log("wrote last-update-error.json code=\(code)")
  } catch {
    logger.log("ERROR failed to write last-update-error.json: \(error)")
  }
}

private func updateLaunchServices(unregister oldPath: String?, register newPath: String, logger: Logger) {
  guard FileManager.default.isExecutableFile(atPath: lsregisterPath) else {
    logger.log("WARNING lsregister not found at \(lsregisterPath)")
    return
  }
  if let oldPath, !oldPath.isEmpty {
    let u = runCommand(lsregisterPath, ["-u", oldPath])
    logger.log("lsregister -u \(oldPath) exit=\(u.exitCode)")
  }
  let f = runCommand(lsregisterPath, ["-f", newPath])
  logger.log("lsregister -f \(newPath) exit=\(f.exitCode)")
}

private func cleanupStageDir(_ stageDir: String, logger: Logger) {
  guard FileManager.default.fileExists(atPath: stageDir) else { return }
  do {
    try FileManager.default.removeItem(atPath: stageDir)
    logger.log("removed stageDir \(stageDir)")
  } catch {
    logger.log("WARNING failed to remove stageDir \(stageDir): \(error)")
  }
}

/// 以單實例方式打開目標 App（不帶 `-n`）：既讓新版直接沿用使用者固定在程序坞上的圖示、不在程序坞外側產生第二個重複圖示，
/// 也能防止任何競態下同時拉起兩個同 Bundle ID 實例。
private func reopenApp(_ targetApp: String, logger: Logger) -> Bool {
  let res = runCommand("/usr/bin/open", [targetApp])
  logger.log("open \(targetApp) exit=\(res.exitCode) stderr=\(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
  return res.exitCode == 0
}

private func appManagementMessage(appName: String) -> String {
  "系统阻止了自动替换。请在「系统设置 → 隐私与安全性 → App 管理」中允许「\(appName)」后重试，或打开安装包手动替换。"
}

private func parsePlanPath() -> String? {
  let args = CommandLine.arguments
  guard args.count == 3, args[1] == "--plan", !args[2].isEmpty else { return nil }
  return args[2]
}

private func executePlan(_ plan: UpdatePlan) -> Int32 {
  let logger = Logger(path: plan.logFile)
  logger.log(
    "START parentPid=\(plan.parentPid) oldBuild=\(plan.oldBuild) newBuild=\(plan.newBuild) " +
    "targetApp=\(plan.targetApp) stagedApp=\(plan.stagedApp)"
  )

  // 1. 等候原 App 退出（最多 15 秒，絕不強殺原程序）。
  if plan.parentPid > 0 {
    let start = Date()
    var exited = false
    for _ in 0..<150 {
      let rc = kill(plan.parentPid, 0)
      if rc != 0 {
        let err = errno
        if err == ESRCH {
          let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
          logger.log("parent pid=\(plan.parentPid) exited after \(elapsedMs)ms")
          exited = true
          break
        }
        logger.log("ERROR kill(\(plan.parentPid), 0) failed errno=\(err) (\(String(cString: strerror(err))))")
        cleanupStageDir(plan.stageDir, logger: logger)
        writeLastError(plan, code: "replaceRolledBack", message: "等待原应用退出时发生错误，已取消自动替换。", logger: logger)
        return 1
      }
      usleep(100_000)
    }
    if !exited {
      logger.log("TIMEOUT parent pid=\(plan.parentPid) still alive after 15s; aborting without killing")
      cleanupStageDir(plan.stageDir, logger: logger)
      writeLastError(plan, code: "replaceRolledBack", message: "原应用未能在限定时间内退出，已取消本次自动替换。", logger: logger)
      return 1
    }
  }

  // 2. 替換前最終檢查：兩端皆須為真實目錄、同磁碟區，且無其他實例佔用目標 App。
  let targetCheck = isRealDirectory(plan.targetApp)
  let stagedCheck = isRealDirectory(plan.stagedApp)
  guard targetCheck.ok, stagedCheck.ok else {
    logger.log(
      "ABORT pre-swap dir check failed targetOk=\(targetCheck.ok)(err=\(targetCheck.err)) " +
      "stagedOk=\(stagedCheck.ok)(err=\(stagedCheck.err))"
    )
    cleanupStageDir(plan.stageDir, logger: logger)
    writeLastError(plan, code: "replaceRolledBack", message: "替换前检查未通过，已保留原版本。", logger: logger)
    _ = reopenApp(plan.targetApp, logger: logger)
    return 1
  }
  guard targetCheck.dev == stagedCheck.dev else {
    logger.log("ABORT cross-device swap rejected targetDev=\(targetCheck.dev) stagedDev=\(stagedCheck.dev)")
    cleanupStageDir(plan.stageDir, logger: logger)
    writeLastError(plan, code: "replaceRolledBack", message: "更新暂存目录与目标应用不在同一磁盘卷，已保留原版本。", logger: logger)
    _ = reopenApp(plan.targetApp, logger: logger)
    return 1
  }

  let selfPid = getpid()
  let others = runningInstances(of: plan.targetApp, excluding: [selfPid, plan.parentPid])
  if !others.isEmpty {
    let myUid = getuid()
    let hasOtherUser = others.contains { $0.uid != myUid }
    logger.log("ABORT other running instances detected count=\(others.count) otherUser=\(hasOtherUser)")
    cleanupStageDir(plan.stageDir, logger: logger)
    if hasOtherUser {
      writeLastError(
        plan,
        code: "otherInstanceOtherUser",
        message: "其他系统用户正在使用此应用，无法自动替换。请待其他用户退出后重试，或打开安装包手动更新。",
        logger: logger
      )
    } else {
      writeLastError(
        plan,
        code: "otherInstanceSameUser",
        message: "检测到此应用还有其他运行中的窗口实例，请关闭其他实例后重试，或打开安装包手动更新。",
        logger: logger
      )
    }
    _ = reopenApp(plan.targetApp, logger: logger)
    return 1
  }

  // 3. 原子交換：優先 renamex_np(..., RENAME_SWAP)；僅於 ENOTSUP/EINVAL 時退回同卷兩步 rename。
  var usedTwoStepRename = false
  var swappedOldPath = plan.stagedApp

  let swapRc = renamex_np(plan.stagedApp, plan.targetApp, UInt32(RENAME_SWAP))
  if swapRc == 0 {
    logger.log("renamex_np(RENAME_SWAP) succeeded")
  } else {
    let swapErr = errno
    logger.log("renamex_np(RENAME_SWAP) failed errno=\(swapErr) (\(String(cString: strerror(swapErr))))")
    if swapErr == ENOTSUP || swapErr == EINVAL {
      let backupApp = (plan.stageDir as NSString).appendingPathComponent(".backup.app")
      try? FileManager.default.removeItem(atPath: backupApp)
      if rename(plan.targetApp, backupApp) != 0 {
        let r1Err = errno
        logger.log("fallback rename(target -> backup) failed errno=\(r1Err) (\(String(cString: strerror(r1Err))))")
        let code = r1Err == EPERM ? "appManagementDenied" : "replaceRolledBack"
        let msg = r1Err == EPERM
          ? appManagementMessage(appName: plan.appName)
          : "替换应用目录失败，已保留原版本。"
        cleanupStageDir(plan.stageDir, logger: logger)
        writeLastError(plan, code: code, message: msg, logger: logger)
        _ = reopenApp(plan.targetApp, logger: logger)
        return 1
      }
      if rename(plan.stagedApp, plan.targetApp) != 0 {
        let r2Err = errno
        logger.log("fallback rename(staged -> target) failed errno=\(r2Err) (\(String(cString: strerror(r2Err))))")
        let restoreRc = rename(backupApp, plan.targetApp)
        logger.log("fallback restore(backup -> target) rc=\(restoreRc) errno=\(restoreRc == 0 ? 0 : errno)")
        let code = r2Err == EPERM ? "appManagementDenied" : "replaceRolledBack"
        let msg = r2Err == EPERM
          ? appManagementMessage(appName: plan.appName)
          : "写入新版应用目录失败，已恢复原版本。"
        cleanupStageDir(plan.stageDir, logger: logger)
        writeLastError(plan, code: code, message: msg, logger: logger)
        _ = reopenApp(plan.targetApp, logger: logger)
        return 1
      }
      usedTwoStepRename = true
      swappedOldPath = backupApp
      logger.log("fallback two-step rename succeeded backup=\(backupApp)")
    } else if swapErr == EPERM {
      cleanupStageDir(plan.stageDir, logger: logger)
      writeLastError(plan, code: "appManagementDenied", message: appManagementMessage(appName: plan.appName), logger: logger)
      _ = reopenApp(plan.targetApp, logger: logger)
      return 1
    } else {
      cleanupStageDir(plan.stageDir, logger: logger)
      writeLastError(plan, code: "replaceRolledBack", message: "替换应用目录失败，已保留原版本。", logger: logger)
      _ = reopenApp(plan.targetApp, logger: logger)
      return 1
    }
  }

  // 3b. 若原目錄為已退役的舊包名「Tap-Code 客户端.app」，且新版 Info.plist 的 CFBundleName 已改為「Tap Code」，
  // 在同層尚無「Tap Code.app」時一併將安裝目錄平滑重命名為「Tap Code.app」（若後續啟動失敗回滾則先還原原名）。
  var activeTargetApp = plan.targetApp
  var migratedBundleName = false
  let targetURL = URL(fileURLWithPath: plan.targetApp)
  if targetURL.lastPathComponent == "Tap-Code 客户端.app",
    let newPlist = NSDictionary(contentsOf: targetURL.appendingPathComponent("Contents/Info.plist")),
    let newBundleName = (newPlist["CFBundleName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
    !newBundleName.isEmpty,
    !newBundleName.contains("/"),
    !newBundleName.contains(".."),
    newBundleName != "Tap-Code 客户端"
  {
    let desiredPath = targetURL.deletingLastPathComponent().appendingPathComponent("\(newBundleName).app").path
    var existingStat = stat()
    if lstat(desiredPath, &existingStat) != 0 && errno == ENOENT {
      if rename(plan.targetApp, desiredPath) == 0 {
        activeTargetApp = desiredPath
        migratedBundleName = true
        logger.log("migrated app bundle filename \(plan.targetApp) -> \(desiredPath)")
      } else {
        let renErr = errno
        logger.log("WARNING bundle filename migration skipped errno=\(renErr) (\(String(cString: strerror(renErr))))")
      }
    }
  }

  // 4. 更新 LaunchServices 登記，避免 tapcode:// 或圖示誤指舊版備份或已改名的舊路徑。
  if migratedBundleName {
    updateLaunchServices(unregister: plan.targetApp, register: activeTargetApp, logger: logger)
  }
  updateLaunchServices(unregister: swappedOldPath, register: activeTargetApp, logger: logger)

  // 5. 清空舊的 launched-build，啟動新版並等待最長 12 秒確認新版寫出相符建置號且穩定存活。
  try? FileManager.default.removeItem(atPath: plan.launchedBuildFile)
  if plan.parentPid > 0 {
    // 給 launchservicesd 與程序坞一小段收尾時間，確保舊實例的 LSASN 已註銷，不帶 -n 的 open 能立即綁回原程序坞圖示。
    usleep(150_000)
  }
  var newVersionAlive = false
  if reopenApp(activeTargetApp, logger: logger) {
    let expected = String(plan.newBuild)
    for attempt in 1...60 {
      if let raw = try? String(contentsOfFile: plan.launchedBuildFile, encoding: .utf8) {
        let recorded = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if recorded == expected {
          // 寫出 launched-build 後稍候 500 ms 複查程序是否仍在執行，攔截啟動後立即閃退。
          usleep(500_000)
          let live = runningInstances(of: activeTargetApp, excluding: [selfPid])
          if !live.isEmpty {
            logger.log("verified new build \(expected) alive at attempt \(attempt) pids=\(live.map { $0.pid })")
            newVersionAlive = true
            break
          }
          logger.log("WARNING launched-build matched \(expected) at attempt \(attempt) but process exited immediately")
          break
        }
      }
      // 若第一次 open 恰逢 launchservicesd 尚未完成舊實例註銷而未拉起新程序，於 1.6 秒處重試一次（不帶 -n 不會多開）。
      if attempt == 8 && runningInstances(of: activeTargetApp, excluding: [selfPid]).isEmpty {
        logger.log("no running target instance yet at attempt \(attempt); retrying open once")
        _ = reopenApp(activeTargetApp, logger: logger)
      }
      usleep(200_000)
    }
    // 若機器負載較高、12 秒內視窗尚未寫完 launched-build，但新版程序確實已在 activeTargetApp 下穩定運行，切勿在運行中的新版上覆蓋回滾。
    if !newVersionAlive {
      let liveAfterWait = runningInstances(of: activeTargetApp, excluding: [selfPid])
      if !liveAfterWait.isEmpty {
        logger.log("targetApp process alive after initial window wait pids=\(liveAfterWait.map { $0.pid }); waiting extra 5s")
        for extra in 1...25 {
          if let raw = try? String(contentsOfFile: plan.launchedBuildFile, encoding: .utf8),
            raw.trimmingCharacters(in: .whitespacesAndNewlines) == expected
          {
            logger.log("verified new build \(expected) alive during extended wait step \(extra)")
            newVersionAlive = true
            break
          }
          usleep(200_000)
        }
        if !newVersionAlive && !runningInstances(of: activeTargetApp, excluding: [selfPid]).isEmpty {
          logger.log("targetApp process remained alive throughout extended wait; treating launch as succeeded to avoid live rollback")
          newVersionAlive = true
        }
      }
    }
  }

  if newVersionAlive {
    // 6a. 成功：清理舊版備份、本次更新快取與過往錯誤檔。
    cleanupStageDir(plan.stageDir, logger: logger)
    try? FileManager.default.removeItem(atPath: plan.lastErrorFile)
    do {
      try FileManager.default.removeItem(atPath: plan.cacheDir)
      logger.log("removed cacheDir \(plan.cacheDir)")
    } catch {
      logger.log("WARNING failed to remove cacheDir \(plan.cacheDir): \(error)")
    }
    logger.log("DONE status=ok newBuild=\(plan.newBuild) targetApp=\(activeTargetApp)")
    return 0
  }

  // 6b. 失敗回滾：若曾遷移包名先還原舊名，再把舊版換回原位、刷新 LaunchServices、記錄失敗原因並重開舊版。
  logger.log("ROLLBACK new build \(plan.newBuild) failed to launch or stay alive; restoring old build \(plan.oldBuild)")
  var rollbackCode = "replaceRolledBack"
  var rollbackMsg = "新版客户端未能正常启动，已自动恢复原版本。"

  if migratedBundleName {
    let undoRc = rename(activeTargetApp, plan.targetApp)
    logger.log("rollback bundle filename \(activeTargetApp) -> \(plan.targetApp) rc=\(undoRc) errno=\(undoRc == 0 ? 0 : errno)")
  }

  if !usedTwoStepRename {
    let rbRc = renamex_np(swappedOldPath, plan.targetApp, UInt32(RENAME_SWAP))
    if rbRc != 0 {
      let rbErr = errno
      logger.log("ERROR rollback renamex_np failed errno=\(rbErr) (\(String(cString: strerror(rbErr))))")
      if rbErr == EPERM {
        rollbackCode = "appManagementDenied"
        rollbackMsg = appManagementMessage(appName: plan.appName)
      }
    } else {
      logger.log("rollback renamex_np succeeded")
    }
  } else {
    let failedNew = (plan.stageDir as NSString).appendingPathComponent(".failed-new.app")
    try? FileManager.default.removeItem(atPath: failedNew)
    let m1 = rename(plan.targetApp, failedNew)
    let m2 = rename(swappedOldPath, plan.targetApp)
    logger.log("rollback two-step rename m1=\(m1) m2=\(m2)")
  }

  if migratedBundleName {
    updateLaunchServices(unregister: activeTargetApp, register: plan.targetApp, logger: logger)
  }
  updateLaunchServices(unregister: swappedOldPath, register: plan.targetApp, logger: logger)
  cleanupStageDir(plan.stageDir, logger: logger)
  // 失敗回滾時保留已驗簽的 DMG 供使用者必要時手動打開，只清除 plan.json 與 helper 副本。
  let planFile = (plan.cacheDir as NSString).appendingPathComponent("plan.json")
  let helperCopy = (plan.cacheDir as NSString).appendingPathComponent("tap-code-updater")
  try? FileManager.default.removeItem(atPath: planFile)
  try? FileManager.default.removeItem(atPath: helperCopy)

  writeLastError(plan, code: rollbackCode, message: rollbackMsg, logger: logger)
  _ = reopenApp(plan.targetApp, logger: logger)
  logger.log("DONE status=rolled_back code=\(rollbackCode)")
  return 1
}

guard let planPath = parsePlanPath() else {
  fputs("usage: tap-code-updater --plan <plan.json>\n", stderr)
  exit(2)
}

do {
  let data = try Data(contentsOf: URL(fileURLWithPath: planPath))
  let plan = try JSONDecoder().decode(UpdatePlan.self, from: data)
  exit(executePlan(plan))
} catch {
  fputs("tap-code-updater: failed to load plan: \(error)\n", stderr)
  exit(2)
}
