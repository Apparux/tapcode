// 後端的資訊（`GET /info`，web/src/connection.ts 的 Info）：設定頁用到的部分（主機、名稱與圖示、版本、執行身份、
// 系統、CLI 清單、功能）。設定頁打開時讀一次，選了其他伺服器時讀那台的（經本機轉過去）。
import 'compat.dart' show CoreCompat;

T? _as<T>(Object? value) => value is T ? value : null;

/// 一個 CLI（`agents` 裡的一項）。
class AgentInfo {
  const AgentInfo({
    required this.id,
    required this.available,
    this.executable = '',
    this.name,
    this.kind,
    this.version,
    this.candidates = const [],
    this.custom = false,
    this.customPath,
    this.added,
    this.defaultProfile,
    this.launchError,
    this.noTui,
    this.taskTools,
    this.json = const {},
  });

  factory AgentInfo.fromJson(Map<String, dynamic> json) => AgentInfo(
    id: _as<String>(json['id']) ?? '',
    available: json['available'] == true,
    executable: _as<String>(json['executable']) ?? '',
    name: _as<String>(json['name']),
    kind: _as<String>(json['kind']),
    version: _as<String>(json['version']),
    candidates: [
      for (final item in _as<List>(json['candidates']) ?? const [])
        if (item is String) item,
    ],
    custom: json['custom'] != null,
    customPath: _as<String>(json['custom']),
    added: switch (json['added']) {
      final Map added => (
        name: _as<String>(added['name']) ?? '',
        command: _as<String>(added['command']) ?? '',
        interrupt: _as<String>(added['interrupt']) ?? 'control',
      ),
      _ => null,
    },
    defaultProfile: _as<String>(json['defaultProfile']),
    launchError: _as<String>(json['launchError']),
    noTui: _as<bool>(json['noTui']),
    taskTools: _as<bool>(json['taskTools']),
    json: json,
  );

  final String id;
  final bool available;
  final String executable;

  /// 加進來的 CLI 自己的名稱（接好的 CLI 照適配器的名稱）。
  final String? name;
  final String? kind;
  final String? version;

  /// 找到的程式（PATH 與常見的安裝位置）。
  final List<String> candidates;

  /// 手動指定了程序的路徑（[customPath] 不是 null）。
  final bool custom;

  /// 手動指定的路徑；沒有指定時由後端在 PATH 與常見安裝位置裡尋找。
  final String? customPath;

  /// 在設定 → Agent 加進來的才有：名稱、命令、中斷這一輪用的鍵（`escape`、`control`）。
  final ({String name, String command, String interrupt})? added;

  /// 預設的那一組配置。
  final String? defaultProfile;

  /// 存著的啟動設定解不開（credential.key 換過了）：這時開不了會話，要重新填寫保存。
  final String? launchError;

  /// 是否以非 TUI（非全螢幕）模式啟動；支援的 CLI 預設為 true，關閉後不做處理，不支援為 null。
  final bool? noTui;

  /// 是否打開 CLI 預設關掉的任務清單工具（Claude Code、Codex）；支援的 CLI 預設為 false，不支援為 null（舊的
  /// 執行內核沒有這一項時也是 null，設定頁不顯示開關）。
  final bool? taskTools;

  /// 後端給的原樣（幾組配置 `profiles` 照 logic/agent_profiles.dart 的 agentProfiles 讀）。
  final Map<String, dynamic> json;
}

class BackendInfo {
  const BackendInfo({
    this.backendId = '',
    this.host,
    this.name,
    this.icon,
    this.version,
    this.webCommit,
    this.webVersion,
    this.webMode,
    this.user,
    this.os,
    this.arch,
    this.agents = const [],
    this.capabilities = const {},
    this.bootedAt,
    this.protocolVersion,
    this.listenAddress,
    this.lanAddresses = const [],
    this.compat = const CoreCompat(),
  });

  factory BackendInfo.fromJson(Map<String, dynamic> json) {
    final user = json['user'];
    final system = json['system'];
    final web = json['web'];
    return BackendInfo(
      backendId: _as<String>(json['backendId']) ?? '',
      host: _as<String>(json['host']),
      name: _as<String>(json['name']),
      icon: _as<String>(json['icon']),
      version: _as<String>(json['version']),
      webCommit: web is Map ? _as<String>(web['commit']) : null,
      webVersion: web is Map ? _as<String>(web['version']) : _as<String>(json['webVersion']),
      webMode: _as<String>(json['webMode']) ?? (web is Map ? _as<String>(web['mode']) : null),
      user: user is Map ? (name: _as<String>(user['name']), root: user['root'] == true) : null,
      os: system is Map ? _as<String>(system['os']) : null,
      arch: system is Map ? _as<String>(system['arch']) : null,
      agents: [
        for (final item in _as<List>(json['agents']) ?? const [])
          if (item is Map) AgentInfo.fromJson(item.cast<String, dynamic>()),
      ],
      capabilities: (_as<Map>(json['capabilities']) ?? const {}).cast<String, dynamic>(),
      bootedAt: (json['bootedAt'] as num?)?.toInt(),
      protocolVersion: (json['protocolVersion'] as num?)?.toInt(),
      listenAddress: _as<String>(json['listenAddress']),
      lanAddresses: [
        for (final item in _as<List>(json['lanAddresses']) ?? const [])
          if (item is String && item.trim().isNotEmpty) item.trim(),
      ],
      compat: CoreCompat.fromJson(json['compat']),
    );
  }

  final String backendId;
  final String? host;

  /// 本機取的名稱與圖示（設定的「服务器」→「本机」那一頁改的）。
  final String? name;
  final String? icon;

  /// 部署腳本裝的發佈版本；開發模式沒有。
  final String? version;

  /// 前端的提交（沒有版本號的部署）。
  final String? webCommit;

  /// 正在提供的網頁端版本（若有）。
  final String? webVersion;

  /// 網頁端提供模式：`standalone`（Linux 獨立更新）、`hosted`（隨桌面客戶端附帶租約提供）或 `static`。
  final String? webMode;

  /// 後端以誰的身分執行。
  final ({String? name, bool root})? user;
  final String? os;
  final String? arch;
  final List<AgentInfo> agents;
  final Map<String, dynamic> capabilities;
  final int? bootedAt;
  final int? protocolVersion;
  final String? listenAddress;
  final List<String> lanAddresses;
  final CoreCompat compat;

  bool can(String capability) => capabilities[capability] == true;

  /// 後端是否允許由直連同源介面提交停止執行內核工作（舊後端缺欄位時為 false）。
  bool get canCoreServiceStop => can('coreServiceStop');

  /// 後端是否允許由直連同源介面提交卸載（保留資料）工作（舊後端缺欄位時為 false）。
  bool get canCoreServiceUninstall => can('coreServiceUninstall');

  /// 後端是否支援獨立的網頁用戶端更新接口（`/api/v1/system/web-update/*`）。
  bool get supportsStandaloneWebUpdate => can('standaloneWebUpdate') || webMode == 'standalone';

  /// 後端是否支援「全部更新」接口（`capabilities.updateAll == true`）。
  bool get updateAll => can('updateAll');

  /// 網頁端是否由正在執行的桌面客戶端透過本機租約動態掛載提供。
  bool get isHostedWeb => webMode == 'hosted';

  /// 後端是否支援核心池共享資料夾（`capabilities.kernelPool == true`）。
  bool get kernelPool => can('kernelPool');

  /// 後端是否支援主導端外連反向多路通道與遠端任務編排（`capabilities.kernelPoolReverse == true`）。
  bool get kernelPoolReverse => can('kernelPoolReverse');

  /// 後端是否支援記憶體保護設定接口（`capabilities.memoryGuard` 可為布林 `true` 或能力描述物件；舊後端缺此欄時為 false）。
  bool get hasMemoryGuard => capabilities['memoryGuard'] == true || capabilities['memoryGuard'] is Map;

  /// 若後端於 `/info` 直接附帶記憶體保護能力物件，提供檢視用。
  Map<String, dynamic>? get memoryGuardCapability =>
      capabilities['memoryGuard'] is Map ? (capabilities['memoryGuard'] as Map).cast<String, dynamic>() : null;

  /// 後端支援舊版官方登入帳號管理的 CLI 清單（`capabilities.agentAccounts`；舊後端沒有此欄時為空）。
  List<String> get agentAccounts => [
    for (final item in _as<List>(capabilities['agentAccounts']) ?? const [])
      if (item is String && item.isNotEmpty) item,
  ];

  /// 後端支援獨立設定檔目錄多帳號的 CLI 清單（`capabilities.agentAccountProfiles`；不讀寫令牌）。
  List<String> get agentAccountProfiles => [
    for (final item in _as<List>(capabilities['agentAccountProfiles']) ?? const [])
      if (item is String && item.isNotEmpty) item,
  ];

  /// 指定 CLI 是否支援獨立設定檔目錄多帳號模式。
  bool supportsAgentAccountProfiles(String cliId) => agentAccountProfiles.contains(cliId);

  /// 指定 CLI 是否支援本機帳號管理與切換（包含新版獨立設定檔目錄與舊版登入槽後端）。
  bool supportsAgentAccounts(String cliId) => agentAccountProfiles.contains(cliId) || agentAccounts.contains(cliId);

  /// 換掉 CLI 清單（設定 → Agent 存了配置、路徑，加了、移除了 CLI 之後）。
  BackendInfo withAgents(List<AgentInfo> agents) => BackendInfo(
    backendId: backendId,
    host: host,
    name: name,
    icon: icon,
    version: version,
    webCommit: webCommit,
    webVersion: webVersion,
    webMode: webMode,
    user: user,
    os: os,
    arch: arch,
    agents: agents,
    capabilities: capabilities,
    bootedAt: bootedAt,
    protocolVersion: protocolVersion,
    listenAddress: listenAddress,
    lanAddresses: lanAddresses,
    compat: compat,
  );

  /// 換掉名稱與圖示（「本机」那一頁存好之後）。
  BackendInfo withIdentity({required String? name, required String? icon}) => BackendInfo(
    backendId: backendId,
    host: host,
    name: name,
    icon: icon,
    version: version,
    webCommit: webCommit,
    webVersion: webVersion,
    webMode: webMode,
    user: user,
    os: os,
    arch: arch,
    agents: agents,
    capabilities: capabilities,
    bootedAt: bootedAt,
    protocolVersion: protocolVersion,
    listenAddress: listenAddress,
    lanAddresses: lanAddresses,
    compat: compat,
  );
}
