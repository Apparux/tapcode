// Windows 用戶端管理本機執行內核的純邏輯：路徑、server.env、PID 紀錄、PowerShell 命令組成與輸出分類。
// 讀檔與執行程式在 lib/platform/local_service_windows.dart；部署由 scripts/install.ps1 與 scripts/tap-code.ps1 負責，
// 這裡的路徑與檔案格式必須跟它們一致（Get-TapInstancePaths、Read-TapEnvFile、Read-TapPidRecord、Get-TapHealthUrl）。
// 只用 dart:convert，不匯入 Flutter，方便在 Linux 上測試，也讓驗收工具能以 `dart compile exe` 在 Windows 上直接呼叫。
import 'dart:convert';

import 'local_service.dart';

/// 本機執行內核的實例名稱：與 Mac 一樣固定為 `tap-code`（終端機裡的 `tap-code` 命令管理同一份）。
const windowsLocalInstance = 'tap-code';

/// install.ps1 與 tap-code.ps1 未設定 `TAP_CODE_LISTEN` 時的監聽位址。
const windowsDefaultListen = '127.0.0.1:3001';

/// 用戶端自己建立的登入憑據標籤（「访问凭据」清單裡看得到）。
const windowsLoginLabel = 'Windows · Tap Code';

/// 測試用實例名稱的格式（只在 debug／profile 建置生效，見 lib/platform/local_service.dart）。
final windowsTestInstancePattern = RegExp(r'^tap-local-test-[a-z0-9-]+$');

/// 呼叫端看得到的失敗原因（已轉成使用者看得懂的句子，不含腳本的原始輸出）。
class WindowsLocalServiceFailure implements Exception {
  const WindowsLocalServiceFailure(this.message, {this.code = 'local-service'});
  final String message;

  /// `busy`：另一項操作進行中；`local-service`：其他失敗（與 Mac 的平台通道錯誤碼相同）。
  final String code;

  @override
  String toString() => message;
}

/// Windows 本機執行內核的後端介面：回傳與 Mac 平台通道相同欄位的狀態（見 lib/platform/local_service.dart 的
/// LocalServiceStatus.fromMap），失敗時丟 [WindowsLocalServiceFailure]。網頁版用不到的實作見 local_service_windows_none.dart。
abstract interface class WindowsLocalBackend {
  Future<Map<String, Object?>> run(
    String action, {
    bool preview = false,
    String? channel,
    String? address,
    String? devRepo,
    String? devToken,
  });
}

/// 一個實例的所有路徑（同 scripts/tap-code.ps1 的 Get-TapInstancePaths）。[separator] 平時是反斜線；
/// 在 Linux 上測試讀寫真的檔案時傳 `/`。
class WindowsLocalPaths {
  WindowsLocalPaths({
    required String localAppData,
    required String appData,
    this.name = windowsLocalInstance,
    this.separator = r'\',
  }) : localAppData = _trimSeparators(localAppData),
       appData = _trimSeparators(appData);

  final String localAppData;
  final String appData;
  final String name;
  final String separator;

  static String _trimSeparators(String path) {
    var out = path.trim();
    while (out.length > 3 && (out.endsWith(r'\') || out.endsWith('/'))) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  String join(String base, String child) => '$base$separator$child';

  String get installDir => join(localAppData, name);
  String get releasesDir => join(installDir, 'releases');
  String get currentLink => join(installDir, 'current');
  String get currentFile => join(installDir, 'current.txt');
  String get dataDir => join(installDir, 'data');
  String get pidFile => join(dataDir, 'server.pid');
  String get logFile => join(join(dataDir, 'logs'), 'tap-code.log');
  String get deployLock => join(installDir, '.deploy.lock');
  String get configDir => join(appData, name);
  String get envFile => join(configDir, 'server.env');
  String get taskName => 'Tap-Code-$name';

  String releaseDir(String release) => join(releasesDir, release);
}

/// 版本資料夾名稱是否安全（同 Test-TapSafeReleaseName）：不含路徑分隔符號與控制字元、不以 `.` 開頭。
bool isSafeWindowsReleaseName(String name) {
  if (name.trim().isEmpty) return false;
  if (name.contains('/') || name.contains(r'\')) return false;
  if (name.startsWith('.')) return false;
  return !name.codeUnits.any((unit) => unit < 32);
}

/// 讀 `current.txt` 的內容：安全的版本資料夾名稱，否則 null（再改看 `current` 目錄聯結）。
String? parseWindowsCurrentRelease(String text) {
  final name = text.trim();
  return isSafeWindowsReleaseName(name) ? name : null;
}

/// 版本資訊 `release.json`：介面顯示的版本號與 Mac 一樣先取 `serverVersion`，沒有才取 `version`。
String parseWindowsReleaseVersion(String text) {
  try {
    final data = jsonDecode(text);
    if (data is! Map) return '';
    for (final key in ['serverVersion', 'version']) {
      final value = data[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
  } on FormatException {
    return '';
  }
  return '';
}

/// 解析 server.env（同 Read-TapEnvFile）：略過空行與 `#`、`;` 開頭的註解，去掉成對的引號；同一個鍵以最後一行為準。
Map<String, String> parseWindowsServerEnv(String text) {
  final map = <String, String>{};
  for (final raw in const LineSplitter().convert(_stripBom(text))) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#') || line.startsWith(';')) continue;
    final eq = line.indexOf('=');
    if (eq <= 0) continue;
    final key = line.substring(0, eq).trim();
    var value = line.substring(eq + 1).trim();
    if (value.length >= 2 &&
        ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'")))) {
      value = value.substring(1, value.length - 1);
    }
    if (key.isNotEmpty) map[key] = value;
  }
  return map;
}

String _stripBom(String text) => text.startsWith('\uFEFF') ? text.substring(1) : text;

String? _envLineKey(String line) {
  final trimmed = line.trim();
  if (trimmed.isEmpty || trimmed.startsWith('#') || trimmed.startsWith(';')) return null;
  final eq = trimmed.indexOf('=');
  if (eq <= 0) return null;
  return trimmed.substring(0, eq).trim();
}

/// 把 server.env 的 [key] 改成 [value]：保留其他設定、註解與空行，原本有多行時只留第一行的位置。
String updateWindowsServerEnv(String? previous, String key, String value) {
  final entry = '$key=$value';
  if (previous == null || previous.trim().isEmpty) return '$entry\n';
  final lines = <String>[];
  var replaced = false;
  for (final line in const LineSplitter().convert(_stripBom(previous))) {
    if (_envLineKey(line) == key) {
      if (!replaced) {
        lines.add(entry);
        replaced = true;
      }
    } else {
      lines.add(line);
    }
  }
  if (!replaced) lines.add(entry);
  return '${lines.join('\n')}\n';
}

/// 拿掉 server.env 裡的 [key]（還原時原本沒有這一項）；剩下沒有內容時回傳 null。
String? removeWindowsServerEnvKey(String? previous, String key) {
  if (previous == null) return null;
  final lines = [
    for (final line in const LineSplitter().convert(_stripBom(previous)))
      if (_envLineKey(line) != key) line,
  ];
  if (lines.every((line) => line.trim().isEmpty)) return null;
  return '${lines.join('\n')}\n';
}

/// PID 紀錄 `data\server.pid`（同 Read-TapPidRecord）：`{"pid":N,"exe":"…","startedAt":"…"}`，舊格式只有數字。
int? parseWindowsPidRecord(String text) {
  final raw = text.trim();
  if (raw.isEmpty) return null;
  if (raw.startsWith('{')) {
    try {
      final data = jsonDecode(raw);
      final pid = data is Map ? data['pid'] : null;
      return pid is int && pid > 0 ? pid : null;
    } on FormatException {
      return null;
    }
  }
  final pid = int.tryParse(raw);
  return pid != null && pid > 0 ? pid : null;
}

/// 健康檢查的回應 `{"ok":true,"pid":N}`：回應正常時回傳後端的 PID（舊版沒有 pid 時是 0），否則 null。
int? parseWindowsHealthz(String body) {
  try {
    final data = jsonDecode(body);
    if (data is! Map || data['ok'] != true) return null;
    final pid = data['pid'];
    return pid is int && pid > 0 ? pid : 0;
  } on FormatException {
    return null;
  }
}

/// 健康檢查要連的主機與埠（同 Get-TapHealthUrl）：監聽所有網卡時改連回環位址；無法解析時退回預設位址。
({String host, int port}) windowsHealthTarget(String listen) {
  final addr = listen.trim().isEmpty ? windowsDefaultListen : listen.trim();
  final v6 = RegExp(r'^\[([^\]]+)\]:(\d+)$').firstMatch(addr);
  if (v6 != null) {
    final host = v6.group(1)! == '::' ? '::1' : v6.group(1)!;
    return (host: host, port: int.parse(v6.group(2)!));
  }
  final v4 = RegExp(r'^([^:]+):(\d+)$').firstMatch(addr);
  if (v4 != null) {
    final host = v4.group(1)! == '0.0.0.0' ? '127.0.0.1' : v4.group(1)!;
    return (host: host, port: int.parse(v4.group(2)!));
  }
  return (host: '127.0.0.1', port: 3001);
}

/// 監聽位址裡的埠（1–65535）；無法解析時 null。
int? windowsListenPort(String listen) {
  final colon = listen.trim().lastIndexOf(':');
  if (colon < 0) return null;
  final port = int.tryParse(listen.trim().substring(colon + 1));
  return port != null && port >= 1 && port <= 65535 ? port : null;
}

/// 私有 IPv4（RFC 1918）。
bool isPrivateIpv4(String address) {
  try {
    final b = Uri.parseIPv4Address(address);
    return b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] <= 31) || (b[0] == 192 && b[1] == 168);
  } on FormatException {
    return false;
  }
}

/// 虛擬網卡（Hyper-V、WSL、VirtualBox、VMware、VPN）排在實體網卡之後，讓「本机局域网网卡」的第一個選項是手機連得到的那張。
bool isVirtualWindowsInterface(String name) {
  final lower = name.toLowerCase();
  const virtual = [
    'vethernet',
    'virtualbox',
    'vmware',
    'hyper-v',
    'wsl',
    'docker',
    'loopback',
    'vpn',
    'tailscale',
    'zerotier',
  ];
  return virtual.any(lower.contains);
}

/// 本機網卡上的私有 IPv4 與對應網卡名稱：去重，實體網卡在前。輸入是 `(網卡名稱, 位址)`。
({List<String> addresses, Map<String, String> interfaces}) windowsLanInterfaces(
  Iterable<(String name, String address)> entries,
) {
  final primary = <String>[];
  final secondary = <String>[];
  final interfaces = <String, String>{};
  for (final (name, address) in entries) {
    if (!isPrivateIpv4(address) || interfaces.containsKey(address)) continue;
    interfaces[address] = name;
    (isVirtualWindowsInterface(name) ? secondary : primary).add(address);
  }
  return (addresses: [...primary, ...secondary], interfaces: interfaces);
}

/// PowerShell 的單引號字串字面值。
String psLiteral(String value) => "'${value.replaceAll("'", "''")}'";

/// Windows 命令列的一個參數（CommandLineToArgvW 的規則）：含空白、引號或為空時加雙引號，引號前的反斜線加倍。
String windowsQuoteArg(String arg) {
  if (arg.isNotEmpty && !RegExp(r'[\s"]').hasMatch(arg)) return arg;
  final out = StringBuffer('"');
  var backslashes = 0;
  for (final ch in arg.split('')) {
    if (ch == r'\') {
      backslashes++;
      continue;
    }
    if (ch == '"') {
      out.write(r'\' * (backslashes * 2 + 1));
    } else {
      out.write(r'\' * backslashes);
    }
    backslashes = 0;
    out.write(ch);
  }
  out.write(r'\' * (backslashes * 2));
  out.write('"');
  return out.toString();
}

/// 外層 PowerShell 的腳本：先把主控台輸出改成 UTF-8，再以同一個（隱藏的）主控台執行內層的 PowerShell 跑 [script]。
/// 分兩層是因為 Windows PowerShell 5.1 在啟動時就照主控台的字碼頁（中文系統是 936）決定輸出編碼，
/// 同一個程序裡再改已來不及；內層啟動時讀到的是 UTF-8，`tap-code:` 開頭的訊息才能原樣比對。
/// 不用 `Start-Process -Wait`：它會等整個子程序樹，而啟動的執行內核要一直跑下去。
String windowsWrapperScript({required String powershell, required String script, required List<String> arguments}) {
  final inner = [
    '-NoProfile',
    '-NonInteractive',
    '-ExecutionPolicy',
    'Bypass',
    '-File',
    script,
    ...arguments,
  ].map(windowsQuoteArg).join(' ');
  return [
    r"try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}",
    r'$psi = New-Object System.Diagnostics.ProcessStartInfo',
    '\$psi.FileName = ${psLiteral(powershell)}',
    '\$psi.Arguments = ${psLiteral(inner)}',
    r'$psi.UseShellExecute = $false',
    r'$p = [System.Diagnostics.Process]::Start($psi)',
    r'$p.WaitForExit()',
    r'exit $p.ExitCode',
  ].join('\n');
}

/// `powershell.exe -EncodedCommand` 的參數：UTF-16LE 再 Base64（腳本裡的路徑與參數不必再經過命令列的引號規則）。
String encodePowerShellCommand(String script) {
  final bytes = <int>[];
  for (final unit in script.codeUnits) {
    bytes
      ..add(unit & 0xff)
      ..add(unit >> 8);
  }
  return base64.encode(bytes);
}

/// 外層 PowerShell 的完整參數。
List<String> windowsWrapperArguments({
  required String powershell,
  required String script,
  required List<String> arguments,
}) => [
  '-NoProfile',
  '-NonInteractive',
  '-ExecutionPolicy',
  'Bypass',
  '-EncodedCommand',
  encodePowerShellCommand(windowsWrapperScript(powershell: powershell, script: script, arguments: arguments)),
];

/// install.ps1 的參數：由用戶端安裝時不立即啟動（啟動另外以 tap-code.ps1 執行，好分辨是下載還是啟動失敗）、
/// 不建首次憑據（用戶端另外建自己的登入憑據）；仍加入使用者 PATH，讓終端機也能用 `tap-code` 命令。
List<String> windowsInstallArguments({
  String name = windowsLocalInstance,
  bool preview = false,
  bool dev = false,
  String? listen,
}) => [
  '-Name',
  name,
  '-NoStart',
  '-NoCredential',
  if (dev) '-Dev' else if (preview) '-Preview',
  if (listen != null && listen.isNotEmpty) ...['-Listen', listen],
];

/// tap-code.ps1 的參數（`--name` 一律明示，卸載才能照非互動確認執行）。
List<String> windowsManageArguments(String command, {String name = windowsLocalInstance}) => [
  '--name',
  name,
  ...switch (command) {
    'uninstall' => ['uninstall', '--yes', '--confirm-name', name],
    _ => [command],
  },
];

/// 執行腳本用的環境：拿掉上層的 `TAP_CODE_*`（用戶端若由 Tap-Code 會話啟動，會帶著會話的變數，安裝腳本也會把
/// `TAP_CODE_NAME`、`TAP_CODE_LISTEN` 當成參數）與 `PSModulePath`（PowerShell 7 的模組路徑會讓 5.1 載入不相容的模組）；
/// 只帶回發佈倉庫與 server.env 裡的更新來源與 GitHub 權杖（只經環境變數，不進命令列）。
Map<String, String> windowsScriptEnvironment(
  Map<String, String> parent, {
  String releaseRepo = '',
  Map<String, String> serverEnv = const {},
  String? installChannel,
  String? devRepo,
  String? devToken,
}) {
  final out = <String, String>{};
  parent.forEach((key, value) {
    final upper = key.toUpperCase();
    if (upper.startsWith('TAP_CODE_') || upper == 'PSMODULEPATH') return;
    out[key] = value;
  });
  out['GH_PROMPT_DISABLED'] = '1';
  if (installChannel == 'dev') {
    if (devRepo != null && devRepo.trim().isNotEmpty) {
      out['TAP_CODE_REPO'] = devRepo.trim();
    }
    if (devToken != null && devToken.trim().isNotEmpty) {
      out['TAP_CODE_GITHUB_TOKEN'] = devToken.trim();
    }
    return out;
  }
  if (installChannel == 'stable' || installChannel == 'preview') {
    // 公開倉正式版與預覽版固定使用公開發版倉庫，絕不附帶開發環境或本機 GitHub CLI 的私有憑據。
    out['TAP_CODE_REPO'] = releaseRepo.trim().isNotEmpty ? canonicalPublicReleaseRepo(releaseRepo) : publicReleaseRepo;
    out['TAP_CODE_NO_GH'] = '1';
    return out;
  }
  if (releaseRepo.trim().isNotEmpty) out['TAP_CODE_REPO'] = canonicalPublicReleaseRepo(releaseRepo);
  for (final key in ['TAP_CODE_UPDATE_REPO', 'TAP_CODE_GITHUB_TOKEN']) {
    final value = serverEnv[key];
    if (value != null && value.isNotEmpty) {
      out[key] = key == 'TAP_CODE_UPDATE_REPO' ? canonicalPublicReleaseRepo(value) : value;
    }
  }
  return out;
}

final _privateRepoLine = RegExp(
  r'^tap-code: (无法访问 [A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+：私有仓库(?:需要登录。请在终端执行 gh auth login 后重试|访问被拒绝，请检查私有仓库名称与 GitHub 访问令牌权限)。)$',
);

/// 安裝包核對失敗的固定句子（不含路徑或其他資料），原樣顯示。
const _verifyFailures = ['校验文件格式有误，尚未更改本机。', '安装包与校验文件不符，尚未更改本机。', '安装包结构有误，尚未更改本机。', '安装包缺少版本信息，尚未更改本机。'];

/// 腳本失敗時給使用者看的原因（同 macos/Runner/LocalService.swift 的 checked）：只認已知的固定句子，
/// 其他輸出可能含 CLI 的私人資料，一律不交給介面。
String classifyWindowsScriptFailure(String output, int code) {
  final lines = const LineSplitter().convert(output).map((line) => line.trim()).toList();
  for (final line in lines) {
    final match = _privateRepoLine.firstMatch(line);
    if (match != null) return match.group(1)!;
  }
  bool has(String text) => output.contains(text);
  if (has('tap-code: 尚未发布正式版。')) {
    return '尚未发布正式版。如需安装预览版，请将安装频道切换为「预览版」后重试。';
  }
  if (has('tap-code: 未能找到可安装的版本。')) {
    return '当前频道尚未发布适用于此平台的执行内核版本。如使用私有仓库开发版，请开启开发环境并填写私有仓库与访问令牌。';
  }
  if (has('tap-code: 安装开发版须通过 TAP_CODE_REPO')) {
    return '请填写开发版的私有仓库地址（格式：owner/repo）。';
  }
  if (has('tap-code: GitHub 的匿名查询次数已用完')) {
    return 'GitHub 的匿名查询次数已用完，请约一小时后再试，或登录 gh 后重试。';
  }
  if (has('仅支持 Windows x64')) {
    return '本机执行内核仅支持 64 位（x64）Windows。';
  }
  for (final sentence in _verifyFailures) {
    if (has('tap-code: $sentence')) return '$sentence请稍后重试。';
  }
  const downloadFailures = [
    'tap-code: 无法下载更新',
    'tap-code: 未能下载安装包',
    'tap-code: 未能下载校验文件',
    'tap-code: GitHub CLI 未能下载安装包',
  ];
  if (downloadFailures.any(has)) {
    return '无法下载版本。请检查网络；私有仓库需要在本机登录 GitHub CLI（gh auth login）。';
  }
  if (has('的另一项更新或维护操作正在进行')) {
    return '本机执行内核的另一项更新或维护操作正在进行，请稍后重试。';
  }
  if (has('未通过健康检查')) {
    return '本机执行内核未通过健康检查。请查看内核日志，确认端口未被占用。';
  }
  if (has('tap-code: 未设置 LOCALAPPDATA 或 APPDATA') || has('tap-code: 未设置 LOCALAPPDATA 环境变量')) {
    return '无法确定当前用户的安装目录（未设置 LOCALAPPDATA 或 APPDATA）。';
  }
  return '操作失败（退出码 $code）。请查看执行内核日志。';
}

/// 卸載失敗時的說明（同 Mac 的 checkedUninstall）：卸載腳本不輸出憑據，取 `tap-code:` 開頭的最後 4 行（最多 400 字）。
String windowsUninstallFailure(String stderr, String stdout, int code) {
  String pick(String text, {required bool prefixed}) {
    final lines = const LineSplitter()
        .convert(text)
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && (!prefixed || line.startsWith('tap-code:')))
        .toList();
    if (lines.isEmpty) return '';
    final joined = lines.sublist(lines.length > 4 ? lines.length - 4 : 0).join('\n');
    return joined.length <= 400 ? joined : joined.substring(joined.length - 400);
  }

  final detail = [
    pick(stderr, prefixed: true),
    pick(stdout, prefixed: true),
  ].firstWhere((text) => text.isNotEmpty, orElse: () => '');
  if (detail.isNotEmpty) return '卸载失败（退出码 $code）：$detail';
  return '卸载失败（退出码 $code）。请查看执行内核日志。';
}

/// `tap-code-server token create` 的輸出：`{"id":"…","token":"…",…}`。
({String id, String token})? parseWindowsTokenCreate(String stdout) {
  final text = stdout.trim();
  final start = text.indexOf('{');
  final end = text.lastIndexOf('}');
  if (start < 0 || end <= start) return null;
  try {
    final data = jsonDecode(text.substring(start, end + 1));
    if (data is! Map) return null;
    final id = data['id'];
    final token = data['token'];
    if (id is! String || token is! String || id.isEmpty || token.isEmpty) return null;
    return (id: id, token: token);
  } on FormatException {
    return null;
  }
}

/// 預先試綁監聽位址時的結果分類（Windows 的 WSA 錯誤碼；Linux、macOS 的 errno 也認，方便測試）。
enum WindowsBindProblem { inUse, unavailable, denied, other }

WindowsBindProblem classifyWindowsBindError(int? code) => switch (code) {
  10048 || 98 || 48 => WindowsBindProblem.inUse,
  10049 || 99 || 49 => WindowsBindProblem.unavailable,
  10013 || 13 || 1 => WindowsBindProblem.denied,
  _ => WindowsBindProblem.other,
};

/// 預先試綁失敗時的說明。[pairedFor] 是正在套用的位址（試綁的是它附帶的本機回環位址時）。
String windowsBindProblemMessage(
  WindowsBindProblem problem, {
  required String formatted,
  required String host,
  String name = windowsLocalInstance,
  String? pairedFor,
  bool installed = true,
  int? code,
}) {
  switch (problem) {
    case WindowsBindProblem.inUse:
      if (pairedFor != null) {
        return '本机回环地址 $formatted 已被其他程序占用，无法应用 $pairedFor（本机客户端需通过 $formatted 连接执行内核）。'
            '请改用其他端口，或停止占用该端口的程序。';
      }
      return installed
          ? '监听地址 $formatted 已被其他程序占用，$name 未能启动。请改用其他端口，或停止占用该端口的程序。'
          : '监听地址 $formatted 已被其他程序占用，$name 未能启动。请停止占用该端口的程序后重试。';
    case WindowsBindProblem.unavailable:
      return '本机没有网络地址 $host，无法监听 $formatted。请选择当前可用的局域网地址。';
    case WindowsBindProblem.denied:
      // Windows 沒有特權埠；10013 多半是被系統保留的埠段（Hyper-V、WSL 會保留一段埠）。
      return '无法监听 $formatted：该端口已被系统保留或无权限使用。请改用其他端口。';
    case WindowsBindProblem.other:
      return '无法监听 $formatted（系统错误码 ${code ?? '未知'}）。';
  }
}

/// 套用監聽位址後重啟失敗時的說明（同 Mac 的 diagnoseListenFailure，Windows 只看腳本輸出）。
String windowsListenFailureMessage({
  required String formatted,
  required bool envRestored,
  required bool serviceRestored,
}) {
  final restoreNote = !envRestored
      ? '未能自动还原配置文件，请检查 %APPDATA%\\$windowsLocalInstance\\server.env'
      : !serviceRestored
      ? '已恢复原监听设置，但本机执行内核未能重新启动，请查看内核日志'
      : '已恢复原监听设置';
  return '应用监听地址 $formatted 失败，$restoreNote。请查看内核日志，确认端口未被占用。';
}

/// 套用監聽位址前要試綁的位址：要套用的位址本身，加上非回環位址時附帶的本機回環位址（後端只聽一個對外位址時也聽
/// 127.0.0.1 的同一個埠，見 server/src/main.rs 的 loopback_twin）。每一項附上「是否忽略自己占用」：
/// 運行中的執行內核已經聽著同一個埠時，被自己占用不算衝突。
List<({String host, int port, String formatted, bool ignoreInUse, String? pairedFor})> windowsListenProbes({
  required ParsedLocalListen target,
  required String currentAddress,
  required bool running,
}) {
  final current = tryParseLocalListen(currentAddress);
  final currentPort = windowsListenPort(currentAddress);
  var unknownSelf = false;
  var selfHosts = <String>{};
  if (running && currentPort == target.port) {
    if (current == null) {
      // 終端機手改的非 IPv4 位址（例如 [::]:3001）可能已涵蓋同埠的 IPv4 位址。
      unknownSelf = true;
    } else if (current.isWildcard || current.isLoopback) {
      selfHosts = {current.host};
    } else {
      selfHosts = {current.host, '127.0.0.1'};
    }
  }
  return [
    (
      host: target.host,
      port: target.port,
      formatted: target.formatted,
      ignoreInUse: unknownSelf || selfHosts.contains(target.host) || selfHosts.contains('0.0.0.0'),
      pairedFor: null,
    ),
    if (target.host != '127.0.0.1')
      (
        host: '127.0.0.1',
        port: target.port,
        formatted: '127.0.0.1:${target.port}',
        ignoreInUse: unknownSelf || selfHosts.contains('127.0.0.1') || selfHosts.contains('0.0.0.0'),
        pairedFor: target.formatted,
      ),
  ];
}
