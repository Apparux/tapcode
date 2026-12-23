import Cocoa
import CryptoKit
import Darwin
import FlutterMacOS
import Foundation

// macOS 用戶端在 App 內自己更新原生實作（通道 `tap-code/self-update`）：
// 負責環境預檢（含 App 管理 EPERM）、HTTPS 續傳下載、大小／SHA-256／CryptoKit SSHSIG(Ed25519) 驗簽、
// 唯讀掛載 DMG 與新 App 內容核對、同磁碟區預備，以及複製並啟動獨立小程序 tap-code-updater。
// 所有測試用覆寫嚴格包於 #if DEBUG，正式建置不存在任何繞過 HTTPS 或驗簽之路徑。

// MARK: - 狀態與錯誤碼定義（與 app/lib/platform/self_update.dart 一致）

enum SelfUpdatePhase: String {
  case idle
  case checking
  case downloading
  case verifying
  case staging
  case readyToRestart
  case restarting
  case manualRequired
  case failed
}

enum SelfUpdateErrorCode: String {
  case notWritable
  case appManagementDenied
  case readOnlyLocation
  case inDownloadsFolder
  case otherInstanceSameUser
  case otherInstanceOtherUser
  case insufficientSpace
  case invalidRequest
  case insecureUrl
  case missingSignature
  case downloadFailed
  case cancelled
  case checksumMismatch
  case signatureInvalid
  case mountFailed
  case bundleInvalid
  case stageFailed
  case helperMissing
  case restartFailed
  case replaceRolledBack
  case busy
}

struct SelfUpdateStateSnapshot {
  var phase: SelfUpdatePhase = .idle
  var build: Int?
  var version: String?
  var name: String?
  var receivedBytes: Int64 = 0
  var totalBytes: Int64 = 0
  var canOpenInstaller: Bool = false
  var canRetry: Bool = false
  var errorCode: SelfUpdateErrorCode?
  var message: String?
  var requiredBytes: Int64?

  func toDictionary() -> [String: Any] {
    var dict: [String: Any] = [
      "phase": phase.rawValue,
      "receivedBytes": receivedBytes,
      "totalBytes": totalBytes,
      "canOpenInstaller": canOpenInstaller,
      "canRetry": canRetry,
    ]
    if let build { dict["build"] = build }
    if let version { dict["version"] = version }
    if let name { dict["name"] = name }
    if let errorCode { dict["errorCode"] = errorCode.rawValue }
    if let message { dict["message"] = message }
    if let requiredBytes { dict["requiredBytes"] = requiredBytes }
    return dict
  }
}

struct SelfUpdatePreflightResult {
  let canAutoUpdate: Bool
  let ownBuild: Int
  let appPath: String
  let reasonCode: SelfUpdateErrorCode?
  let message: String?
  let requiredBytes: Int64?

  func toDictionary() -> [String: Any] {
    var dict: [String: Any] = [
      "supported": true,
      "canAutoUpdate": canAutoUpdate,
      "ownBuild": ownBuild,
      "appPath": appPath,
    ]
    if let reasonCode { dict["reasonCode"] = reasonCode.rawValue }
    if let message { dict["message"] = message }
    if let requiredBytes { dict["requiredBytes"] = requiredBytes }
    return dict
  }
}

struct SelfUpdateRequestParams {
  let build: Int
  let version: String?
  let name: String
  let size: Int64
  let url: String
  let sha256Url: String
  let sigUrl: String
  let downloadOnly: Bool
  let allowChannelSwitch: Bool
}

// MARK: - 執行期安全策略（測試覆寫嚴格限於 #if DEBUG）

struct SelfUpdateRuntimePolicy {
  let allowLocalHttp: Bool
  let trustedPubkeys: [[UInt8]]
  let simulateLowSpaceBytes: Int64?
  let simulateDownloadsFolder: Bool
  let allowTempLocation: Bool

  static func current() -> SelfUpdateRuntimePolicy {
    #if DEBUG
      let env = ProcessInfo.processInfo.environment
      let allowHttp = env["TAP_CODE_SELF_UPDATE_ALLOW_LOCAL_HTTP"] == "1"
      let pubkeys: [[UInt8]]
      if let testPubkeysPath = env["TAP_CODE_SELF_UPDATE_TEST_PUBKEYS_FILE"],
        !testPubkeysPath.isEmpty,
        let parsed = SSHSigVerifier.loadPubkeysFile(atPath: testPubkeysPath),
        !parsed.isEmpty
      {
        pubkeys = parsed
      } else {
        pubkeys = SelfUpdateEmbeddedPubkeys.keys
      }
      let lowSpace = env["TAP_CODE_SELF_UPDATE_TEST_SIMULATE_LOW_SPACE_BYTES"].flatMap(Int64.init)
      let simDownloads = env["TAP_CODE_SELF_UPDATE_TEST_SIMULATE_DOWNLOADS"] == "1"
      let allowTemp = env["TAP_CODE_SELF_UPDATE_TEST_ALLOW_TEMP_LOCATION"] == "1"
      return SelfUpdateRuntimePolicy(
        allowLocalHttp: allowHttp,
        trustedPubkeys: pubkeys,
        simulateLowSpaceBytes: lowSpace,
        simulateDownloadsFolder: simDownloads,
        allowTempLocation: allowTemp
      )
    #else
      return SelfUpdateRuntimePolicy(
        allowLocalHttp: false,
        trustedPubkeys: SelfUpdateEmbeddedPubkeys.keys,
        simulateLowSpaceBytes: nil,
        simulateDownloadsFolder: false,
        allowTempLocation: false
      )
    #endif
  }
}

// MARK: - 純邏輯校驗器（URL、檔名、SHA-256、SSHSIG Ed25519、Bundle 與符號連結）

enum SelfUpdateLimits {
  static let maxMetadataBytes: Int = 64 * 1024
  static let maxDmgBytes: Int64 = 512 * 1024 * 1024
  static let maxRedirects: Int = 5
  static let minCacheSpaceBytes: Int64 = 300 * 1024 * 1024
  static let targetExtraSpaceBytes: Int64 = 200 * 1024 * 1024
}

enum SelfUpdateURLValidator {
  private static func isLocalHost(_ host: String) -> Bool {
    let lower = host.lowercased()
    return lower == "127.0.0.1" || lower == "localhost"
  }

  /// 正式建置下僅接受 https://；僅於 #if DEBUG 且顯式啟用本機測試開關時允許 http://127.0.0.1 或 localhost。
  static func validateInitialURL(_ raw: String, allowLocalHttp: Bool) -> URL? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(),
      let host = url.host, !host.isEmpty
    else { return nil }
    if scheme == "https" {
      return url
    }
    #if DEBUG
      if allowLocalHttp && scheme == "http" && isLocalHost(host) {
        return url
      }
    #endif
    return nil
  }

  /// 轉址驗證：最多 5 次，且原始為 https 時嚴禁降級為 http。
  static func validateRedirect(from original: URL, to next: URL, redirectCount: Int, allowLocalHttp: Bool) -> Bool {
    guard redirectCount <= SelfUpdateLimits.maxRedirects else { return false }
    guard let origScheme = original.scheme?.lowercased(),
      let nextScheme = next.scheme?.lowercased(),
      let nextHost = next.host, !nextHost.isEmpty
    else { return false }
    if nextScheme == "https" {
      return true
    }
    #if DEBUG
      if allowLocalHttp && origScheme == "http" && nextScheme == "http" && isLocalHost(nextHost) {
        return true
      }
    #endif
    return false
  }
}

enum SelfUpdateNameValidator {
  /// 檢查附件檔名為單一安全 .dmg 檔名（無路徑分隔、無 ..、無控制字元、不以點開頭）。
  static func isSafeDmgName(_ name: String) -> Bool {
    guard !name.isEmpty, name.utf8.count <= 200 else { return false }
    guard !name.hasPrefix("."), name.lowercased().hasSuffix(".dmg") else { return false }
    if name.contains("/") || name.contains("\\") || name.contains("..") {
      return false
    }
    for scalar in name.unicodeScalars {
      if scalar.value < 0x20 || scalar.value == 0x7F {
        return false
      }
    }
    return true
  }
}

enum SelfUpdateSha256Parser {
  enum ParseError: Error, Equatable {
    case tooLarge
    case invalidUtf8
    case invalidFormat
    case filenameMismatch
  }

  /// 解析 .sha256 文字：僅允許單一有效行，前 64 字元為十六進位；若附檔名須嚴格等於 expectedFilename。
  static func parse(data: Data, expectedFilename: String) throws -> String {
    guard data.count <= SelfUpdateLimits.maxMetadataBytes else { throw ParseError.tooLarge }
    guard let text = String(data: data, encoding: .utf8) else { throw ParseError.invalidUtf8 }
    let lines = text
      .split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    guard lines.count == 1 else { throw ParseError.invalidFormat }
    let line = lines[0]
    let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
    guard let hexSub = parts.first else { throw ParseError.invalidFormat }
    let hex = String(hexSub)
    guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else {
      throw ParseError.invalidFormat
    }
    if parts.count == 2 {
      var fileField = String(parts[1]).trimmingCharacters(in: .whitespaces)
      if fileField.hasPrefix("*") {
        fileField.removeFirst()
      }
      guard !fileField.isEmpty, fileField == expectedFilename else {
        throw ParseError.filenameMismatch
      }
    }
    return hex.lowercased()
  }

  /// 串流計算檔案 SHA-256（1 MiB 分塊，避免把整個 DMG 載入記憶體）。
  static func sha256Hex(of fileURL: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
      let chunk = try autoreleasepool { () -> Data in
        try handle.read(upToCount: 1024 * 1024) ?? Data()
      }
      if chunk.isEmpty { break }
      hasher.update(data: chunk)
    }
    let digest = hasher.finalize()
    return digest.map { String(format: "%02x", $0) }.joined()
  }
}

/// 純 Swift + CryptoKit 之 OpenSSH SSHSIG（Ed25519 + SHA-512）解析與驗簽器，不呼叫外部 ssh-keygen。
enum SSHSigVerifier {
  static let macOSNamespace = "tap-code-update-macos"
  static let beginMarker = "-----BEGIN SSH SIGNATURE-----"
  static let endMarker = "-----END SSH SIGNATURE-----"

  enum VerifyError: Error, Equatable {
    case tooLarge
    case invalidArmor
    case invalidBase64
    case invalidMagic
    case unsupportedVersion
    case invalidPublicKey
    case untrustedPublicKey
    case namespaceMismatch
    case reservedNotEmpty
    case unsupportedHashAlgorithm
    case invalidSignatureFormat
    case trailingBytes
    case fileReadError
    case signatureMismatch
  }

  struct ParsedSignature: Equatable {
    let rawPublicKey: Data
    let namespace: String
    let hashAlgorithm: String
    let rawSignature: Data
  }

  private struct BinaryReader {
    let data: Data
    var offset: Int = 0

    var remaining: Int { data.count - offset }

    mutating func readBytes(_ count: Int) -> Data? {
      guard count >= 0, count <= remaining else { return nil }
      let slice = data[offset..<(offset + count)]
      offset += count
      return Data(slice)
    }

    mutating func readUInt32() -> UInt32? {
      guard let bytes = readBytes(4) else { return nil }
      var val: UInt32 = 0
      for byte in bytes {
        val = (val << 8) | UInt32(byte)
      }
      return val
    }

    mutating func readSSHString() -> Data? {
      guard let len = readUInt32() else { return nil }
      guard len <= UInt32(remaining) else { return nil }
      return readBytes(Int(len))
    }
  }

  private static func appendSSHString(_ bytes: Data, to out: inout Data) {
    var len = UInt32(bytes.count).bigEndian
    withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
    out.append(bytes)
  }

  private static func appendSSHString(_ text: String, to out: inout Data) {
    appendSSHString(Data(text.utf8), to: &out)
  }

  /// 解析單行 OpenSSH `ssh-ed25519 <base64> [comment]` 公鑰為 32 位元組原始公鑰。
  static func parseOpenSSHPublicKeyLine(_ line: String) -> [UInt8]? {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
    let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
    guard parts.count >= 2, parts[0] == "ssh-ed25519",
      let blob = Data(base64Encoded: String(parts[1]))
    else { return nil }
    var reader = BinaryReader(data: blob)
    guard let keyType = reader.readSSHString(),
      keyType == Data("ssh-ed25519".utf8),
      let rawKey = reader.readSSHString(),
      rawKey.count == 32,
      reader.remaining == 0
    else { return nil }
    return [UInt8](rawKey)
  }

  #if DEBUG
    static func loadPubkeysFile(atPath path: String) -> [[UInt8]]? {
      guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
      var keys: [[UInt8]] = []
      for line in content.split(whereSeparator: \.isNewline) {
        if let parsed = parseOpenSSHPublicKeyLine(String(line)) {
          keys.append(parsed)
        }
      }
      return keys
    }
  #endif

  /// 解析 .sig ASCII armor 與 SSHSIG 二進位欄位，並於下載 DMG 前即核對版本、namespace、sha512 與內嵌公鑰清單。
  static func parseAndCheckHeader(
    sigData: Data,
    expectedNamespace: String = macOSNamespace,
    trustedPubkeys: [[UInt8]]
  ) throws -> ParsedSignature {
    guard sigData.count <= SelfUpdateLimits.maxMetadataBytes else { throw VerifyError.tooLarge }
    guard let text = String(data: sigData, encoding: .utf8) else { throw VerifyError.invalidArmor }

    let nonEmptyLines = text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }

    guard nonEmptyLines.count >= 3,
      nonEmptyLines.first == beginMarker,
      nonEmptyLines.last == endMarker
    else {
      throw VerifyError.invalidArmor
    }

    let middleLines = nonEmptyLines.dropFirst().dropLast()
    if middleLines.contains(where: { $0 == beginMarker || $0 == endMarker }) {
      throw VerifyError.invalidArmor
    }
    let b64 = middleLines.joined()
    guard let blob = Data(base64Encoded: b64) else {
      throw VerifyError.invalidBase64
    }

    var reader = BinaryReader(data: blob)
    guard let magic = reader.readBytes(6), magic == Data("SSHSIG".utf8) else {
      throw VerifyError.invalidMagic
    }
    guard let version = reader.readUInt32(), version == 1 else {
      throw VerifyError.unsupportedVersion
    }

    // publickey blob: string("ssh-ed25519") || string(<32 bytes>)
    guard let pubkeyBlob = reader.readSSHString() else { throw VerifyError.invalidPublicKey }
    var pkReader = BinaryReader(data: pubkeyBlob)
    guard let pkType = pkReader.readSSHString(),
      pkType == Data("ssh-ed25519".utf8),
      let rawPubkey = pkReader.readSSHString(),
      rawPubkey.count == 32,
      pkReader.remaining == 0
    else {
      throw VerifyError.invalidPublicKey
    }

    guard let nsData = reader.readSSHString(),
      let namespace = String(data: nsData, encoding: .utf8)
    else {
      throw VerifyError.namespaceMismatch
    }
    guard namespace == expectedNamespace else {
      throw VerifyError.namespaceMismatch
    }

    guard let reserved = reader.readSSHString(), reserved.isEmpty else {
      throw VerifyError.reservedNotEmpty
    }

    guard let hashData = reader.readSSHString(),
      let hashAlg = String(data: hashData, encoding: .utf8),
      hashAlg == "sha512"
    else {
      throw VerifyError.unsupportedHashAlgorithm
    }

    // signature blob: string("ssh-ed25519") || string(<64 bytes>)
    guard let sigBlob = reader.readSSHString() else { throw VerifyError.invalidSignatureFormat }
    var sigReader = BinaryReader(data: sigBlob)
    guard let sigType = sigReader.readSSHString(),
      sigType == Data("ssh-ed25519".utf8),
      let rawSig = sigReader.readSSHString(),
      rawSig.count == 64,
      sigReader.remaining == 0
    else {
      throw VerifyError.invalidSignatureFormat
    }

    guard reader.remaining == 0 else {
      throw VerifyError.trailingBytes
    }

    // 公鑰必須存在於內嵌公鑰清單（支援輪替期最多兩把公鑰）。
    let pubkeyBytes = [UInt8](rawPubkey)
    guard trustedPubkeys.contains(where: { $0 == pubkeyBytes }) else {
      throw VerifyError.untrustedPublicKey
    }

    return ParsedSignature(
      rawPublicKey: rawPubkey,
      namespace: namespace,
      hashAlgorithm: hashAlg,
      rawSignature: rawSig
    )
  }

  /// 對檔案串流計算 SHA-512，組裝 OpenSSH SSHSIG 待簽資料並以 CryptoKit 驗證 Ed25519 簽章。
  static func verifyFile(fileURL: URL, parsed: ParsedSignature) throws {
    let digest: Data
    do {
      let handle = try FileHandle(forReadingFrom: fileURL)
      defer { try? handle.close() }
      var hasher = SHA512()
      while true {
        let chunk = try autoreleasepool { () -> Data in
          try handle.read(upToCount: 1024 * 1024) ?? Data()
        }
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
      }
      digest = Data(hasher.finalize())
    } catch {
      throw VerifyError.fileReadError
    }

    try verifyDigest(sha512Digest: digest, parsed: parsed)
  }

  /// 對已算出的 SHA-512 雜湊驗證簽章（供單元測試與 verifyFile 共用）。
  static func verifyDigest(sha512Digest: Data, parsed: ParsedSignature) throws {
    guard sha512Digest.count == 64 else { throw VerifyError.signatureMismatch }
    var signedData = Data("SSHSIG".utf8)
    appendSSHString(parsed.namespace, to: &signedData)
    appendSSHString("", to: &signedData)
    appendSSHString(parsed.hashAlgorithm, to: &signedData)
    appendSSHString(sha512Digest, to: &signedData)

    let key: Curve25519.Signing.PublicKey
    do {
      key = try Curve25519.Signing.PublicKey(rawRepresentation: parsed.rawPublicKey)
    } catch {
      throw VerifyError.invalidPublicKey
    }
    guard key.isValidSignature(parsed.rawSignature, for: signedData) else {
      throw VerifyError.signatureMismatch
    }
  }
}

// MARK: - 子程序與 App Bundle 內容核對

@_silgen_name("proc_listallpids")
private func selfUpdateProcListAllPids(_ buffer: UnsafeMutableRawPointer?, _ buffersize: Int32) -> Int32

@_silgen_name("proc_pidpath")
private func selfUpdateProcPidPath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer?, _ buffersize: UInt32) -> Int32

private struct SubprocessResult {
  let exitCode: Int32
  let stdout: String
  let stderr: String
}

private func runSubprocess(_ executable: String, _ arguments: [String]) -> SubprocessResult {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: executable)
  process.arguments = arguments
  // 確保 ps 等命令列工具在 GUI 無 LANG 環境下仍以 UTF-8 輸出中文路徑（「客户端」），不發生 vis(3) M-eM-.M-" 轉義。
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
    return SubprocessResult(exitCode: -1, stdout: "", stderr: "\(error)")
  }
  // 必須在 waitUntilExit 之前並行讀空 stdout 與 stderr，避免輸出超過 64 KiB 管線緩衝造成死鎖（如 ps -axo、hdiutil info）。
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
  return SubprocessResult(
    exitCode: process.terminationStatus,
    stdout: String(data: outData, encoding: .utf8) ?? "",
    stderr: String(data: errData, encoding: .utf8) ?? ""
  )
}

enum BundleInspector {
  enum InspectError: Error, Equatable {
    case notADirectory
    case missingInfoPlist
    case bundleIdMismatch(expected: String, actual: String)
    case buildNotNewer(current: Int, candidate: Int)
    case missingExecutable
    case unsupportedArchitecture(String)
    case symlinkEscape(String)
    case codesignFailed(String)
  }

  /// 以 POSIX realpath 取得真實路徑（避免 Foundation resolvingSymlinksInPath 在 /private/var 與 /var 間不一致）。
  private static func realPath(_ path: String) -> String {
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
    if let resolved = Darwin.realpath(path, &buf) {
      return String(cString: resolved)
    }
    return URL(fileURLWithPath: path).standardizedFileURL.path
  }

  /// 檢查 appURL 內所有符號連結，禁止絕對路徑連結及任何逃出 appURL 邊界之相對連結。
  static func verifySymlinksContained(within appURL: URL) throws {
    var rootStat = stat()
    guard lstat(appURL.path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
      throw InspectError.notADirectory
    }
    let rootReal = realPath(appURL.path)
    let rootPrefix = rootReal.hasSuffix("/") ? rootReal : rootReal + "/"

    guard let enumerator = FileManager.default.enumerator(
      at: URL(fileURLWithPath: rootReal),
      includingPropertiesForKeys: [.isSymbolicLinkKey],
      options: []
    ) else {
      throw InspectError.notADirectory
    }

    for case let itemURL as URL in enumerator {
      let itemPath = itemURL.path
      var st = stat()
      guard lstat(itemPath, &st) == 0 else { continue }
      guard (st.st_mode & S_IFMT) == S_IFLNK else { continue }

      // 1. 讀取原始連結目標，拒絕空字串與絕對路徑。
      var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
      let len = readlink(itemPath, &buf, Int(PATH_MAX))
      guard len > 0 else { throw InspectError.symlinkEscape(itemPath) }
      buf[len] = 0
      let rawTarget = String(cString: buf)
      if rawTarget.isEmpty || rawTarget.hasPrefix("/") {
        throw InspectError.symlinkEscape("\(itemPath) -> \(rawTarget)")
      }

      // 2. 以父目錄的真實路徑推算連結在 app 內的相對位置，並用純詞法棧確認無任何步驟逃出邊界。
      let parentReal = realPath(itemURL.deletingLastPathComponent().path)
      let relParent: String
      if parentReal == rootReal {
        relParent = ""
      } else if parentReal.hasPrefix(rootPrefix) {
        relParent = String(parentReal.dropFirst(rootPrefix.count))
      } else {
        throw InspectError.symlinkEscape(itemPath)
      }
      let relLink = relParent.isEmpty ? itemURL.lastPathComponent : "\(relParent)/\(itemURL.lastPathComponent)"
      var stack = relParent
        .split(separator: "/")
        .map(String.init)
        .filter { !$0.isEmpty && $0 != "." }
      for comp in rawTarget.split(separator: "/").map(String.init) {
        if comp.isEmpty || comp == "." { continue }
        if comp == ".." {
          guard !stack.isEmpty else {
            throw InspectError.symlinkEscape("\(relLink) -> \(rawTarget)")
          }
          stack.removeLast()
        } else {
          stack.append(comp)
        }
      }

      // 3. 若連結目標實際存在於檔案系統，以 POSIX realpath 驗證最終目標仍位於 app 根目錄內（防多層鏈式逃逸）。
      var targetBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
      if let resolvedPtr = Darwin.realpath(itemPath, &targetBuf) {
        let resolved = String(cString: resolvedPtr)
        if resolved != rootReal && !resolved.hasPrefix(rootPrefix) {
          throw InspectError.symlinkEscape("\(relLink) -> \(resolved)")
        }
      }
    }
  }

  /// 完整核對 DMG 內新 App：真實目錄、Info.plist（bundleId／CFBundleVersion 嚴格較大／arm64 執行檔）、
  /// 符號連結不逃逸與 codesign --verify --deep --strict。
  static func inspectAppBundle(
    at appURL: URL,
    expectedBundleId: String,
    currentBuild: Int,
    expectedBuild: Int? = nil,
    allowChannelSwitch: Bool = false,
    requireCodesign: Bool = true,
    requireArm64: Bool = true
  ) throws -> Int {
    var st = stat()
    guard lstat(appURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
      throw InspectError.notADirectory
    }

    let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
    guard let plist = NSDictionary(contentsOf: plistURL) else {
      throw InspectError.missingInfoPlist
    }
    let bundleId = (plist["CFBundleIdentifier"] as? String) ?? ""
    guard bundleId == expectedBundleId else {
      throw InspectError.bundleIdMismatch(expected: expectedBundleId, actual: bundleId)
    }

    let versionStr = (plist["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard let candidateBuild = Int(versionStr),
      allowChannelSwitch
        ? (candidateBuild > 0 && candidateBuild != currentBuild && (expectedBuild == nil || candidateBuild == expectedBuild))
        : (candidateBuild > currentBuild)
    else {
      throw InspectError.buildNotNewer(current: currentBuild, candidate: Int(versionStr) ?? 0)
    }

    guard let executableName = plist["CFBundleExecutable"] as? String,
      !executableName.isEmpty,
      !executableName.contains("/"),
      !executableName.contains("..")
    else {
      throw InspectError.missingExecutable
    }
    let execURL = appURL.appendingPathComponent("Contents/MacOS/\(executableName)")
    var execStat = stat()
    guard lstat(execURL.path, &execStat) == 0,
      (execStat.st_mode & S_IFMT) == S_IFREG,
      access(execURL.path, X_OK) == 0
    else {
      throw InspectError.missingExecutable
    }

    if requireArm64 {
      let lipo = runSubprocess("/usr/bin/lipo", ["-archs", execURL.path])
      let archs = lipo.stdout.split(whereSeparator: { $0.isWhitespace }).map(String.init)
      guard lipo.exitCode == 0, archs.contains("arm64") else {
        throw InspectError.unsupportedArchitecture(lipo.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
      }
    }

    try verifySymlinksContained(within: appURL)

    if requireCodesign {
      let cs = runSubprocess("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
      guard cs.exitCode == 0 else {
        throw InspectError.codesignFailed(cs.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
      }
    }

    return candidateBuild
  }
}

// MARK: - 第 5 節與第 12 節環境預檢

enum SelfUpdatePreflightChecker {
  struct Environment {
    let appURL: URL
    let appName: String
    let ownBuild: Int
    let ownPid: pid_t
    let ownUid: uid_t
    let cacheRootURL: URL
    let downloadsURL: URL?
    let allowTempLocation: Bool
    let simulateDownloadsFolder: Bool
    let simulateLowSpaceBytes: Int64?
    /// 測試時可替換的「取得執行中同路徑實例」回調。
    let runningInstancesProvider: (URL, pid_t) -> [(uid: uid_t, pid: pid_t)]
    /// 測試時可替換的「列出掛載中的磁碟映像掛載點」回調。
    let dmgMountPointsProvider: () -> [String]
    /// 測試時可替換的「探測磁碟可用空間」回調。
    let availableSpaceProvider: (URL) -> Int64?
    /// 測試時可替換的「計算目錄大小」回調。
    let directorySizeProvider: (URL) -> Int64
  }

  static func liveEnvironment(policy: SelfUpdateRuntimePolicy) -> Environment {
    let bundle = Bundle.main
    let appURL = bundle.bundleURL.standardizedFileURL
    let appName = (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
      ?? appURL.deletingPathExtension().lastPathComponent
    let buildStr = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
    let ownBuild = Int(buildStr.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    let bundleId = bundle.bundleIdentifier ?? "com.tap-code.client"
    let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
    let cacheRoot = cachesBase.appendingPathComponent(bundleId).appendingPathComponent("updates")
    let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first

    return Environment(
      appURL: appURL,
      appName: appName,
      ownBuild: ownBuild,
      ownPid: getpid(),
      ownUid: getuid(),
      cacheRootURL: cacheRoot,
      downloadsURL: downloads,
      allowTempLocation: policy.allowTempLocation,
      simulateDownloadsFolder: policy.simulateDownloadsFolder,
      simulateLowSpaceBytes: policy.simulateLowSpaceBytes,
      runningInstancesProvider: defaultRunningInstances,
      dmgMountPointsProvider: defaultDmgMountPoints,
      availableSpaceProvider: defaultAvailableSpace,
      directorySizeProvider: defaultDirectorySize
    )
  }

  static func check(
    env: Environment,
    requestedBuild: Int?,
    dmgSize: Int64,
    allowChannelSwitch: Bool = false
  ) -> SelfUpdatePreflightResult {
    let targetPath = env.appURL.standardizedFileURL.path
    let realTargetPath = env.appURL.standardizedFileURL.resolvingSymlinksInPath().path

    if let requestedBuild,
      allowChannelSwitch ? (requestedBuild <= 0 || requestedBuild == env.ownBuild) : (requestedBuild <= env.ownBuild)
    {
      return SelfUpdatePreflightResult(
        canAutoUpdate: false,
        ownBuild: env.ownBuild,
        appPath: targetPath,
        reasonCode: .invalidRequest,
        message: "目标版本不高于当前版本，无法更新。",
        requiredBytes: nil
      )
    }

    // 5.2 從 DMG、唯讀卷宗、暫存目錄或 App Translocation 運行。
    if isReadOnlyOrTranslocated(targetPath: targetPath, realTargetPath: realTargetPath, env: env) {
      return SelfUpdatePreflightResult(
        canAutoUpdate: false,
        ownBuild: env.ownBuild,
        appPath: targetPath,
        reasonCode: .readOnlyLocation,
        message: "当前应用正在从安装包或只读位置运行，无法就地更新。请先将「\(env.appName)」拖入「应用程序」文件夹，再从「应用程序」打开后更新。",
        requiredBytes: nil
      )
    }

    // 5.2b 從「下载」資料夾直接執行。
    if isInDownloadsFolder(realTargetPath: realTargetPath, env: env) {
      return SelfUpdatePreflightResult(
        canAutoUpdate: false,
        ownBuild: env.ownBuild,
        appPath: targetPath,
        reasonCode: .inDownloadsFolder,
        message: "当前应用位于「下载」文件夹，无法自动更新。请将其移至「应用程序」后使用，或打开新版安装包手动替换。",
        requiredBytes: nil
      )
    }

    // 5.3 其他使用者或其他實例正在執行同一份 App。
    let others = env.runningInstancesProvider(env.appURL, env.ownPid)
    if !others.isEmpty {
      if others.contains(where: { $0.uid != env.ownUid }) {
        return SelfUpdatePreflightResult(
          canAutoUpdate: false,
          ownBuild: env.ownBuild,
          appPath: targetPath,
          reasonCode: .otherInstanceOtherUser,
          message: "其他系统用户正在使用此应用，无法自动替换。请待其他用户退出后重试，或打开安装包手动更新。",
          requiredBytes: nil
        )
      }
      return SelfUpdatePreflightResult(
        canAutoUpdate: false,
        ownBuild: env.ownBuild,
        appPath: targetPath,
        reasonCode: .otherInstanceSameUser,
        message: "检测到此应用还有其他运行中的窗口实例，请关闭其他实例后重试，或打开安装包手动更新。",
        requiredBytes: nil
      )
    }

    // 5.4 磁碟可用空間不足。
    let safeDmgSize = max(0, dmgSize)
    let cacheRequired = max(safeDmgSize * 3, SelfUpdateLimits.minCacheSpaceBytes)
    let currentAppSize = env.directorySizeProvider(env.appURL)
    let targetRequired = currentAppSize * 2 + SelfUpdateLimits.targetExtraSpaceBytes

    let cacheCheckDir = existingAncestor(of: env.cacheRootURL)
    let targetCheckDir = env.appURL.deletingLastPathComponent()
    let cacheAvail = env.simulateLowSpaceBytes ?? env.availableSpaceProvider(cacheCheckDir)
    let targetAvail = env.simulateLowSpaceBytes ?? env.availableSpaceProvider(targetCheckDir)

    if let cacheAvail, cacheAvail < cacheRequired {
      let need = (targetAvail != nil && targetAvail! < targetRequired) ? max(cacheRequired, targetRequired) : cacheRequired
      return SelfUpdatePreflightResult(
        canAutoUpdate: false,
        ownBuild: env.ownBuild,
        appPath: targetPath,
        reasonCode: .insufficientSpace,
        message: "磁盘可用空间不足（需至少 \(formatBytes(need))），无法自动更新。请清理磁盘空间后重试，或打开安装包手动替换。",
        requiredBytes: need
      )
    }
    if let targetAvail, targetAvail < targetRequired {
      return SelfUpdatePreflightResult(
        canAutoUpdate: false,
        ownBuild: env.ownBuild,
        appPath: targetPath,
        reasonCode: .insufficientSpace,
        message: "磁盘可用空间不足（需至少 \(formatBytes(targetRequired))），无法自动更新。请清理磁盘空间后重试，或打开安装包手动替换。",
        requiredBytes: targetRequired
      )
    }

    // 5.1 與第 12 節：App 所在目錄與目標 App 不可寫，或建立探針目錄遇 EPERM（App 管理保護）。
    let parentDir = env.appURL.deletingLastPathComponent().path
    if access(parentDir, W_OK) != 0 || access(targetPath, W_OK) != 0 {
      return SelfUpdatePreflightResult(
        canAutoUpdate: false,
        ownBuild: env.ownBuild,
        appPath: targetPath,
        reasonCode: .notWritable,
        message: "当前账户对应用所在目录没有写入权限，无法自动更新。请打开安装包，手动将「\(env.appName)」拖入「应用程序」并按系统提示验证管理员密码。",
        requiredBytes: nil
      )
    }
    let probePath = (parentDir as NSString).appendingPathComponent(".Tap-Code-probe-\(UUID().uuidString.lowercased())")
    if mkdir(probePath, 0o700) != 0 {
      let err = errno
      if err == EPERM {
        return SelfUpdatePreflightResult(
          canAutoUpdate: false,
          ownBuild: env.ownBuild,
          appPath: targetPath,
          reasonCode: .appManagementDenied,
          message: appManagementMessage(appName: env.appName),
          requiredBytes: nil
        )
      }
      return SelfUpdatePreflightResult(
        canAutoUpdate: false,
        ownBuild: env.ownBuild,
        appPath: targetPath,
        reasonCode: .notWritable,
        message: "当前账户对应用所在目录没有写入权限，无法自动更新。请打开安装包，手动将「\(env.appName)」拖入「应用程序」并按系统提示验证管理员密码。",
        requiredBytes: nil
      )
    }
    _ = rmdir(probePath)

    return SelfUpdatePreflightResult(
      canAutoUpdate: true,
      ownBuild: env.ownBuild,
      appPath: targetPath,
      reasonCode: nil,
      message: nil,
      requiredBytes: nil
    )
  }

  static func appManagementMessage(appName: String) -> String {
    "系统阻止了自动替换。请在「系统设置 → 隐私与安全性 → App 管理」中允许「\(appName)」后重试，或打开安装包手动替换。"
  }

  private static func isReadOnlyOrTranslocated(targetPath: String, realTargetPath: String, env: Environment) -> Bool {
    if targetPath.contains("/AppTranslocation/") || realTargetPath.contains("/AppTranslocation/") {
      return true
    }
    var stfs = statfs()
    if statfs(realTargetPath, &stfs) == 0 {
      if (stfs.f_flags & UInt32(MNT_RDONLY)) != 0 {
        return true
      }
    }
    if !env.allowTempLocation {
      let tempPrefixes = ["/tmp/", "/private/tmp/", "/var/tmp/", "/private/var/tmp/", "/var/folders/", "/private/var/folders/"]
      for prefix in tempPrefixes {
        if targetPath.hasPrefix(prefix) || realTargetPath.hasPrefix(prefix) {
          return true
        }
      }
    }
    for mount in env.dmgMountPointsProvider() {
      let norm = mount.hasSuffix("/") ? mount : mount + "/"
      if realTargetPath.hasPrefix(norm) || targetPath.hasPrefix(norm) {
        return true
      }
    }
    return false
  }

  private static func isInDownloadsFolder(realTargetPath: String, env: Environment) -> Bool {
    if env.simulateDownloadsFolder { return true }
    guard let downloadsURL = env.downloadsURL else { return false }
    let realDownloads = downloadsURL.standardizedFileURL.resolvingSymlinksInPath().path
    let prefix = realDownloads.hasSuffix("/") ? realDownloads : realDownloads + "/"
    return realTargetPath.hasPrefix(prefix)
  }

  private static func existingAncestor(of url: URL) -> URL {
    var cursor = url
    let fm = FileManager.default
    while !fm.fileExists(atPath: cursor.path) {
      let parent = cursor.deletingLastPathComponent()
      if parent.path == cursor.path { break }
      cursor = parent
    }
    return cursor
  }

  static func defaultRunningInstances(for targetApp: URL, excluding ownPid: pid_t) -> [(uid: uid_t, pid: pid_t)] {
    let realTarget = targetApp.standardizedFileURL.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping
    let rawTarget = targetApp.standardizedFileURL.path.precomposedStringWithCanonicalMapping
    let realPrefix = realTarget + "/Contents/MacOS/"
    let rawPrefix = rawTarget + "/Contents/MacOS/"
    let matchesExec = { (execPath: String) -> Bool in
      let nfc = execPath.precomposedStringWithCanonicalMapping
      if nfc.hasPrefix(rawPrefix) { return true }
      let resolved = URL(fileURLWithPath: nfc)
        .standardizedFileURL
        .resolvingSymlinksInPath()
        .path
        .precomposedStringWithCanonicalMapping
      return resolved.hasPrefix(realPrefix)
    }

    var byPid: [pid_t: uid_t] = [:]
    let myUid = getuid()
    for app in NSWorkspace.shared.runningApplications {
      let pid = app.processIdentifier
      guard pid > 0, pid != ownPid, let url = app.bundleURL else { continue }
      let path = url.standardizedFileURL.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping
      let raw = url.standardizedFileURL.path.precomposedStringWithCanonicalMapping
      if path == realTarget || raw == rawTarget {
        byPid[pid] = myUid
      }
    }

    let maxPathSize = 4 * Int(MAXPATHLEN)
    let estimated = selfUpdateProcListAllPids(nil, 0)
    if estimated > 0 {
      var pids = [pid_t](repeating: 0, count: Int(estimated) + 64)
      let byteCount = Int32(pids.count * MemoryLayout<pid_t>.stride)
      let actualBytes = pids.withUnsafeMutableBytes { raw in
        selfUpdateProcListAllPids(raw.baseAddress, byteCount)
      }
      if actualBytes > 0 {
        let count = min(pids.count, Int(actualBytes) / MemoryLayout<pid_t>.stride)
        for i in 0..<count {
          let pid = pids[i]
          guard pid > 0, pid != ownPid, byPid[pid] == nil else { continue }
          var buf = [CChar](repeating: 0, count: maxPathSize)
          let len = buf.withUnsafeMutableBytes { raw in
            selfUpdateProcPidPath(pid, raw.baseAddress, UInt32(raw.count))
          }
          guard len > 0, matchesExec(String(cString: buf)) else { continue }
          var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
          var info = kinfo_proc()
          var size = MemoryLayout<kinfo_proc>.stride
          if sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 {
            if Int32(info.kp_proc.p_stat) == SZOMB { continue }
            byPid[pid] = info.kp_eproc.e_ucred.cr_uid
          } else {
            byPid[pid] = myUid
          }
        }
      }
    }

    let ps = runSubprocess("/bin/ps", ["-axo", "uid=,pid=,comm="])
    if ps.exitCode == 0 {
      for line in ps.stdout.split(whereSeparator: \.isNewline) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { continue }
        let parts = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 3,
          let uidVal = UInt32(parts[0]),
          let pidVal = Int32(parts[1]),
          pidVal != ownPid,
          byPid[pidVal] == nil
        else { continue }
        let comm = String(parts[2]).trimmingCharacters(in: .whitespaces)
        if matchesExec(comm) {
          byPid[pidVal] = uid_t(uidVal)
        }
      }
    }
    return byPid.map { (uid: $0.value, pid: $0.key) }
  }

  static func defaultDmgMountPoints() -> [String] {
    let info = runSubprocess("/usr/bin/hdiutil", ["info", "-plist"])
    guard info.exitCode == 0,
      let data = info.stdout.data(using: .utf8),
      let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
      let images = plist["images"] as? [[String: Any]]
    else { return [] }
    var mounts: [String] = []
    for image in images {
      guard let entities = image["system-entities"] as? [[String: Any]] else { continue }
      for entity in entities {
        if let mp = entity["mount-point"] as? String, !mp.isEmpty {
          mounts.append(URL(fileURLWithPath: mp).standardizedFileURL.resolvingSymlinksInPath().path)
        }
      }
    }
    return mounts
  }

  static func defaultAvailableSpace(at url: URL) -> Int64? {
    if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
      let important = values.volumeAvailableCapacityForImportantUsage,
      important > 0
    {
      return important
    }
    if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
      let cap = values.volumeAvailableCapacity
    {
      return Int64(cap)
    }
    return nil
  }

  static func defaultDirectorySize(at url: URL) -> Int64 {
    guard let enumerator = FileManager.default.enumerator(
      at: url,
      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
      options: []
    ) else { return 0 }
    var total: Int64 = 0
    for case let item as URL in enumerator {
      guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
        values.isSymbolicLink != true,
        values.isRegularFile == true,
        let size = values.fileSize
      else { continue }
      total += Int64(size)
    }
    return total
  }

  static func formatBytes(_ bytes: Int64) -> String {
    let mb = Double(bytes) / (1024.0 * 1024.0)
    if mb >= 1024.0 {
      return String(format: "%.1f GB", mb / 1024.0)
    }
    return "\(Int(ceil(mb))) MB"
  }
}

// MARK: - HTTPS 轉址防護與續傳下載器

private struct ResumeMetadata: Codable {
  let build: Int
  let url: String
  let size: Int64
  let etag: String?
}

private final class BoundedDataSessionDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
  private let initialURL: URL
  private let allowLocalHttp: Bool
  private let maxBytes: Int
  private var redirectCount = 0
  private var buffer = Data()
  private var statusCode: Int?
  private var customError: Error?
  private let completion: (Result<Data, Error>) -> Void
  private var finished = false

  enum FetchError: Error {
    case insecureRedirect
    case httpStatus(Int)
    case tooLarge
    case cancelled
  }

  init(initialURL: URL, allowLocalHttp: Bool, maxBytes: Int, completion: @escaping (Result<Data, Error>) -> Void) {
    self.initialURL = initialURL
    self.allowLocalHttp = allowLocalHttp
    self.maxBytes = maxBytes
    self.completion = completion
  }

  private func finish(_ result: Result<Data, Error>) {
    guard !finished else { return }
    finished = true
    completion(result)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    redirectCount += 1
    guard let nextURL = request.url,
      SelfUpdateURLValidator.validateRedirect(
        from: initialURL, to: nextURL, redirectCount: redirectCount, allowLocalHttp: allowLocalHttp
      )
    else {
      customError = FetchError.insecureRedirect
      completionHandler(nil)
      task.cancel()
      return
    }
    completionHandler(request)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    if let http = response as? HTTPURLResponse {
      statusCode = http.statusCode
      guard (200...299).contains(http.statusCode) else {
        customError = FetchError.httpStatus(http.statusCode)
        completionHandler(.cancel)
        return
      }
      if response.expectedContentLength > 0 && response.expectedContentLength > Int64(maxBytes) {
        customError = FetchError.tooLarge
        completionHandler(.cancel)
        return
      }
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    if buffer.count + data.count > maxBytes {
      customError = FetchError.tooLarge
      dataTask.cancel()
      return
    }
    buffer.append(data)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let customError {
      finish(.failure(customError))
      return
    }
    if let error {
      let ns = error as NSError
      if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
        finish(.failure(FetchError.cancelled))
      } else {
        finish(.failure(error))
      }
      return
    }
    if let code = statusCode, !(200...299).contains(code) {
      finish(.failure(FetchError.httpStatus(code)))
      return
    }
    finish(.success(buffer))
  }
}

private final class DmgDownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, URLSessionTaskDelegate {
  enum DownloadError: Error {
    case insecureRedirect
    case httpStatus(Int)
    case restartFromScratchNeeded
    case sizeExceeded
    case cancelled(resumeData: Data?)
    case moveFailed(Error)
  }

  private let initialURL: URL
  private let allowLocalHttp: Bool
  private let expectedSize: Int64
  private let destinationPartURL: URL
  private let usingResume: Bool
  private let expectedEtag: String?
  private let onProgress: (Int64, Int64, String?) -> Void
  private let onFinished: (Result<(fileURL: URL, etag: String?), Error>) -> Void

  private var redirectCount = 0
  private var responseEtag: String?
  private var customError: Error?
  private var completed = false

  init(
    initialURL: URL,
    allowLocalHttp: Bool,
    expectedSize: Int64,
    destinationPartURL: URL,
    usingResume: Bool,
    expectedEtag: String?,
    onProgress: @escaping (Int64, Int64, String?) -> Void,
    onFinished: @escaping (Result<(fileURL: URL, etag: String?), Error>) -> Void
  ) {
    self.initialURL = initialURL
    self.allowLocalHttp = allowLocalHttp
    self.expectedSize = expectedSize
    self.destinationPartURL = destinationPartURL
    self.usingResume = usingResume
    self.expectedEtag = expectedEtag
    self.onProgress = onProgress
    self.onFinished = onFinished
  }

  private func finish(_ result: Result<(fileURL: URL, etag: String?), Error>) {
    guard !completed else { return }
    completed = true
    onFinished(result)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    redirectCount += 1
    guard let nextURL = request.url,
      SelfUpdateURLValidator.validateRedirect(
        from: initialURL, to: nextURL, redirectCount: redirectCount, allowLocalHttp: allowLocalHttp
      )
    else {
      customError = DownloadError.insecureRedirect
      completionHandler(nil)
      task.cancel()
      return
    }
    completionHandler(request)
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    if let http = downloadTask.response as? HTTPURLResponse {
      let code = http.statusCode
      let etag = http.value(forHTTPHeaderField: "ETag")
      responseEtag = etag
      if usingResume {
        // 伺服器不支援 Range（回 200）、範圍無效（416）或遠端 ETag 已變動時，放棄續傳改從頭重下。
        if code == 416 || (code == 200) || (expectedEtag != nil && etag != nil && expectedEtag != etag) {
          customError = DownloadError.restartFromScratchNeeded
          downloadTask.cancel()
          return
        }
        if code != 206 {
          customError = DownloadError.httpStatus(code)
          downloadTask.cancel()
          return
        }
      } else if code != 200 {
        customError = DownloadError.httpStatus(code)
        downloadTask.cancel()
        return
      }
    }
    if totalBytesWritten > expectedSize || totalBytesWritten > SelfUpdateLimits.maxDmgBytes {
      customError = DownloadError.sizeExceeded
      downloadTask.cancel()
      return
    }
    onProgress(totalBytesWritten, expectedSize, responseEtag)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    if let http = downloadTask.response as? HTTPURLResponse {
      let code = http.statusCode
      responseEtag = http.value(forHTTPHeaderField: "ETag")
      if usingResume && (code == 416 || (expectedEtag != nil && responseEtag != nil && expectedEtag != responseEtag)) {
        customError = DownloadError.restartFromScratchNeeded
        return
      }
      if !(code == 200 || (usingResume && code == 206)) {
        customError = DownloadError.httpStatus(code)
        return
      }
    }
    do {
      let fm = FileManager.default
      try? fm.removeItem(at: destinationPartURL)
      try fm.moveItem(at: location, to: destinationPartURL)
      onProgress(expectedSize, expectedSize, responseEtag)
      finish(.success((destinationPartURL, responseEtag)))
    } catch {
      finish(.failure(DownloadError.moveFailed(error)))
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if completed { return }
    if let customError {
      finish(.failure(customError))
      return
    }
    if let error {
      let ns = error as NSError
      let resumeData = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
      if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
        finish(.failure(DownloadError.cancelled(resumeData: resumeData)))
      } else {
        if let http = task.response as? HTTPURLResponse, usingResume && http.statusCode == 416 {
          finish(.failure(DownloadError.restartFromScratchNeeded))
          return
        }
        finish(.failure(error))
      }
    }
  }
}

// MARK: - 通道控制器與完整流程狀態機

private struct HelperUpdatePlan: Codable {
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

private struct StoredLastError: Codable {
  let code: String
  let message: String
  let oldBuild: Int
  let newBuild: Int
  let timestamp: String
  let canOpenInstaller: Bool
  let installerPath: String?
}

final class SelfUpdater {
  static let channelName = "tap-code/self-update"

  private static let lsregisterPath =
    "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "com.tap-code.self-update")
  private let policy: SelfUpdateRuntimePolicy
  private var terminateObserver: NSObjectProtocol?

  private var state = SelfUpdateStateSnapshot()
  private var activeSession: URLSession?
  private var activeDownloadTask: URLSessionDownloadTask?
  private var activeDataTask: URLSessionDataTask?
  private var activeRequest: SelfUpdateRequestParams?
  private var activeDownloadEtag: String?
  private var cancelRequested = false
  private var lastProgressEmitAt: Date = .distantPast
  private var lastProgressPercent: Int = -1

  /// 僅於完整通過「大小 + SHA-256 + Ed25519 簽章 + 新 App 內容核對」後才設定，失敗時必定清空並刪檔。
  private var verifiedDmgPath: String?
  private var verifiedBuild: Int?
  private var stagedDirPath: String?
  private var stagedAppPath: String?
  private var terminatingForUpdate = false

  init(messenger: FlutterBinaryMessenger) {
    self.policy = SelfUpdateRuntimePolicy.current()
    self.channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      self?.handle(call, reply: reply)
    }
    terminateObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification,
      object: nil,
      queue: nil
    ) { [weak self] _ in
      self?.cleanupStagedOnNormalExit()
    }
  }

  deinit {
    if let terminateObserver {
      NotificationCenter.default.removeObserver(terminateObserver)
    }
  }

  /// 新版在 MainFlutterWindow 完成啟動時寫入 CFBundleVersion 至 ~/Library/Caches/<bundle-id>/updates/launched-build，
  /// 供 tap-code-updater 驗證新版已成功啟動並存活。僅在 updates 目錄已存在時寫入，避免平常建立多餘快取目錄。
  static func recordLaunchedBuild() {
    let bundle = Bundle.main
    let bundleId = bundle.bundleIdentifier ?? "com.tap-code.client"
    let buildStr = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard let buildNum = Int(buildStr), buildNum > 0 else { return }
    let updatesDir = updatesRootURL(bundleId: bundleId)
    guard FileManager.default.fileExists(atPath: updatesDir.path) else { return }
    let file = updatesDir.appendingPathComponent("launched-build")
    try? "\(buildNum)\n".write(to: file, atomically: true, encoding: .utf8)
  }

  private static func updatesRootURL(bundleId: String) -> URL {
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
    return caches.appendingPathComponent(bundleId).appendingPathComponent("updates")
  }

  private static func lastErrorURL(bundleId: String) -> URL {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
    return support.appendingPathComponent(bundleId).appendingPathComponent("last-update-error.json")
  }

  private static func updaterLogURL() -> URL {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return home.appendingPathComponent("Library/Logs/Tap-Code/updater.log")
  }

  private var bundleId: String {
    Bundle.main.bundleIdentifier ?? "com.tap-code.client"
  }

  private var appName: String {
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
      ?? Bundle.main.bundleURL.deletingPathExtension().lastPathComponent
  }

  private var ownBuild: Int {
    let raw = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
    return Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
  }

  private func log(_ message: String) {
    let url = Self.updaterLogURL()
    let dir = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let line = "[\(formatter.string(from: Date()))] [app pid=\(getpid())] \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    if FileManager.default.fileExists(atPath: url.path) {
      if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
      }
    } else {
      try? data.write(to: url, options: .atomic)
    }
  }

  private func emitState(_ next: SelfUpdateStateSnapshot) {
    state = next
    let payload = next.toDictionary()
    DispatchQueue.main.async { [weak self] in
      self?.channel.invokeMethod("stateChanged", arguments: payload)
    }
  }

  private func handle(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "preflight":
      let build = (args["build"] as? NSNumber)?.intValue
      let size = (args["size"] as? NSNumber)?.int64Value ?? 0
      let allowSwitch = args["allowChannelSwitch"] as? Bool ?? false
      queue.async {
        let env = SelfUpdatePreflightChecker.liveEnvironment(policy: self.policy)
        let result = SelfUpdatePreflightChecker.check(
          env: env,
          requestedBuild: build,
          dmgSize: size,
          allowChannelSwitch: allowSwitch
        )
        DispatchQueue.main.async { reply(result.toDictionary()) }
      }
    case "getState":
      queue.async {
        let dict = self.state.toDictionary()
        DispatchQueue.main.async { reply(dict) }
      }
    case "startUpdate":
      guard let params = parseRequest(args) else {
        reply(
          FlutterError(
            code: SelfUpdateErrorCode.invalidRequest.rawValue,
            message: "更新参数不完整或格式有误。",
            details: nil
          )
        )
        return
      }
      queue.async {
        let replyVal = self.startUpdate(params)
        DispatchQueue.main.async { reply(replyVal) }
      }
    case "cancel":
      queue.async {
        self.cancelActiveWork()
        let dict = self.state.toDictionary()
        DispatchQueue.main.async { reply(dict) }
      }
    case "applyAndRestart":
      queue.async {
        let error = self.applyAndRestart()
        DispatchQueue.main.async {
          if let error {
            reply(error)
          } else {
            reply(true)
            // 短暫延遲讓平台通道回傳結果後再優雅退出主程式。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
              NSApp.terminate(nil)
            }
          }
        }
      }
    case "openInstaller":
      queue.async {
        let error = self.openVerifiedInstaller()
        DispatchQueue.main.async {
          if let error {
            reply(error)
          } else {
            reply(true)
          }
        }
      }
    case "getLastError":
      queue.async {
        let dict = self.readLastErrorDictionary()
        DispatchQueue.main.async { reply(dict) }
      }
    case "clearLastError":
      queue.async {
        try? FileManager.default.removeItem(at: Self.lastErrorURL(bundleId: self.bundleId))
        DispatchQueue.main.async { reply(nil) }
      }
    case "discardStaged":
      queue.async {
        let dict = self.discardStaged()
        DispatchQueue.main.async { reply(dict) }
      }
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  private func parseRequest(_ args: [String: Any]) -> SelfUpdateRequestParams? {
    guard let build = (args["build"] as? NSNumber)?.intValue,
      let name = args["name"] as? String,
      let size = (args["size"] as? NSNumber)?.int64Value,
      let url = args["url"] as? String,
      let sha256Url = args["sha256Url"] as? String,
      let sigUrl = args["sigUrl"] as? String
    else { return nil }
    let version = (args["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let downloadOnly = args["downloadOnly"] as? Bool ?? false
    let allowChannelSwitch = args["allowChannelSwitch"] as? Bool ?? false
    return SelfUpdateRequestParams(
      build: build,
      version: version?.isEmpty == false ? version : nil,
      name: name,
      size: size,
      url: url,
      sha256Url: sha256Url,
      sigUrl: sigUrl,
      downloadOnly: downloadOnly,
      allowChannelSwitch: allowChannelSwitch
    )
  }

  private func isBusy() -> Bool {
    switch state.phase {
    case .checking, .downloading, .verifying, .staging, .restarting:
      return true
    case .idle, .readyToRestart, .manualRequired, .failed:
      return false
    }
  }

  private func startUpdate(_ params: SelfUpdateRequestParams) -> Any {
    guard !isBusy() else {
      return FlutterError(code: SelfUpdateErrorCode.busy.rawValue, message: "更新正在进行中，请稍候。", details: nil)
    }
    if params.sigUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || params.sha256Url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return FlutterError(
        code: SelfUpdateErrorCode.missingSignature.rawValue,
        message: "当前版本缺少签名信息，暂不支持应用内自动更新。",
        details: nil
      )
    }
    guard (params.allowChannelSwitch ? (params.build > 0 && params.build != ownBuild) : (params.build > ownBuild)),
      SelfUpdateNameValidator.isSafeDmgName(params.name),
      params.size > 0,
      params.size <= SelfUpdateLimits.maxDmgBytes
    else {
      return FlutterError(
        code: SelfUpdateErrorCode.invalidRequest.rawValue,
        message: "更新包信息无效或版本不高于当前版本。",
        details: nil
      )
    }
    guard let dmgURL = SelfUpdateURLValidator.validateInitialURL(params.url, allowLocalHttp: policy.allowLocalHttp),
      let shaURL = SelfUpdateURLValidator.validateInitialURL(params.sha256Url, allowLocalHttp: policy.allowLocalHttp),
      let sigURL = SelfUpdateURLValidator.validateInitialURL(params.sigUrl, allowLocalHttp: policy.allowLocalHttp)
    else {
      return FlutterError(
        code: SelfUpdateErrorCode.insecureUrl.rawValue,
        message: "更新地址必须使用受保护的 HTTPS 连接。",
        details: nil
      )
    }

    // 重試前清除舊的失敗提示檔（見第 4.2 節）。
    try? FileManager.default.removeItem(at: Self.lastErrorURL(bundleId: bundleId))
    cleanupStagedDirIfAny()
    verifiedDmgPath = nil
    verifiedBuild = nil
    cancelRequested = false
    activeRequest = params

    var checking = SelfUpdateStateSnapshot(
      phase: .checking,
      build: params.build,
      version: params.version,
      name: params.name,
      receivedBytes: 0,
      totalBytes: params.size,
      canOpenInstaller: false,
      canRetry: false,
      errorCode: nil,
      message: nil,
      requiredBytes: nil
    )
    emitState(checking)

    let env = SelfUpdatePreflightChecker.liveEnvironment(policy: policy)
    let preflight = SelfUpdatePreflightChecker.check(
      env: env,
      requestedBuild: params.build,
      dmgSize: params.size,
      allowChannelSwitch: params.allowChannelSwitch
    )
    if !preflight.canAutoUpdate && !params.downloadOnly {
      checking.phase = .manualRequired
      checking.errorCode = preflight.reasonCode
      checking.message = preflight.message
      checking.requiredBytes = preflight.requiredBytes
      checking.canOpenInstaller = false
      checking.canRetry = true
      emitState(checking)
      return checking.toDictionary()
    }

    // 準備快取目錄並清除其他舊版本快取子目錄。
    let buildCacheDir: URL
    do {
      buildCacheDir = try prepareBuildCacheDirectory(build: params.build)
    } catch {
      log("failed to prepare cache dir: \(error)")
      checking.phase = .failed
      checking.errorCode = .downloadFailed
      checking.message = "下载失败：无法创建本地缓存目录。可点击「重试」继续下载。"
      checking.canRetry = true
      emitState(checking)
      return checking.toDictionary()
    }

    let manualFallbackReason: SelfUpdatePreflightResult? = preflight.canAutoUpdate ? nil : preflight
    runDownloadAndVerifyPipeline(
      params: params,
      dmgURL: dmgURL,
      shaURL: shaURL,
      sigURL: sigURL,
      cacheDir: buildCacheDir,
      manualFallback: manualFallbackReason
    )
    return state.toDictionary()
  }

  private func prepareBuildCacheDirectory(build: Int) throws -> URL {
    let root = Self.updatesRootURL(bundleId: bundleId)
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    _ = chmod(root.path, 0o700)

    let targetName = String(build)
    if let entries = try? fm.contentsOfDirectory(atPath: root.path) {
      for entry in entries where entry != targetName && entry != "launched-build" {
        let path = root.appendingPathComponent(entry)
        try? fm.removeItem(at: path)
      }
    }

    let buildDir = root.appendingPathComponent(targetName)
    try fm.createDirectory(at: buildDir, withIntermediateDirectories: true)
    _ = chmod(buildDir.path, 0o700)
    return buildDir
  }

  private func runDownloadAndVerifyPipeline(
    params: SelfUpdateRequestParams,
    dmgURL: URL,
    shaURL: URL,
    sigURL: URL,
    cacheDir: URL,
    manualFallback: SelfUpdatePreflightResult?
  ) {
    emitState(
      SelfUpdateStateSnapshot(
        phase: .downloading,
        build: params.build,
        version: params.version,
        name: params.name,
        receivedBytes: 0,
        totalBytes: params.size,
        canOpenInstaller: false,
        canRetry: false,
        errorCode: nil,
        message: nil,
        requiredBytes: nil
      )
    )

    // 步驟 2：先下載並驗證 .sha256 與 .sig；公鑰或格式不符時連 DMG 都不下載立即失敗並刪檔。
    fetchSmallFile(url: shaURL) { [weak self] shaResult in
      guard let self else { return }
      self.queue.async { [weak self] in
        guard let self, !self.cancelRequested else { return }
        switch shaResult {
        case .failure(let err):
          self.handleMetadataFetchFailure(err, params: params, cacheDir: cacheDir)
        case .success(let shaData):
          let expectedSha256: String
          do {
            expectedSha256 = try SelfUpdateSha256Parser.parse(data: shaData, expectedFilename: params.name)
            try shaData.write(to: cacheDir.appendingPathComponent("package.dmg.sha256"), options: .atomic)
          } catch {
            self.log("invalid .sha256 metadata: \(error)")
            self.purgeDownloadArtifacts(cacheDir: cacheDir)
            self.fail(
              params: params,
              code: .checksumMismatch,
              message: "安装包校验失败，已删除损坏的文件。请重试，或前往发布页面手动下载。",
              canRetry: true
            )
            return
          }

          self.fetchSmallFile(url: sigURL) { [weak self] sigResult in
            guard let self else { return }
            self.queue.async { [weak self] in
              guard let self, !self.cancelRequested else { return }
              switch sigResult {
              case .failure(let err):
                self.handleMetadataFetchFailure(err, params: params, cacheDir: cacheDir)
              case .success(let sigData):
                let parsedSig: SSHSigVerifier.ParsedSignature
                do {
                  parsedSig = try SSHSigVerifier.parseAndCheckHeader(
                    sigData: sigData,
                    expectedNamespace: SSHSigVerifier.macOSNamespace,
                    trustedPubkeys: self.policy.trustedPubkeys
                  )
                  try sigData.write(to: cacheDir.appendingPathComponent("package.dmg.sig"), options: .atomic)
                } catch {
                  self.log("SSHSIG header/pubkey rejected before DMG download: \(error)")
                  self.purgeDownloadArtifacts(cacheDir: cacheDir)
                  self.fail(
                    params: params,
                    code: .signatureInvalid,
                    message: "安装包签名校验失败，已中止更新并删除文件。请勿安装来源不明的文件，可稍后重试或前往发布页面核对。",
                    canRetry: true
                  )
                  return
                }

                // 步驟 3：下載 DMG（支援同版本同網址續傳）。
                self.downloadDmg(
                  params: params,
                  dmgURL: dmgURL,
                  cacheDir: cacheDir,
                  allowResume: true,
                  expectedSha256: expectedSha256,
                  parsedSig: parsedSig,
                  manualFallback: manualFallback
                )
              }
            }
          }
        }
      }
    }
  }

  private func fetchSmallFile(url: URL, completion: @escaping (Result<Data, Error>) -> Void) {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieAcceptPolicy = .never
    config.urlCache = nil
    config.timeoutIntervalForRequest = 30
    config.timeoutIntervalForResource = 60

    var sessionRef: URLSession?
    let delegate = BoundedDataSessionDelegate(
      initialURL: url,
      allowLocalHttp: policy.allowLocalHttp,
      maxBytes: SelfUpdateLimits.maxMetadataBytes
    ) { result in
      sessionRef?.finishTasksAndInvalidate()
      sessionRef = nil
      completion(result)
    }
    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    sessionRef = session
    activeSession = session
    let task = session.dataTask(with: url)
    activeDataTask = task
    task.resume()
  }

  private func handleMetadataFetchFailure(_ err: Error, params: SelfUpdateRequestParams, cacheDir: URL) {
    activeDataTask = nil
    activeSession = nil
    if case BoundedDataSessionDelegate.FetchError.cancelled = err {
      return
    }
    if case BoundedDataSessionDelegate.FetchError.insecureRedirect = err {
      purgeDownloadArtifacts(cacheDir: cacheDir)
      fail(
        params: params,
        code: .insecureUrl,
        message: "下载失败：更新地址发生不安全的跳转。可前往发布页面手动下载。",
        canRetry: false
      )
      return
    }
    log("metadata download failed: \(err)")
    fail(
      params: params,
      code: .downloadFailed,
      message: "下载失败：无法获取安装包校验信息。可点击「重试」继续下载。",
      canRetry: true
    )
  }

  private func downloadDmg(
    params: SelfUpdateRequestParams,
    dmgURL: URL,
    cacheDir: URL,
    allowResume: Bool,
    expectedSha256: String,
    parsedSig: SSHSigVerifier.ParsedSignature,
    manualFallback: SelfUpdatePreflightResult?
  ) {
    let resumeFile = cacheDir.appendingPathComponent("resume.data")
    let resumeMetaFile = cacheDir.appendingPathComponent("resume.meta.json")
    let partURL = cacheDir.appendingPathComponent("package.dmg.part")
    let finalDmgURL = cacheDir.appendingPathComponent("package.dmg")

    var resumeData: Data?
    var expectedEtag: String?
    if allowResume,
      let rawMeta = try? Data(contentsOf: resumeMetaFile),
      let meta = try? JSONDecoder().decode(ResumeMetadata.self, from: rawMeta),
      meta.build == params.build,
      meta.url == params.url,
      meta.size == params.size,
      let rawResume = try? Data(contentsOf: resumeFile),
      !rawResume.isEmpty
    {
      resumeData = rawResume
      expectedEtag = meta.etag
      log("resuming DMG download build=\(params.build) resumeBytes=\(rawResume.count)")
    } else if !allowResume {
      try? FileManager.default.removeItem(at: resumeFile)
      try? FileManager.default.removeItem(at: resumeMetaFile)
      try? FileManager.default.removeItem(at: partURL)
    }

    let config = URLSessionConfiguration.ephemeral
    config.httpCookieAcceptPolicy = .never
    config.urlCache = nil
    config.timeoutIntervalForRequest = 30
    config.timeoutIntervalForResource = 1800

    lastProgressEmitAt = .distantPast
    lastProgressPercent = -1
    activeDownloadEtag = expectedEtag

    var sessionRef: URLSession?
    let delegate = DmgDownloadSessionDelegate(
      initialURL: dmgURL,
      allowLocalHttp: policy.allowLocalHttp,
      expectedSize: params.size,
      destinationPartURL: partURL,
      usingResume: resumeData != nil,
      expectedEtag: expectedEtag,
      onProgress: { [weak self] written, total, etag in
        guard let self else { return }
        self.queue.async {
          if let etag, !etag.isEmpty {
            self.activeDownloadEtag = etag
          }
          guard !self.cancelRequested, self.state.phase == .downloading else { return }
          let now = Date()
          let pct = total > 0 ? Int((written * 100) / total) : 0
          if written == total || pct != self.lastProgressPercent || now.timeIntervalSince(self.lastProgressEmitAt) >= 0.12 {
            self.lastProgressEmitAt = now
            self.lastProgressPercent = pct
            var next = self.state
            next.receivedBytes = written
            next.totalBytes = total
            self.emitState(next)
          }
        }
      },
      onFinished: { [weak self] result in
        sessionRef?.finishTasksAndInvalidate()
        sessionRef = nil
        guard let self else { return }
        self.queue.async {
          self.activeDownloadTask = nil
          self.activeSession = nil
          switch result {
          case .failure(let err):
            self.handleDmgDownloadFailure(
              err,
              params: params,
              dmgURL: dmgURL,
              cacheDir: cacheDir,
              wasResume: resumeData != nil,
              expectedSha256: expectedSha256,
              parsedSig: parsedSig,
              manualFallback: manualFallback
            )
          case .success(let downloaded):
            guard !self.cancelRequested else {
              try? FileManager.default.removeItem(at: downloaded.fileURL)
              return
            }
            try? FileManager.default.removeItem(at: resumeFile)
            try? FileManager.default.removeItem(at: resumeMetaFile)
            do {
              try? FileManager.default.removeItem(at: finalDmgURL)
              try FileManager.default.moveItem(at: downloaded.fileURL, to: finalDmgURL)
            } catch {
              self.log("failed to finalize package.dmg: \(error)")
              self.purgeDownloadArtifacts(cacheDir: cacheDir)
              self.fail(
                params: params,
                code: .downloadFailed,
                message: "下载失败：保存安装包时发生错误。可点击「重试」继续下载。",
                canRetry: true
              )
              return
            }
            self.verifyAndStageDownloadedDmg(
              params: params,
              dmgURL: finalDmgURL,
              cacheDir: cacheDir,
              expectedSha256: expectedSha256,
              parsedSig: parsedSig,
              manualFallback: manualFallback
            )
          }
        }
      }
    )

    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    sessionRef = session
    activeSession = session

    let task: URLSessionDownloadTask
    if let resumeData {
      task = session.downloadTask(withResumeData: resumeData)
    } else {
      task = session.downloadTask(with: dmgURL)
    }
    activeDownloadTask = task
    task.resume()
  }

  private func handleDmgDownloadFailure(
    _ err: Error,
    params: SelfUpdateRequestParams,
    dmgURL: URL,
    cacheDir: URL,
    wasResume: Bool,
    expectedSha256: String,
    parsedSig: SSHSigVerifier.ParsedSignature,
    manualFallback: SelfUpdatePreflightResult?
  ) {
    if case DmgDownloadSessionDelegate.DownloadError.restartFromScratchNeeded = err, wasResume {
      log("resume rejected by server (200/416/ETag mismatch); restarting download from scratch")
      downloadDmg(
        params: params,
        dmgURL: dmgURL,
        cacheDir: cacheDir,
        allowResume: false,
        expectedSha256: expectedSha256,
        parsedSig: parsedSig,
        manualFallback: manualFallback
      )
      return
    }
    if case DmgDownloadSessionDelegate.DownloadError.insecureRedirect = err {
      purgeDownloadArtifacts(cacheDir: cacheDir)
      fail(
        params: params,
        code: .insecureUrl,
        message: "下载失败：更新地址发生不安全的跳转。可前往发布页面手动下载。",
        canRetry: false
      )
      return
    }
    if case DmgDownloadSessionDelegate.DownloadError.sizeExceeded = err {
      purgeDownloadArtifacts(cacheDir: cacheDir)
      fail(
        params: params,
        code: .checksumMismatch,
        message: "安装包校验失败，已删除损坏的文件。请重试，或前往发布页面手动下载。",
        canRetry: true
      )
      return
    }
    if case DmgDownloadSessionDelegate.DownloadError.cancelled(let data) = err {
      if let data, !data.isEmpty {
        saveResumeData(data, params: params, etag: activeDownloadEtag, cacheDir: cacheDir)
      }
      if cancelRequested {
        emitState(
          SelfUpdateStateSnapshot(
            phase: .idle,
            build: params.build,
            version: params.version,
            name: params.name,
            receivedBytes: state.receivedBytes,
            totalBytes: params.size,
            canOpenInstaller: false,
            canRetry: true,
            errorCode: .cancelled,
            message: nil,
            requiredBytes: nil
          )
        )
      }
      return
    }

    let ns = err as NSError
    if let resumeData = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, !resumeData.isEmpty {
      saveResumeData(resumeData, params: params, etag: activeDownloadEtag, cacheDir: cacheDir)
    } else if wasResume {
      // 續傳本身失敗且未產出新 resumeData，清掉損壞的續傳檔，讓使用者點擊重試時從頭下載。
      try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent("resume.data"))
      try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent("resume.meta.json"))
    }
    log("DMG download failed: \(err)")
    fail(
      params: params,
      code: .downloadFailed,
      message: "下载失败：网络连接中断。可点击「重试」继续下载。",
      canRetry: true
    )
  }

  private func saveResumeData(_ data: Data, params: SelfUpdateRequestParams, etag: String?, cacheDir: URL) {
    let resumeFile = cacheDir.appendingPathComponent("resume.data")
    let metaFile = cacheDir.appendingPathComponent("resume.meta.json")
    try? data.write(to: resumeFile, options: .atomic)
    _ = chmod(resumeFile.path, 0o600)
    let meta = ResumeMetadata(build: params.build, url: params.url, size: params.size, etag: etag)
    if let encoded = try? JSONEncoder().encode(meta) {
      try? encoded.write(to: metaFile, options: .atomic)
      _ = chmod(metaFile.path, 0o600)
    }
  }

  /// 依第 3.2 與 4.1、4.2 節依序執行：精確大小 → SHA-256 → Ed25519 簽章 → 唯讀掛載 DMG 與新 App 核對 → 同卷預備。
  private func verifyAndStageDownloadedDmg(
    params: SelfUpdateRequestParams,
    dmgURL: URL,
    cacheDir: URL,
    expectedSha256: String,
    parsedSig: SSHSigVerifier.ParsedSignature,
    manualFallback: SelfUpdatePreflightResult?
  ) {
    emitState(
      SelfUpdateStateSnapshot(
        phase: .verifying,
        build: params.build,
        version: params.version,
        name: params.name,
        receivedBytes: params.size,
        totalBytes: params.size,
        canOpenInstaller: false,
        canRetry: false,
        errorCode: nil,
        message: nil,
        requiredBytes: nil
      )
    )

    // 步驟 4：核對精確大小。
    let actualSize = (try? FileManager.default.attributesOfItem(atPath: dmgURL.path)[.size] as? NSNumber)?.int64Value ?? -1
    guard actualSize == params.size else {
      log("size mismatch expected=\(params.size) actual=\(actualSize)")
      purgeDownloadArtifacts(cacheDir: cacheDir)
      fail(
        params: params,
        code: .checksumMismatch,
        message: "安装包校验失败，已删除损坏的文件。请重试，或前往发布页面手动下载。",
        canRetry: true
      )
      return
    }

    // 步驟 5：串流核對 SHA-256。
    do {
      let actualSha256 = try SelfUpdateSha256Parser.sha256Hex(of: dmgURL)
      guard actualSha256 == expectedSha256 else {
        log("sha256 mismatch expected=\(expectedSha256) actual=\(actualSha256)")
        purgeDownloadArtifacts(cacheDir: cacheDir)
        fail(
          params: params,
          code: .checksumMismatch,
          message: "安装包校验失败，已删除损坏的文件。请重试，或前往发布页面手动下载。",
          canRetry: true
        )
        return
      }
    } catch {
      log("sha256 calculation failed: \(error)")
      purgeDownloadArtifacts(cacheDir: cacheDir)
      fail(
        params: params,
        code: .checksumMismatch,
        message: "安装包校验失败，已删除损坏的文件。请重试，或前往发布页面手动下载。",
        canRetry: true
      )
      return
    }

    // 步驟 6：串流 SHA-512 並以 CryptoKit 驗證 Ed25519 SSHSIG 簽章。
    do {
      try SSHSigVerifier.verifyFile(fileURL: dmgURL, parsed: parsedSig)
    } catch {
      log("Ed25519 SSHSIG verification failed: \(error)")
      purgeDownloadArtifacts(cacheDir: cacheDir)
      fail(
        params: params,
        code: .signatureInvalid,
        message: "安装包签名校验失败，已中止更新并删除文件。请勿安装来源不明的文件，可稍后重试或前往发布页面核对。",
        canRetry: true
      )
      return
    }

    // 步驟 7（4.1 節）：於 0700 專屬目錄唯讀掛載 DMG 並核對新 App。
    let mountDir = cacheDir.appendingPathComponent("mnt.\(UUID().uuidString.lowercased())")
    do {
      try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
      _ = chmod(mountDir.path, 0o700)
    } catch {
      log("failed to create mount dir: \(error)")
      purgeDownloadArtifacts(cacheDir: cacheDir)
      fail(
        params: params,
        code: .mountFailed,
        message: "安装包内容校验未通过，已中止更新。请前往发布页面核对版本。",
        canRetry: false
      )
      return
    }

    let preferredAppDirName = "\(appName).app"
    var mounted = false
    var resolvedMountedAppPath: String?
    let detachMountIfNeeded: () -> Void = {
      if mounted {
        mounted = false
        let mountedAppPath = resolvedMountedAppPath ?? mountDir.appendingPathComponent(preferredAppDirName).path
        if FileManager.default.isExecutableFile(atPath: Self.lsregisterPath) {
          _ = runSubprocess(Self.lsregisterPath, ["-u", mountedAppPath])
        }
        let d1 = runSubprocess("/usr/bin/hdiutil", ["detach", mountDir.path, "-quiet"])
        if d1.exitCode != 0 {
          _ = runSubprocess("/usr/bin/hdiutil", ["detach", mountDir.path, "-force", "-quiet"])
        }
      }
      try? FileManager.default.removeItem(at: mountDir)
    }
    defer { detachMountIfNeeded() }

    let attach = runSubprocess(
      "/usr/bin/hdiutil",
      ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mountDir.path, "-plist", dmgURL.path]
    )
    guard attach.exitCode == 0 else {
      log("hdiutil attach failed exit=\(attach.exitCode) stderr=\(attach.stderr)")
      detachMountIfNeeded()
      purgeDownloadArtifacts(cacheDir: cacheDir)
      fail(
        params: params,
        code: .mountFailed,
        message: "安装包内容校验未通过，已中止更新。请前往发布页面核对版本。",
        canRetry: false
      )
      return
    }
    mounted = true

    // 優先找同名 .app；若應用產品名稱跨版本改名（如舊版「Tap-Code 客户端.app」升級至「Tap Code.app」），
    // 在掛載根目錄僅存在唯一一個非符號連結 .app 真實目錄時亦接受，後續仍由 BundleInspector 嚴格核對 bundleId、建置號與簽名。
    let preferredMountedURL = mountDir.appendingPathComponent(preferredAppDirName)
    let mountedAppURL: URL = {
      var st = stat()
      if lstat(preferredMountedURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
        return preferredMountedURL
      }
      let entries = (try? FileManager.default.contentsOfDirectory(atPath: mountDir.path)) ?? []
      let appDirs = entries.filter { name in
        guard !name.hasPrefix("."), name.lowercased().hasSuffix(".app") else { return false }
        let candidate = mountDir.appendingPathComponent(name).path
        var entryStat = stat()
        return lstat(candidate, &entryStat) == 0 && (entryStat.st_mode & S_IFMT) == S_IFDIR
      }
      if appDirs.count == 1 {
        return mountDir.appendingPathComponent(appDirs[0])
      }
      return preferredMountedURL
    }()
    resolvedMountedAppPath = mountedAppURL.path
    let inspectedBuild: Int
    do {
      inspectedBuild = try BundleInspector.inspectAppBundle(
        at: mountedAppURL,
        expectedBundleId: bundleId,
        currentBuild: ownBuild,
        expectedBuild: params.build,
        allowChannelSwitch: params.allowChannelSwitch,
        requireCodesign: true,
        requireArm64: true
      )
    } catch {
      log("bundle inspection rejected DMG contents: \(error)")
      // 必先卸載位於 cacheDir 內的掛載點，再整包刪除 cacheDir，否則 EBUSY 會導致檔案殘留。
      detachMountIfNeeded()
      purgeDownloadArtifacts(cacheDir: cacheDir)
      fail(
        params: params,
        code: .bundleInvalid,
        message: "安装包内容校验未通过，已中止更新。请前往发布页面核对版本。",
        canRetry: false
      )
      return
    }

    // 至此已完整通過大小、SHA-256、Ed25519 簽章與新 App 內容核對，才允許標記為已驗簽 DMG。
    verifiedDmgPath = dmgURL.path
    verifiedBuild = inspectedBuild

    // 若本次為無法自動更新的 downloadOnly 模式，停在 manualRequired 並開放「打开安装包」。
    if params.downloadOnly || manualFallback != nil {
      emitState(
        SelfUpdateStateSnapshot(
          phase: .manualRequired,
          build: inspectedBuild,
          version: params.version,
          name: params.name,
          receivedBytes: params.size,
          totalBytes: params.size,
          canOpenInstaller: true,
          canRetry: true,
          errorCode: manualFallback?.reasonCode,
          message: manualFallback?.message,
          requiredBytes: manualFallback?.requiredBytes
        )
      )
      return
    }

    // 步驟 8（4.2 節階段 A）：退出前同卷預備。
    emitState(
      SelfUpdateStateSnapshot(
        phase: .staging,
        build: inspectedBuild,
        version: params.version,
        name: params.name,
        receivedBytes: params.size,
        totalBytes: params.size,
        canOpenInstaller: false,
        canRetry: false,
        errorCode: nil,
        message: nil,
        requiredBytes: nil
      )
    )

    let targetAppURL = Bundle.main.bundleURL.standardizedFileURL
    let parentDirURL = targetAppURL.deletingLastPathComponent()

    var parentStat = stat()
    var targetStat = stat()
    guard lstat(parentDirURL.path, &parentStat) == 0,
      lstat(targetAppURL.path, &targetStat) == 0,
      (targetStat.st_mode & S_IFMT) == S_IFDIR,
      parentStat.st_dev == targetStat.st_dev
    else {
      log("staging failed: targetApp is not a directory on same volume as parentDir")
      fail(
        params: params,
        code: .stageFailed,
        message: "准备更新失败，可重试或打开安装包手动替换。",
        canRetry: true,
        canOpenInstaller: true
      )
      return
    }

    let stageDir = parentDirURL.appendingPathComponent(".Tap-Code-update-\(UUID().uuidString.lowercased())")
    if mkdir(stageDir.path, 0o700) != 0 {
      let err = errno
      log("stage mkdir failed errno=\(err) (\(String(cString: strerror(err))))")
      if err == EPERM {
        // 第 12 節：階段 A 遇 App 管理 EPERM 時不退出，改走第 5 節退回手動安裝（保留已驗簽 DMG）。
        emitState(
          SelfUpdateStateSnapshot(
            phase: .manualRequired,
            build: inspectedBuild,
            version: params.version,
            name: params.name,
            receivedBytes: params.size,
            totalBytes: params.size,
            canOpenInstaller: true,
            canRetry: true,
            errorCode: .appManagementDenied,
            message: SelfUpdatePreflightChecker.appManagementMessage(appName: appName),
            requiredBytes: nil
          )
        )
        return
      }
      fail(
        params: params,
        code: .stageFailed,
        message: "准备更新失败，可重试或打开安装包手动替换。",
        canRetry: true,
        canOpenInstaller: true
      )
      return
    }

    let stagedAppURL = stageDir.appendingPathComponent(targetAppURL.lastPathComponent)
    let ditto = runSubprocess("/usr/bin/ditto", ["--norsrc", "--noextattr", "--noacl", mountedAppURL.path, stagedAppURL.path])
    guard ditto.exitCode == 0 else {
      log("stage ditto failed exit=\(ditto.exitCode) stderr=\(ditto.stderr)")
      try? FileManager.default.removeItem(at: stageDir)
      if ditto.stderr.localizedCaseInsensitiveContains("Operation not permitted") {
        emitState(
          SelfUpdateStateSnapshot(
            phase: .manualRequired,
            build: inspectedBuild,
            version: params.version,
            name: params.name,
            receivedBytes: params.size,
            totalBytes: params.size,
            canOpenInstaller: true,
            canRetry: true,
            errorCode: .appManagementDenied,
            message: SelfUpdatePreflightChecker.appManagementMessage(appName: appName),
            requiredBytes: nil
          )
        )
        return
      }
      fail(
        params: params,
        code: .stageFailed,
        message: "准备更新失败，可重试或打开安装包手动替换。",
        canRetry: true,
        canOpenInstaller: true
      )
      return
    }

    // 第 3.3 節：以 getxattr 核對複製出的新 App 與主執行檔不帶 com.apple.quarantine（僅檢查與記日誌）。
    let qRoot = hasQuarantineAttribute(path: stagedAppURL.path)
    if let execName = (NSDictionary(contentsOf: stagedAppURL.appendingPathComponent("Contents/Info.plist"))?["CFBundleExecutable"] as? String) {
      let qExec = hasQuarantineAttribute(path: stagedAppURL.appendingPathComponent("Contents/MacOS/\(execName)").path)
      log("staged quarantine check root=\(qRoot) exec=\(qExec)")
    } else {
      log("staged quarantine check root=\(qRoot)")
    }

    // 複製至同卷後再次執行 codesign --verify --deep --strict，防範 TOCTOU。
    let csRecheck = runSubprocess("/usr/bin/codesign", ["--verify", "--deep", "--strict", stagedAppURL.path])
    guard csRecheck.exitCode == 0 else {
      log("staged codesign recheck failed stderr=\(csRecheck.stderr)")
      try? FileManager.default.removeItem(at: stageDir)
      detachMountIfNeeded()
      purgeDownloadArtifacts(cacheDir: cacheDir)
      fail(
        params: params,
        code: .bundleInvalid,
        message: "安装包内容校验未通过，已中止更新。请前往发布页面核对版本。",
        canRetry: false
      )
      return
    }

    stagedDirPath = stageDir.path
    stagedAppPath = stagedAppURL.path

    emitState(
      SelfUpdateStateSnapshot(
        phase: .readyToRestart,
        build: inspectedBuild,
        version: params.version,
        name: params.name,
        receivedBytes: params.size,
        totalBytes: params.size,
        canOpenInstaller: true,
        canRetry: false,
        errorCode: nil,
        message: nil,
        requiredBytes: nil
      )
    )
  }

  private func hasQuarantineAttribute(path: String) -> Bool {
    getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
  }

  private func applyAndRestart() -> FlutterError? {
    guard state.phase == .readyToRestart,
      let stageDir = stagedDirPath,
      let stagedApp = stagedAppPath,
      let newBuild = verifiedBuild,
      let params = activeRequest
    else {
      return FlutterError(code: SelfUpdateErrorCode.stageFailed.rawValue, message: "更新尚未就绪，请重新下载。", details: nil)
    }

    // 退出前最後一次複查多實例佔用，避免預備完畢到點擊重啟之間有新實例開啟。
    let env = SelfUpdatePreflightChecker.liveEnvironment(policy: policy)
    let others = env.runningInstancesProvider(env.appURL, env.ownPid)
    if !others.isEmpty {
      let isOtherUser = others.contains { $0.uid != env.ownUid }
      let code: SelfUpdateErrorCode = isOtherUser ? .otherInstanceOtherUser : .otherInstanceSameUser
      let msg = isOtherUser
        ? "其他系统用户正在使用此应用，无法自动替换。请待其他用户退出后重试，或打开安装包手动更新。"
        : "检测到此应用还有其他运行中的窗口实例，请关闭其他实例后重试，或打开安装包手动更新。"
      cleanupStagedDirIfAny()
      emitState(
        SelfUpdateStateSnapshot(
          phase: .manualRequired,
          build: newBuild,
          version: params.version,
          name: params.name,
          receivedBytes: params.size,
          totalBytes: params.size,
          canOpenInstaller: verifiedDmgPath != nil,
          canRetry: true,
          errorCode: code,
          message: msg,
          requiredBytes: nil
        )
      )
      return FlutterError(code: code.rawValue, message: msg, details: nil)
    }

    // 優先選用已完整通過 Ed25519 簽章、SHA-256 與 codesign --strict 校驗的新版 App 內嵌助手，
    // 讓對更新助手本身的修正可在當次升級立即生效；若不存在才退回目前版本內嵌的助手。
    let stagedHelper = URL(fileURLWithPath: stagedApp)
      .appendingPathComponent("Contents/Helpers/tap-code-updater")
    let fallbackHelper = Bundle.main.bundleURL
      .appendingPathComponent("Contents/Helpers/tap-code-updater")
    let embeddedHelper = FileManager.default.isExecutableFile(atPath: stagedHelper.path)
      ? stagedHelper
      : fallbackHelper
    guard FileManager.default.isExecutableFile(atPath: embeddedHelper.path) else {
      log("missing embedded helper at \(stagedHelper.path) and \(fallbackHelper.path)")
      return FlutterError(
        code: SelfUpdateErrorCode.helperMissing.rawValue,
        message: "当前构建缺少更新助手程序，请打开安装包手动替换。",
        details: nil
      )
    }

    let updatesRoot = Self.updatesRootURL(bundleId: bundleId)
    let cacheDir = updatesRoot.appendingPathComponent(String(params.build))
    let helperCopy = cacheDir.appendingPathComponent("tap-code-updater")
    let planFile = cacheDir.appendingPathComponent("plan.json")

    do {
      try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
      _ = chmod(cacheDir.path, 0o700)
      try? FileManager.default.removeItem(at: helperCopy)
      try FileManager.default.copyItem(at: embeddedHelper, to: helperCopy)
      _ = chmod(helperCopy.path, 0o700)

      let plan = HelperUpdatePlan(
        parentPid: getpid(),
        targetApp: Bundle.main.bundleURL.standardizedFileURL.path,
        stagedApp: stagedApp,
        stageDir: stageDir,
        bundleId: bundleId,
        appName: appName,
        oldBuild: ownBuild,
        newBuild: newBuild,
        cacheDir: cacheDir.path,
        launchedBuildFile: updatesRoot.appendingPathComponent("launched-build").path,
        lastErrorFile: Self.lastErrorURL(bundleId: bundleId).path,
        logFile: Self.updaterLogURL().path,
        installerPath: verifiedDmgPath
      )
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      let planData = try encoder.encode(plan)
      try planData.write(to: planFile, options: .atomic)
      _ = chmod(planFile.path, 0o600)
    } catch {
      log("failed to prepare helper copy or plan.json: \(error)")
      return FlutterError(
        code: SelfUpdateErrorCode.restartFailed.rawValue,
        message: "准备重启替换失败，请重试或打开安装包手动替换。",
        details: nil
      )
    }

    // 以 posix_spawn + POSIX_SPAWN_SETSID 啟動獨立小程序，確保主程式退出後不受終端／程序組訊號影響。
    let spawnArgs = [helperCopy.path, "--plan", planFile.path]
    var attr: posix_spawnattr_t?
    guard posix_spawnattr_init(&attr) == 0 else {
      return FlutterError(code: SelfUpdateErrorCode.restartFailed.rawValue, message: "启动更新助手失败。", details: nil)
    }
    defer { posix_spawnattr_destroy(&attr) }
    guard posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID)) == 0 else {
      return FlutterError(code: SelfUpdateErrorCode.restartFailed.rawValue, message: "启动更新助手失败。", details: nil)
    }

    var cArgs: [UnsafeMutablePointer<CChar>?] = spawnArgs.map { strdup($0) }
    cArgs.append(nil)
    defer {
      for ptr in cArgs where ptr != nil { free(ptr) }
    }
    var cEnv: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map {
      strdup("\($0.key)=\($0.value)")
    }
    cEnv.append(nil)
    defer {
      for ptr in cEnv where ptr != nil { free(ptr) }
    }

    var childPid: pid_t = 0
    let rc = posix_spawn(&childPid, helperCopy.path, nil, &attr, &cArgs, &cEnv)
    guard rc == 0 else {
      log("posix_spawn tap-code-updater failed rc=\(rc) (\(String(cString: strerror(rc))))")
      return FlutterError(code: SelfUpdateErrorCode.restartFailed.rawValue, message: "启动更新助手失败。", details: nil)
    }

    terminatingForUpdate = true
    log("spawned tap-code-updater childPid=\(childPid) oldBuild=\(ownBuild) newBuild=\(newBuild)")
    emitState(
      SelfUpdateStateSnapshot(
        phase: .restarting,
        build: newBuild,
        version: params.version,
        name: params.name,
        receivedBytes: params.size,
        totalBytes: params.size,
        canOpenInstaller: false,
        canRetry: false,
        errorCode: nil,
        message: nil,
        requiredBytes: nil
      )
    )
    return nil
  }

  /// 安全打開已驗簽 DMG：無論是本次剛驗證通過，或重啟回滾後自 last-update-error.json 取得的 DMG，
  /// 開啟前必再次以內嵌公鑰驗證同目錄 .sig 與檔案內容，絕不打開未驗簽或遭竄改的檔案。
  private func openVerifiedInstaller() -> FlutterError? {
    let candidatePath: String?
    if let verifiedDmgPath, FileManager.default.fileExists(atPath: verifiedDmgPath) {
      candidatePath = verifiedDmgPath
    } else if let stored = readLastErrorStruct(),
      stored.canOpenInstaller,
      let path = stored.installerPath,
      FileManager.default.fileExists(atPath: path)
    {
      candidatePath = path
    } else {
      candidatePath = nil
    }

    guard let dmgPath = candidatePath else {
      return FlutterError(
        code: SelfUpdateErrorCode.signatureInvalid.rawValue,
        message: "未找到已通过签名校验的安装包。",
        details: nil
      )
    }

    // 強制確認檔案位於本 App 的專屬更新快取目錄並重驗 Ed25519 簽章。
    let updatesRootReal = Self.updatesRootURL(bundleId: bundleId).standardizedFileURL.resolvingSymlinksInPath().path
    let dmgReal = URL(fileURLWithPath: dmgPath).standardizedFileURL.resolvingSymlinksInPath().path
    guard dmgReal.hasPrefix(updatesRootReal + "/") else {
      return FlutterError(
        code: SelfUpdateErrorCode.signatureInvalid.rawValue,
        message: "安装包路径无效，拒绝打开。",
        details: nil
      )
    }
    let sigURL = URL(fileURLWithPath: dmgPath + ".sig")
    do {
      let sigData = try Data(contentsOf: sigURL)
      let parsed = try SSHSigVerifier.parseAndCheckHeader(
        sigData: sigData,
        expectedNamespace: SSHSigVerifier.macOSNamespace,
        trustedPubkeys: policy.trustedPubkeys
      )
      try SSHSigVerifier.verifyFile(fileURL: URL(fileURLWithPath: dmgPath), parsed: parsed)
    } catch {
      log("openInstaller re-verification failed: \(error)")
      try? FileManager.default.removeItem(atPath: dmgPath)
      return FlutterError(
        code: SelfUpdateErrorCode.signatureInvalid.rawValue,
        message: "安装包签名校验未通过，已拒绝打开并删除文件。",
        details: nil
      )
    }

    let opened = runSubprocess("/usr/bin/open", [dmgPath])
    guard opened.exitCode == 0 else {
      return FlutterError(
        code: SelfUpdateErrorCode.mountFailed.rawValue,
        message: "无法打开安装包，请前往发布页面手动下载。",
        details: nil
      )
    }
    return nil
  }

  private func cancelActiveWork() {
    cancelRequested = true
    if let dlTask = activeDownloadTask {
      let params = activeRequest
      let etag = activeDownloadEtag
      let cacheDir = params.map { Self.updatesRootURL(bundleId: bundleId).appendingPathComponent(String($0.build)) }
      dlTask.cancel { [weak self] data in
        guard let self, let data, !data.isEmpty, let params, let cacheDir else { return }
        self.queue.async {
          self.saveResumeData(data, params: params, etag: etag, cacheDir: cacheDir)
        }
      }
      activeDownloadTask = nil
    }
    activeDataTask?.cancel()
    activeDataTask = nil
    activeSession?.invalidateAndCancel()
    activeSession = nil
    cleanupStagedDirIfAny()
    emitState(
      SelfUpdateStateSnapshot(
        phase: .idle,
        build: state.build,
        version: state.version,
        name: state.name,
        receivedBytes: 0,
        totalBytes: state.totalBytes,
        canOpenInstaller: false,
        canRetry: true,
        errorCode: .cancelled,
        message: nil,
        requiredBytes: nil
      )
    )
  }

  private func discardStaged() -> [String: Any] {
    guard !isBusy() else { return state.toDictionary() }
    cleanupStagedDirIfAny()
    verifiedDmgPath = nil
    verifiedBuild = nil
    let next = SelfUpdateStateSnapshot(phase: .idle)
    emitState(next)
    return next.toDictionary()
  }

  private func cleanupStagedDirIfAny() {
    if let stageDir = stagedDirPath {
      try? FileManager.default.removeItem(atPath: stageDir)
    }
    stagedDirPath = nil
    stagedAppPath = nil
  }

  private func cleanupStagedOnNormalExit() {
    queue.sync {
      guard !terminatingForUpdate else { return }
      cleanupStagedDirIfAny()
    }
  }

  private func purgeDownloadArtifacts(cacheDir: URL) {
    verifiedDmgPath = nil
    verifiedBuild = nil
    let fm = FileManager.default
    // 先逐一清除敏感安裝與校驗檔，再移除整個快取目錄，確保任何單一子項受阻時也不殘留未過驗證的檔案。
    for name in ["package.dmg", "package.dmg.part", "package.dmg.sha256", "package.dmg.sig", "resume.data", "resume.meta.json"] {
      try? fm.removeItem(at: cacheDir.appendingPathComponent(name))
    }
    try? fm.removeItem(at: cacheDir)
  }

  private func fail(
    params: SelfUpdateRequestParams,
    code: SelfUpdateErrorCode,
    message: String,
    canRetry: Bool,
    canOpenInstaller: Bool = false
  ) {
    emitState(
      SelfUpdateStateSnapshot(
        phase: .failed,
        build: params.build,
        version: params.version,
        name: params.name,
        receivedBytes: state.receivedBytes,
        totalBytes: params.size,
        canOpenInstaller: canOpenInstaller && verifiedDmgPath != nil,
        canRetry: canRetry,
        errorCode: code,
        message: message,
        requiredBytes: nil
      )
    )
  }

  private func readLastErrorStruct() -> StoredLastError? {
    let url = Self.lastErrorURL(bundleId: bundleId)
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(StoredLastError.self, from: data)
  }

  private func readLastErrorDictionary() -> [String: Any]? {
    guard let stored = readLastErrorStruct() else { return nil }
    let hasInstaller: Bool = {
      guard stored.canOpenInstaller, let path = stored.installerPath else { return false }
      return FileManager.default.fileExists(atPath: path)
    }()
    return [
      "code": stored.code,
      "message": stored.message,
      "oldBuild": stored.oldBuild,
      "newBuild": stored.newBuild,
      "timestamp": stored.timestamp,
      "canOpenInstaller": hasInstaller,
    ]
  }
}
