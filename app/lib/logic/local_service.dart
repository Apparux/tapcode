// 「本机执行内核」（lib/pages/local_service.dart）與「局域网访问」（lib/pages/settings/lan_page.dart）共用邏輯。
import '../api/address.dart' show normalizeAddress;
import 'compat.dart' show canonicalPublicReleaseRepo;
import 'pair_link.dart' show isLoopbackHost;

export 'compat.dart' show canonicalPublicReleaseRepo, publicReleaseRepo;

/// 「更新内核」的確認：還由旧版托管应用代管時（`serviceMode == 'app'`），有新版本時部署腳本先遷移再換版本（已是最新時不遷移）。
/// 跟設定「关于与更新」的 migrateNote 同一套說法；「登录时打开」的提醒在做完之後照腳本寫的顯示。
const localUpdateMigrateText =
    '将从当前更新频道下载并应用新版本。此部署仍由旧版托管应用管理执行内核：有新版本时，将先迁移到当前用户的 LaunchAgent，'
    '旧版托管应用移至废纸篓，其访问凭据与应用数据一并清除；执行内核会重启一次，受保管程序托管的会话不会中断。客户端本身不会被替换。';

/// 遷移過的更新做完時那一行（打勾的那一行）。
const localUpdateMigratedText = '已迁移到系统服务并完成更新';

/// 部署腳本的遷移結果給面板看的寫法：一行一則，最後一行是「已迁移到系统服务，请使用「Tap-Code 客户端」维护。」接著移除舊 App
/// 的結果與要使用者自己做的事（「登录时打开」要到系統設定移除；沒移乾淨時寫 retire-app），前面幾行是移除時的提醒。開頭那一句
/// 在客户端裡多餘（面板上面那一行已寫完成），拿掉；其他照原樣。沒有遷移時（[note] 是 null 或空的）是 null。
String? retireNoteText(String? note) {
  final text = note?.trim() ?? '';
  if (text.isEmpty) return null;
  final lines = text.split('\n').map((line) => line.trim()).where((line) => line.isNotEmpty).toList();
  final last = lines.removeLast().replaceFirst(RegExp(r'^已迁移到系统服务[^。]*。'), '');
  final shown = [...lines, if (last.isNotEmpty) last];
  return shown.isEmpty ? null : shown.join('\n');
}

/// 遷移結果裡有沒有沒做成的（移不到废纸篓、凭据沒撤銷…）：有時面板用提醒的顏色。
bool retireNoteFailed(String note) => note.contains('未能');

/// 本機面板「卸载内核」列表項副標：依新舊卸載引擎是否移除部署設定寫實，無法判斷時用不提部署設定的中性說法。
String localUninstallEntryNote(bool? managedUninstall) => switch (managedUninstall) {
  true => '移除执行内核与部署设置，保留会话记录与数据',
  false => '移除执行内核，保留会话记录、部署设置与数据',
  null => '移除执行内核，保留会话记录与数据',
};

/// 本機面板卸載確認文案：新引擎會移除部署設定，舊引擎會保留部署設定，未知時採中性說法。
String localUninstallConfirmText(bool? managedUninstall) => switch (managedUninstall) {
  true => '卸载将停止本机执行内核并结束该内核的所有运行中会话。会话记录、访问凭据与自定义插件、主题将保留；部署设置将移除，重新安装时需重新指定。',
  false => '卸载将停止本机执行内核并结束该内核的所有运行中会话。会话记录、访问凭据、部署设置与自定义插件、主题将保留。',
  null => '卸载将停止本机执行内核并结束该内核的所有运行中会话。会话记录、访问凭据与自定义插件、主题将保留。',
};

/// 本機面板卸載完成文案：與確認文案一致，照實際執行的卸載引擎寫實。
String localUninstallCompletedText(bool? managedUninstall) => switch (managedUninstall) {
  true => '已卸载本机执行内核；会话记录、访问凭据与自定义插件、主题已保留，部署设置已移除',
  false => '已卸载本机执行内核；会话记录、访问凭据、部署设置与自定义插件、主题已保留',
  null => '已卸载本机执行内核；会话记录、访问凭据与自定义插件、主题已保留',
};

/// 區域網訪問已開啟時的常駐琥珀色提醒文案。
const localLanActiveBannerText = '局域网访问已开启（明文传输）';

/// 「局域网访问」一節的說明：對外監聽時系統防火牆的詢問（Mac 是 macOS 防火墙，Windows 是 Windows 防火墙）。
String localLanFirewallNote({bool windows = false}) => windows
    ? '对外监听或更新执行内核后，Windows 防火墙可能询问是否允许 tap-code-server 访问网络，请勾选当前使用的网络类型并选择允许。'
          '后续更新执行内核不会重置此监听设置。'
    : '对外监听或更新执行内核后，macOS 防火墙可能询问是否允许传入网络连接，请选择允许。后续更新执行内核不会重置此监听设置。';

/// 開啟區域網瀏覽器訪問前的明文風險提示與加密替代建議。[windows] 為 Windows 用戶端時改寫防火牆的說法。
List<String> localLanRiskPoints(int port, {bool windows = false}) => [
  '局域网内以 HTTP 明文传输，登录凭据、终端内容与文件可能被同一网络中的其他设备截获。',
  '浏览器会将该地址视为不安全来源，剪贴板、系统通知等功能可能无法使用。',
  '此设置在更换网络后仍然有效；「所有网卡」会对本机连接的所有网络开放（包括公共 Wi-Fi 与 VPN），离开可信网络前请关闭。',
  '指定具体网卡地址时，更换网络或本机 IP 变动后执行内核将无法启动，届时需在面板改为仅本机或重新选择地址。',
  '仅建议在可信的家庭或办公网络中使用；对外监听或更新执行内核后，${windows ? 'Windows' : 'macOS'} 防火墙可能询问是否允许传入网络连接。'
      '更改端口后客户端将更新已保存的本机连接，如未自动恢复请重新连接本机执行内核。',
  '需要从外网或更安全地访问时，建议使用 Tailscale Serve（tailscale serve --bg http://127.0.0.1:$port）或 iPhone 客户端的「附近连接」。',
];

/// 解析並正規化後的本機執行內核 IPv4 監聽地址。
class ParsedLocalListen {
  const ParsedLocalListen({
    required this.formatted,
    required this.host,
    required this.port,
    required this.isLoopback,
    required this.isWildcard,
  });

  /// 正規化後的 `IPv4:PORT`。
  final String formatted;

  /// 正規化後的 IPv4 字面量。
  final String host;
  final int port;

  /// 是否為本機迴環位址（IPv4 `127.0.0.0/8`）。
  final bool isLoopback;

  /// 是否監聽所有網卡（IPv4 `0.0.0.0`）。
  final bool isWildcard;

  /// 非迴環位址視為已開啟區域網／對外訪問。
  bool get isLanEnabled => !isLoopback;
}

/// 驗證監聽埠號（`1–65535` 純十進位數字）。
({int? port, String? error}) validateLocalListenPort(String raw) {
  if (raw.contains('\n') || raw.contains('\r')) {
    return (port: null, error: '不能包含换行');
  }
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return (port: null, error: '请输入端口');
  }
  if (!RegExp(r'^\d+$').hasMatch(trimmed)) {
    return (port: null, error: '端口格式有误，请输入 1–65535 之间的数字');
  }
  final port = int.tryParse(trimmed);
  if (port == null || port < 1 || port > 65535) {
    return (port: null, error: '端口格式有误，范围须为 1–65535');
  }
  return (port: port, error: null);
}

/// 驗證並正規化自訂監聽地址 `IPv4:PORT`（含 `0.0.0.0`，拒絕 IPv6、主機名、換行、空白、廣播與多播位址）。
({ParsedLocalListen? parsed, String? error}) validateLocalListenAddress(String raw) {
  if (raw.contains('\n') || raw.contains('\r')) {
    return (parsed: null, error: '不能包含换行');
  }
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return (parsed: null, error: '请输入监听地址');
  }
  if (RegExp(r'\s').hasMatch(trimmed)) {
    return (parsed: null, error: '格式有误，请输入 IPv4:端口（例如 192.168.1.20:3001）');
  }
  if (trimmed.toLowerCase().startsWith('http://') || trimmed.toLowerCase().startsWith('https://')) {
    return (parsed: null, error: '格式有误，请直接填写 IPv4:端口，无需包含 http://');
  }

  final parts = trimmed.split(':');
  if (trimmed.contains('[') || trimmed.contains(']') || parts.length > 2) {
    return (parsed: null, error: '格式有误，仅支持 IPv4 地址与端口（例如 192.168.1.20:3001）');
  }
  if (parts.length != 2 || parts[0].isEmpty) {
    return (parsed: null, error: '格式有误，请输入 IPv4:端口（例如 192.168.1.20:3001）');
  }
  if (!RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(parts[0])) {
    return (parsed: null, error: '格式有误，请输入明确的 IPv4:端口，不支持主机名');
  }
  final List<int> bytes;
  try {
    bytes = Uri.parseIPv4Address(parts[0]);
  } on FormatException {
    return (parsed: null, error: '格式有误，请输入有效的 IPv4 地址与端口');
  }
  final checkedPort = validateLocalListenPort(parts[1]);
  if (checkedPort.error != null) {
    return (parsed: null, error: checkedPort.error);
  }
  final allZero = bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 0;
  if (bytes[0] == 0 && !allZero) {
    return (parsed: null, error: '不支持 0.0.0.0 以外的 0.x.x.x 地址');
  }
  if (bytes[0] >= 224) {
    return (parsed: null, error: '不支持广播、多播或保留地址');
  }
  final host = '${bytes[0]}.${bytes[1]}.${bytes[2]}.${bytes[3]}';
  final port = checkedPort.port!;
  return (
    parsed: ParsedLocalListen(
      formatted: '$host:$port',
      host: host,
      port: port,
      isLoopback: bytes[0] == 127,
      isWildcard: allZero,
    ),
    error: null,
  );
}

ParsedLocalListen? tryParseLocalListen(String raw) => validateLocalListenAddress(raw).parsed;

/// 取出監聽地址中的埠號；無法解析時退回 [fallback]。
int localListenPortOrDefault(String raw, {int fallback = 3001}) {
  final parsed = tryParseLocalListen(raw);
  if (parsed != null) return parsed.port;
  final trimmed = raw.trim();
  final colon = trimmed.lastIndexOf(':');
  if (colon > 0 && colon + 1 < trimmed.length) {
    final port = validateLocalListenPort(trimmed.substring(colon + 1)).port;
    if (port != null) return port;
  }
  return fallback;
}

enum _RawListenKind { empty, loopback, wildcard, unicastIpv4, unicastIpv6, invalid }

int? _parseRawPortAllowZero(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || !RegExp(r'^\d+$').hasMatch(trimmed)) return null;
  final port = int.tryParse(trimmed);
  if (port == null || port < 0 || port > 65535) return null;
  return port;
}

({String host, int port, bool isLoopback, bool isWildcard})? _parseRawIpv4AllowZeroPort(String trimmed) {
  final parts = trimmed.split(':');
  if (trimmed.contains('[') || trimmed.contains(']') || parts.length != 2 || parts[0].isEmpty) return null;
  if (!RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(parts[0])) return null;
  final port = _parseRawPortAllowZero(parts[1]);
  if (port == null) return null;
  final List<int> bytes;
  try {
    bytes = Uri.parseIPv4Address(parts[0]);
  } on FormatException {
    return null;
  }
  final allZero = bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 0;
  if (bytes[0] == 0 && !allZero) return null;
  if (bytes[0] >= 224) return null;
  return (
    host: '${bytes[0]}.${bytes[1]}.${bytes[2]}.${bytes[3]}',
    port: port,
    isLoopback: bytes[0] == 127,
    isWildcard: allZero,
  );
}

int? _extractRawPortAllowZero(String raw) {
  if (raw.contains('\n') || raw.contains('\r')) return null;
  final trimmed = raw.trim();
  final parsed4 = _parseRawIpv4AllowZeroPort(trimmed);
  if (parsed4 != null) return parsed4.port;
  if (!trimmed.startsWith('[')) return null;
  final closeBracket = trimmed.indexOf(']:');
  if (closeBracket <= 1) return null;
  return _parseRawPortAllowZero(trimmed.substring(closeBracket + 2));
}

/// 取出設定檔中有效單播 IPv4 監聽地址的主機部分（支援埠 `0–65535`）；非單播 IPv4 回傳 null。
String? extractUnicastIpv4Host(String raw) {
  if (raw.contains('\n') || raw.contains('\r')) return null;
  final parsed = _parseRawIpv4AllowZeroPort(raw.trim());
  if (parsed == null || parsed.isLoopback || parsed.isWildcard) return null;
  return parsed.host;
}

_RawListenKind _classifyRawListen(String raw) {
  if (raw.contains('\n') || raw.contains('\r')) return _RawListenKind.invalid;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return _RawListenKind.empty;
  final parsed4 = _parseRawIpv4AllowZeroPort(trimmed);
  if (parsed4 != null) {
    if (parsed4.isLoopback) return _RawListenKind.loopback;
    if (parsed4.isWildcard) return _RawListenKind.wildcard;
    return _RawListenKind.unicastIpv4;
  }
  if (!trimmed.startsWith('[') || RegExp(r'\s').hasMatch(trimmed)) {
    return _RawListenKind.invalid;
  }
  final closeBracket = trimmed.indexOf(']:');
  if (closeBracket <= 1 || trimmed.indexOf('[', 1) != -1 || trimmed.indexOf(']', closeBracket + 1) != -1) {
    return _RawListenKind.invalid;
  }
  final portText = trimmed.substring(closeBracket + 2);
  if (_parseRawPortAllowZero(portText) == null) {
    return _RawListenKind.invalid;
  }
  final inside = trimmed.substring(1, closeBracket);
  final zoneIdx = inside.indexOf('%');
  final hasZone = zoneIdx != -1;
  if (hasZone && (zoneIdx == 0 || zoneIdx == inside.length - 1 || inside.indexOf('%', zoneIdx + 1) != -1)) {
    return _RawListenKind.invalid;
  }
  final ipv6Text = hasZone ? inside.substring(0, zoneIdx) : inside;
  final List<int> bytes;
  try {
    bytes = Uri.parseIPv6Address(ipv6Text);
  } on FormatException {
    return _RawListenKind.invalid;
  }
  if (bytes[0] == 0xff) return _RawListenKind.invalid;

  final first10Zero = bytes.take(10).every((b) => b == 0);
  final first15Zero =
      first10Zero && bytes[10] == 0 && bytes[11] == 0 && bytes[12] == 0 && bytes[13] == 0 && bytes[14] == 0;
  if (first15Zero && bytes[15] == 0) {
    return hasZone ? _RawListenKind.invalid : _RawListenKind.wildcard;
  }
  if (first15Zero && bytes[15] == 1) {
    return hasZone ? _RawListenKind.invalid : _RawListenKind.loopback;
  }
  if (first10Zero && bytes[10] == 0xff && bytes[11] == 0xff) {
    if (hasZone) return _RawListenKind.invalid;
    final b0 = bytes[12];
    final allZero4 = b0 == 0 && bytes[13] == 0 && bytes[14] == 0 && bytes[15] == 0;
    if (allZero4) return _RawListenKind.wildcard;
    if (b0 == 127) return _RawListenKind.loopback;
    if (b0 == 0 || b0 >= 224) return _RawListenKind.invalid;
    return _RawListenKind.unicastIpv6;
  }
  return _RawListenKind.unicastIpv6;
}

/// 是否為在設定檔中手動指定的有效非迴環 IPv6 監聽地址（如 `[::]:3001`、`[fd00::1]:3001`）。
bool isManualIpv6LocalListen(String raw) {
  if (_parseRawIpv4AllowZeroPort(raw.trim()) != null) return false;
  return switch (_classifyRawListen(raw)) {
    _RawListenKind.wildcard || _RawListenKind.unicastIpv6 => true,
    _ => false,
  };
}

/// 是否為在設定檔中手動將埠號設為 `0`（由系統隨機分配埠號）的有效非迴環監聽地址。
bool isEphemeralPortLocalListen(String raw) => switch (_classifyRawListen(raw)) {
  _RawListenKind.wildcard ||
  _RawListenKind.unicastIpv4 ||
  _RawListenKind.unicastIpv6 => _extractRawPortAllowZero(raw) == 0,
  _ => false,
};

/// 設定檔中的監聽地址是否為執行內核不支援的無效字串（如主機名 `localhost:3001`、缺埠號或多播位址）。
bool isInvalidLocalListen(String raw) => _classifyRawListen(raw) == _RawListenKind.invalid;

/// 目前監聽地址是否已開啟區域網／非迴環訪問。
/// 手動寫入的有效非迴環位址（含 `[::]:3001`、`0.0.0.0:0`、`[::]:0` 等）在運行與停止時一律算已開啟；
/// 客戶端無法識別的無效格式在運行中依安全防呆原則照已開啟處理，僅空值與明確迴環位址算關閉。
bool isLocalLanAccessEnabled(String raw, {bool running = false}) => switch (_classifyRawListen(raw)) {
  _RawListenKind.wildcard || _RawListenKind.unicastIpv4 || _RawListenKind.unicastIpv6 => true,
  _RawListenKind.invalid => running,
  _RawListenKind.empty || _RawListenKind.loopback => false,
};

/// 監聽地址在當前網路不可用或格式無效，且執行內核未運行（萬用位址 `0.0.0.0` 與 `[::]` 不算網卡失效）。
/// 原生助手提供 [addressAvailable]（以 `bind` 實測是否為 `EADDRNOTAVAIL`）時以其為準，不將 Tailscale／VPN／有效 IPv6 誤判為失效。
bool isLocalLanAddressUnavailable(
  String listenAddress,
  List<String> lanAddresses, {
  bool running = false,
  bool? addressAvailable,
}) {
  if (running) return false;
  return switch (_classifyRawListen(listenAddress)) {
    _RawListenKind.empty || _RawListenKind.loopback || _RawListenKind.wildcard => false,
    _RawListenKind.invalid => true,
    _RawListenKind.unicastIpv4 =>
      addressAvailable != null ? !addressAvailable : !lanAddresses.contains(extractUnicastIpv4Host(listenAddress)!),
    _RawListenKind.unicastIpv6 => addressAvailable != null ? !addressAvailable : true,
  };
}

/// 執行內核未運行時是否應隱藏摘要卡的「启动内核」按鈕：
/// 格式無效或原生助手實測該網卡位址在本機已不存在（`addressAvailable == false`）時隱藏；
/// 原生未提供實測欄位時僅在格式無效時隱藏，避免誤擋 Tailscale／VPN 等未列入 `lanAddresses` 的可用單播位址。
bool shouldHideLocalServiceStart(
  String listenAddress,
  List<String> lanAddresses, {
  bool running = false,
  bool? addressAvailable,
}) {
  if (running) return false;
  if (isInvalidLocalListen(listenAddress)) return true;
  if (addressAvailable != null) return !addressAvailable;
  return false;
}

final _repoSlugPattern = RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$');

/// 驗證並正規化開發環境的 GitHub 倉庫位址：接受 `owner/repo` 或 `https://github.com/owner/repo[.git]`。
({String? slug, String? error}) normalizeDevRepoSlug(String raw) {
  if (raw.contains('\n') || raw.contains('\r')) {
    return (slug: null, error: '私有仓库地址不能包含换行');
  }
  var s = raw.trim();
  if (s.isEmpty) {
    return (slug: null, error: '请填写私有仓库地址（格式：owner/repo）');
  }
  for (final prefix in ['https://github.com/', 'http://github.com/']) {
    if (s.toLowerCase().startsWith(prefix)) {
      s = s.substring(prefix.length);
      break;
    }
  }
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  if (s.endsWith('.git')) {
    s = s.substring(0, s.length - 4);
  }
  final parts = s.split('/');
  if (parts.length != 2 ||
      !_repoSlugPattern.hasMatch(s) ||
      parts[0] == '.' ||
      parts[0] == '..' ||
      parts[1] == '.' ||
      parts[1] == '..') {
    return (slug: null, error: '仓库地址格式有误，请使用 owner/repo（例如 myorg/tap-code）');
  }
  return (slug: canonicalPublicReleaseRepo(s), error: null);
}

/// 計算開啟區域網訪問後，可在手機或其他區域網裝置瀏覽器打開的完整 HTTP 網址清單。
/// 僅針對 IPv4 監聽位址（如 `0.0.0.0:3001` 或特定 IPv4）計算；`[::]:3001` 等 IPv6 配置保留空清單由呼叫端提示 IPv6 狀態。
List<String> localLanBrowserUrls(String listenAddress, List<String> lanAddresses) {
  final parsed = tryParseLocalListen(listenAddress);
  if (parsed == null || !parsed.isLanEnabled) return const [];
  return [
    for (final endpoint in buildReachableLanEndpoints(listenAddress: listenAddress, lanAddresses: lanAddresses))
      endpoint.url,
  ];
}

/// 判斷 IPv4 字串是否屬於 Tailscale／CGNAT 網段（`100.64.0.0/10`）。
bool isTailscaleIpv4(String raw) {
  final trimmed = raw.trim();
  if (!RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(trimmed)) return false;
  try {
    final bytes = Uri.parseIPv4Address(trimmed);
    return bytes[0] == 100 && bytes[1] >= 64 && bytes[1] <= 127;
  } on FormatException {
    return false;
  }
}

/// 可供其他裝置掃碼或瀏覽器直接連線的非迴環端點。
typedef ReachableLanEndpoint = ({String ip, int port, String url, bool isTailscale, String pillLabel});

/// 依後端／本機服務回報的 [listenAddress] 與本機網卡 [lanAddresses]，整理出可連線的區域網與 Tailscale 端點清單。
/// 非 Tailscale 的區域網位址排在前面，Tailscale（`100.64.0.0/10`）排在後面，各自維持原有順序。
List<ReachableLanEndpoint> buildReachableLanEndpoints({
  required String listenAddress,
  required List<String> lanAddresses,
}) {
  final trimmed = listenAddress.trim();
  if (trimmed.isEmpty) return const [];

  final parsed4 = tryParseLocalListen(trimmed);
  if (parsed4 != null) {
    if (!parsed4.isLanEnabled) return const [];
    if (!parsed4.isWildcard) {
      final ts = isTailscaleIpv4(parsed4.host);
      return [
        (
          ip: parsed4.host,
          port: parsed4.port,
          url: 'http://${parsed4.host}:${parsed4.port}',
          isTailscale: ts,
          pillLabel: ts ? 'Tailscale ${parsed4.host}' : '局域网 ${parsed4.host}',
        ),
      ];
    }
    return _collectWildcardEndpoints(port: parsed4.port, lanAddresses: lanAddresses);
  }

  // Linux 雙棧常見 `[::]:3001` 萬用監聽：同樣可經本機 IPv4 網卡訪問。
  if (_classifyRawListen(trimmed) == _RawListenKind.wildcard) {
    final port = _extractRawPortAllowZero(trimmed);
    if (port != null && port > 0) {
      return _collectWildcardEndpoints(port: port, lanAddresses: lanAddresses);
    }
  }
  return const [];
}

List<ReachableLanEndpoint> _collectWildcardEndpoints({required int port, required List<String> lanAddresses}) {
  final lanList = <ReachableLanEndpoint>[];
  final tailscaleList = <ReachableLanEndpoint>[];
  final seen = <String>{};
  for (final candidate in lanAddresses) {
    final raw = candidate.trim();
    if (!RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(raw)) continue;
    final List<int> bytes;
    try {
      bytes = Uri.parseIPv4Address(raw);
    } on FormatException {
      continue;
    }
    if (bytes[0] == 127 || bytes[0] == 0 || bytes[0] >= 224) continue;
    final ip = '${bytes[0]}.${bytes[1]}.${bytes[2]}.${bytes[3]}';
    if (!seen.add(ip)) continue;
    final ts = bytes[0] == 100 && bytes[1] >= 64 && bytes[1] <= 127;
    final item = (
      ip: ip,
      port: port,
      url: 'http://$ip:$port',
      isTailscale: ts,
      pillLabel: ts ? 'Tailscale $ip' : '局域网 $ip',
    );
    if (ts) {
      tailscaleList.add(item);
    } else {
      lanList.add(item);
    }
  }
  return [...lanList, ...tailscaleList];
}

/// 產生配對二維碼時的目標網址決策：
/// - 當用戶端目前以迴環地址（`127.0.0.1`、`localhost`、`::1`）連線時：
///   - 若伺服器僅監聽迴環地址（或未知）：回傳 `onlyLoopback: true`，不產生無效的 `127.0.0.1` 二維碼；
///   - 若伺服器已監聽 `0.0.0.0` 或特定區域網／Tailscale IP：回傳可達端點清單，預設選第一個可達 URL；
/// - 當用戶端本身已透過非迴環地址連線時：預設採用該連線網址，若同時偵測到多張網卡（如區域網 + Tailscale）亦一併提供切換。
({bool onlyLoopback, List<ReachableLanEndpoint> endpoints, String? directBaseUrl}) resolvePairingQrTargets({
  required String clientServerAddress,
  String? listenAddress,
  List<String> lanAddresses = const [],
}) {
  final rawClient = clientServerAddress.trim();
  if (rawClient.isEmpty) {
    return (onlyLoopback: false, endpoints: const [], directBaseUrl: null);
  }
  final listen = (listenAddress ?? '').trim();
  if (!isLoopbackHost(rawClient)) {
    String normalized = rawClient;
    try {
      normalized = normalizeAddress(rawClient);
    } on FormatException {
      // 保留原始非空字串。
    }
    if (normalized.startsWith('http://') && listen.isNotEmpty) {
      final detected = buildReachableLanEndpoints(listenAddress: listen, lanAddresses: lanAddresses);
      if (detected.length > 1) {
        final ordered = [
          for (final ep in detected)
            if (ep.url == normalized) ep,
          for (final ep in detected)
            if (ep.url != normalized) ep,
        ];
        return (onlyLoopback: false, endpoints: ordered, directBaseUrl: ordered.first.url);
      }
    }
    return (onlyLoopback: false, endpoints: const [], directBaseUrl: normalized);
  }

  if (listen.isEmpty) {
    String normalized = rawClient;
    try {
      normalized = normalizeAddress(rawClient);
    } on FormatException {
      // 保留原始非空字串。
    }
    return (onlyLoopback: false, endpoints: const [], directBaseUrl: normalized);
  }
  if (!isLocalLanAccessEnabled(listen, running: true)) {
    return (onlyLoopback: true, endpoints: const [], directBaseUrl: null);
  }
  final endpoints = buildReachableLanEndpoints(listenAddress: listen, lanAddresses: lanAddresses);
  return (onlyLoopback: false, endpoints: endpoints, directBaseUrl: endpoints.firstOrNull?.url);
}
