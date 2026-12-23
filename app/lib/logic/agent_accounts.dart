// 本機 CLI 官方登入帳號的資料模型、純邏輯檢核與 HTTP 接口封裝。
// 對應後端 server/src/accounts/http.rs、server/src/accounts/mod.rs 與 account-switches 接口。
// 嚴格遵守保密原則：前端僅處理帳號名稱、狀態與非敏感槽位摘要，絕不請求、保存或顯示任何令牌或登入檔原文。
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../api/api.dart';
import '../api/models.dart' show Json;

const accountNameLimit = 60;

/// Antigravity 多帳號管理的醒目風險說明（僅用於 Antigravity，不顯示於 Claude Code、Codex）。
const antigravityAccountRiskNotice =
    'Tap-Code 为每个账号分配独立配置目录，不再读取或保管登录令牌；每次仅使用一个活动账号，不自动轮换。根据 12 月 1 日更新的服务条款，若判定违规通常仅停用 Antigravity 访问且可申诉，请自行判断是否启用。';

/// 只有 Antigravity（`agy`）的帳號收錄與切換需要顯示風險提示並於首次操作前確認。
bool requiresAccountRiskNotice(String cliId) => cliId == 'agy';

/// 判斷 `PUT /agents/{id}/accounts/risk-ack` 失敗是否屬於「舊後端尚未實作此端點」：
/// - 僅在已取得帳號清單（[state] 非 null）且回應不含 `riskAcknowledged` 欄位（確認為舊後端）時才允許降級；
/// - 舊後端在 `PUT /agents/{id}/accounts/risk-ack` 會命中舊路由 `/accounts/{account}`（僅支援 PATCH/DELETE）而回 405，
///   或未註冊任何帳號子路由時回純文字 404（`error.body` 非結構化 JSON Map）；
/// - 新後端（清單含 `riskAcknowledged`）、尚未讀到清單、或回傳結構化 JSON 錯誤物件的 404 一律視為錯誤、不放行。
bool isLegacyRiskAckUnsupported(Object error, AgentAccountsState? state) {
  if (state == null || state.hasServerRiskAck) return false;
  if (error is! ApiError) return false;
  if (error.status == 405) return true;
  if (error.status == 404) return error.body is! Map;
  return false;
}

T? _as<T>(Object? value) => value is T ? value : null;

int _intOf(Object? value) => value is num ? value.toInt() : 0;

/// 供前端啟動終端進行官方登入的命令參數與環境變數（對應後端 `LoginLaunchView`）。
class AgentAccountLoginLaunch {
  const AgentAccountLoginLaunch({required this.args, this.env = const {}, this.profileDir});

  factory AgentAccountLoginLaunch.fromJson(Map<String, dynamic> json) {
    final envRaw = json['env'];
    final env = <String, String>{};
    if (envRaw is Map) {
      for (final entry in envRaw.entries) {
        if (entry.key is String && entry.value is String) {
          env[entry.key as String] = entry.value as String;
        }
      }
    }
    return AgentAccountLoginLaunch(
      args: [
        for (final item in _as<List>(json['args']) ?? const [])
          if (item is String) item,
      ],
      env: env,
      profileDir: _as<String>(json['profileDir']),
    );
  }

  final List<String> args;
  final Map<String, String> env;
  final String? profileDir;
}

/// `POST /api/v1/agents/{id}/accounts` 與 `POST /api/v1/agents/{id}/accounts/{account}/login` 回應內容。
class AgentAccountCreateResult {
  const AgentAccountCreateResult({required this.account, required this.login});

  factory AgentAccountCreateResult.fromJson(Map<String, dynamic> json) => AgentAccountCreateResult(
    account: AgentAccount.fromJson((json['account'] as Map).cast<String, dynamic>()),
    login: AgentAccountLoginLaunch.fromJson((json['login'] as Map).cast<String, dynamic>()),
  );

  final AgentAccount account;
  final AgentAccountLoginLaunch login;
}

/// 給前端顯示的單一帳號摘要（對應後端 `AccountView`）。
class AgentAccount {
  const AgentAccount({
    required this.id,
    required this.cli,
    required this.name,
    required this.status,
    required this.active,
    this.formatVersion = 1,
    this.storageMode = 'legacy',
    this.needsRelogin = false,
    this.needsConfirm = false,
    this.reloginNotice,
    this.loginArgs,
    this.loginEnv,
    this.createdAt = 0,
    this.lastSeenAt = 0,
    this.updatedAt = 0,
  });

  factory AgentAccount.fromJson(Map<String, dynamic> json) {
    final rawArgs = _as<List>(json['loginArgs']);
    final rawEnv = json['loginEnv'];
    Map<String, String>? env;
    if (rawEnv is Map) {
      env = {
        for (final entry in rawEnv.entries)
          if (entry.key is String && entry.value is String) entry.key as String: entry.value as String,
      };
    }
    return AgentAccount(
      id: _as<String>(json['id']) ?? '',
      cli: _as<String>(json['cli']) ?? '',
      name: _as<String>(json['name']) ?? '',
      status: _as<String>(json['status']) ?? 'parked',
      active: json['active'] == true,
      formatVersion: _intOf(json['formatVersion']),
      storageMode: _as<String>(json['storageMode']) ?? 'legacy',
      needsRelogin: json['needsRelogin'] == true,
      needsConfirm: json['needsConfirm'] == true,
      reloginNotice: _as<String>(json['reloginNotice']),
      loginArgs: rawArgs == null
          ? null
          : [
              for (final item in rawArgs)
                if (item is String) item,
            ],
      loginEnv: env,
      createdAt: _intOf(json['createdAt']),
      lastSeenAt: _intOf(json['lastSeenAt']),
      updatedAt: _intOf(json['updatedAt']),
    );
  }

  final String id;
  final String cli;
  final String name;

  /// `active` | `parked` | `leasing` | `logged_out` | `needs_login` | `needs_relogin` | `needs_confirm`
  final String status;
  final bool active;
  final int formatVersion;

  /// `default` | `profile` | `legacy`
  final String storageMode;
  final bool needsRelogin;
  final bool needsConfirm;
  final String? reloginNotice;
  final List<String>? loginArgs;
  final Map<String, String>? loginEnv;
  final int createdAt;
  final int lastSeenAt;
  final int updatedAt;

  /// 是否已登入停放，可供切換使用。
  bool get isParked => !active && status == 'parked';

  /// 是否正處於切換租出中（舊版相容）。
  bool get isLeasing => status == 'leasing';

  /// 是否已外部登出。
  bool get isLoggedOut => status == 'logged_out';

  /// 是否為剛建立、尚未完成官方登入的獨立設定檔帳號。
  bool get isNeedsLogin => status == 'needs_login';

  /// 是否為自舊版遷移、需要透過官方登入重新驗證的帳號。
  bool get isNeedsRelogin => needsRelogin || status == 'needs_relogin';

  /// 是否為升級前有未完成舊版切換記錄、待確認的預設帳號。
  bool get isNeedsConfirm => needsConfirm || status == 'needs_confirm';

  /// 是否為預設原生目錄（`~/.gemini`）帳號。
  bool get isDefaultProfile => storageMode == 'default';

  /// 是否可在帳號卡片提供「前往登录」／「重新登录」入口。
  bool get canLaunchLogin => isNeedsLogin || isNeedsRelogin || isLoggedOut;

  /// 目前使用中、待確認與正在切換租出中的帳號不可刪除。
  bool get removable => !active && status != 'active' && !isLeasing && !isNeedsConfirm;
}

/// 原生登入槽目前觀測到的非敏感狀態摘要（對應後端 `SlotStatusView`）。
class AgentAccountSlotStatus {
  const AgentAccountSlotStatus({
    this.loggedIn = false,
    this.captured = false,
    this.needsCapture = false,
    this.identityKnown = false,
    this.identityStatus = 'empty',
    this.backend = '',
    this.error,
  });

  factory AgentAccountSlotStatus.fromJson(Map<String, dynamic> json) {
    final identityStatus = _as<String>(json['identityStatus']) ?? 'empty';
    final inferredKnown =
        identityStatus != 'empty' && identityStatus != 'error' && identityStatus != 'unknown_identity';
    return AgentAccountSlotStatus(
      loggedIn: json['loggedIn'] == true,
      captured: json['captured'] == true,
      needsCapture: json['needsCapture'] == true,
      identityKnown: json.containsKey('identityKnown') ? json['identityKnown'] == true : inferredKnown,
      identityStatus: identityStatus,
      backend: _as<String>(json['backend']) ?? '',
      error: _as<String>(json['error']),
    );
  }

  final bool loggedIn;
  final bool captured;
  final bool needsCapture;
  final bool identityKnown;

  /// `matched` | `unregistered` | `mismatch` | `unknown_identity` | `empty` | `error`
  final String identityStatus;
  final String backend;
  final String? error;

  /// 本機登入檔損壞或格式無法解析（僅此時允許 `replace` 與 `discard`）。
  bool get isCorrupted => identityStatus == 'error';
}

/// `GET /api/v1/agents/{id}/accounts` 回應內容（對應後端 `AccountsList`）。
class AgentAccountsState {
  const AgentAccountsState({
    required this.cli,
    this.supported = true,
    this.mode = 'legacy_slot',
    this.activeAccountId,
    this.generation = 0,
    this.locked = false,
    this.lockReason,
    this.riskAcknowledged = false,
    this.hasServerRiskAck = false,
    this.hasLegacyFiles = false,
    this.migrationNotice,
    this.slot = const AgentAccountSlotStatus(),
    this.accounts = const [],
  });

  factory AgentAccountsState.fromJson(Map<String, dynamic> json) {
    final slotRaw = json['slot'];
    return AgentAccountsState(
      cli: _as<String>(json['cli']) ?? '',
      supported: json['supported'] != false,
      mode: _as<String>(json['mode']) ?? 'legacy_slot',
      activeAccountId: _as<String>(json['activeAccountId']),
      generation: _intOf(json['generation']),
      locked: json['locked'] == true,
      lockReason: _as<String>(json['lockReason']),
      riskAcknowledged: json['riskAcknowledged'] == true,
      hasServerRiskAck: json.containsKey('riskAcknowledged'),
      hasLegacyFiles: json['hasLegacyFiles'] == true,
      migrationNotice: _as<String>(json['migrationNotice']),
      slot: slotRaw is Map
          ? AgentAccountSlotStatus.fromJson(slotRaw.cast<String, dynamic>())
          : const AgentAccountSlotStatus(),
      accounts: [
        for (final item in _as<List>(json['accounts']) ?? const [])
          if (item is Map) AgentAccount.fromJson(item.cast<String, dynamic>()),
      ],
    );
  }

  final String cli;
  final bool supported;

  /// `profile_dir`（每帳號獨立設定檔目錄）| `legacy_slot`（舊版登入槽）
  final String mode;
  final String? activeAccountId;
  final int generation;
  final bool locked;
  final String? lockReason;

  /// 使用者是否已在伺服器設定中確認該 CLI 的帳號功能風險提示（跨裝置持久保存）。
  final bool riskAcknowledged;

  /// 後端回應是否包含 `riskAcknowledged` 欄位（用於區分新舊後端）。
  final bool hasServerRiskAck;

  /// 是否仍殘留舊版 `login.pack`、備份或未完成舊切換記錄。
  final bool hasLegacyFiles;

  /// 舊版遷移或清理提醒文字。
  final String? migrationNotice;

  final AgentAccountSlotStatus slot;
  final List<AgentAccount> accounts;

  bool get isProfileMode => mode == 'profile_dir';

  AgentAccountsState copyWith({bool? riskAcknowledged, bool? hasServerRiskAck}) => AgentAccountsState(
    cli: cli,
    supported: supported,
    mode: mode,
    activeAccountId: activeAccountId,
    generation: generation,
    locked: locked,
    lockReason: lockReason,
    riskAcknowledged: riskAcknowledged ?? this.riskAcknowledged,
    hasServerRiskAck: hasServerRiskAck ?? this.hasServerRiskAck,
    hasLegacyFiles: hasLegacyFiles,
    migrationNotice: migrationNotice,
    slot: slot,
    accounts: accounts,
  );

  /// 後端處於進行中交易鎖（非人工確認）。
  bool get isInFlightLock => locked && lockReason == '存在未完成的账号切换交易';

  /// 需要人工確認解除鎖定（`stage == needs_manual`）。
  bool get needsManual => locked && !isInFlightLock;

  /// 目前保管庫中可作為切換或 `replace` 目標的停放帳號。
  List<AgentAccount> get parkedAccounts => [
    for (final item in accounts)
      if (item.isParked) item,
  ];
}

/// `POST /api/v1/agents/{id}/accounts/capture` 回應內容。
class AgentAccountCaptureResult {
  const AgentAccountCaptureResult({
    required this.account,
    required this.activeAccountId,
    required this.generation,
    required this.created,
  });

  factory AgentAccountCaptureResult.fromJson(Map<String, dynamic> json) => AgentAccountCaptureResult(
    account: AgentAccount.fromJson((json['account'] as Map).cast<String, dynamic>()),
    activeAccountId: _as<String>(json['activeAccountId']) ?? '',
    generation: _intOf(json['generation']),
    created: json['created'] == true,
  );

  final AgentAccount account;
  final String activeAccountId;
  final int generation;
  final bool created;
}

/// 舊版同步 `POST /api/v1/agents/{id}/accounts/{account}/switch` 回應內容（相容未帶 `agentAccountSwitches` 的後端）。
class AgentAccountSwitchResult {
  const AgentAccountSwitchResult({
    required this.activeAccountId,
    this.capturedAccountId,
    required this.generation,
    required this.accounts,
  });

  factory AgentAccountSwitchResult.fromJson(Map<String, dynamic> json) => AgentAccountSwitchResult(
    activeAccountId: _as<String>(json['activeAccountId']) ?? '',
    capturedAccountId: _as<String>(json['capturedAccountId']),
    generation: _intOf(json['generation']),
    accounts: [
      for (final item in _as<List>(json['accounts']) ?? const [])
        if (item is Map) AgentAccount.fromJson(item.cast<String, dynamic>()),
    ],
  );

  final String activeAccountId;
  final String? capturedAccountId;
  final int generation;
  final List<AgentAccount> accounts;
}

/// `POST /api/v1/agents/{id}/accounts/resolve` 可選解除動作（對齊後端 `ManualResolution`）。
enum ManualResolveAction { bind, capture, empty, replace, discard }

/// 記錄「剛透過新增帳號開了終端登入」的記憶體標記（僅存記憶體、不寫持久儲存），
/// 供使用者完成終端登入返回帳號頁時提示收錄新登入或標出既有帳號。
final Set<String> _pendingTerminalAdds = <String>{};

String _pendingAddKey(String? server, String cliId) => '${server ?? 'local'}::$cliId';

void markPendingTerminalAccountAdd(String? server, String cliId) {
  _pendingTerminalAdds.add(_pendingAddKey(server, cliId));
}

bool hasPendingTerminalAccountAdd(String? server, String cliId) =>
    _pendingTerminalAdds.contains(_pendingAddKey(server, cliId));

void clearPendingTerminalAccountAdd(String? server, String cliId) {
  _pendingTerminalAdds.remove(_pendingAddKey(server, cliId));
}

@visibleForTesting
void clearAllPendingTerminalAccountAdds() => _pendingTerminalAdds.clear();

String _shellQuote(String value) => "'${value.replaceAll("'", "'\\''")}'";

final RegExp _validEnvName = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

/// 供舊版相容確認面板展示的 CLI 登入命令（獨立設定檔目錄模式改由後端回傳 `login.args` 與 `login.env`）。
String accountLoginCommandText(String cliId) => switch (cliId) {
  'agy' => 'agy acp --login',
  _ => '$cliId login',
};

/// 依後端回傳的 `login.args` 與 `login.env` 組合安全引號跳脫後的 shell 啟動參數（`['-c', ...]`）。
/// 有環境變數時使用 `env K='V' ... <bin> <args...>`，避免變數漏傳或命令注入。
List<String> accountLoginShellArgsFromLaunch(String cliId, AgentAccountLoginLaunch launch, {String? executable}) {
  final exe = executable?.trim() ?? '';
  final bin = exe.isNotEmpty && exe != cliId ? _shellQuote(exe) : _shellQuote(cliId);
  final envEntries = launch.env.entries.where((e) => _validEnvName.hasMatch(e.key)).toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  final parts = <String>[
    if (envEntries.isNotEmpty) ...['env', for (final entry in envEntries) '${entry.key}=${_shellQuote(entry.value)}'],
    bin,
    for (final arg in launch.args) _shellQuote(arg),
  ];
  return ['-c', parts.join(' ')];
}

/// 組合開終端會話（`agent: 'shell'`）時帶入的啟動參數（相容未提供 `login.args` 的舊後端）。
List<String> accountLoginShellArgs(String cliId, {String? executable}) {
  final exe = executable?.trim() ?? '';
  final bin = exe.isNotEmpty && exe != cliId ? _shellQuote(exe) : cliId;
  final command = switch (cliId) {
    'agy' => '$bin acp --login',
    _ => '$bin login',
  };
  return ['-c', command];
}

/// 清洗後端回傳的 `needs_manual` 鎖定原因，去除與標題「账号切换需要人工确认」重複的前綴，
/// 並移除已在設定頁時多餘的「请通过设置页…解除锁定」提示，改為簡明的書面說明（不改後端）。
String formatManualLockReason(String? raw) {
  var text = raw?.trim() ?? '';
  if (text.isEmpty) return '上次账号切换未完成，请选择下方的处理方式。';

  // 移除括號內或句尾的「请通过设置页…解除锁定」與 API 路徑提示。
  text = text.replaceAll(RegExp(r'[（(][^）)]*(?:请通过设置页|/accounts/resolve)[^）)]*[）)]'), '');
  text = text.replaceAll(RegExp(r'[，,；;。]?\s*请通过设置页.*?(?:解除锁定|resolve)[。.]?'), '');

  // 移除開頭與卡片標題重複的「[cli ]账号切换需要人工确认（…）：」。
  text = text.replaceFirst(RegExp(r'^(?:[A-Za-z0-9_.-]+\s+)?账号切换需要人工确认(?:\s*[（(][^）)]*[）)])?\s*[：:，,。]?\s*'), '');

  // 移除句中重複的「，账号切换需要人工确认」與尾端「，请人工确认」「，需要人工确认」。
  text = text.replaceAll(RegExp(r'[，,]\s*账号切换需要人工确认(?:\s*[（(][^）)]*[）)])?'), '');
  text = text.replaceFirst(RegExp(r'[，,]\s*(?:请人工确认|需要人工确认)\s*[。.]?$'), '');

  text = text.trim();
  text = text.replaceFirst(RegExp(r'^[：:，,；;。.\s]+'), '');
  text = text.replaceFirst(RegExp(r'[：:，,；;\s]+$'), '');

  if (text.isEmpty) return '上次账号切换未完成，请选择下方的处理方式。';
  if (text.contains('处理方式')) {
    return text.endsWith('。') ? text : '$text。';
  }
  final sep = text.endsWith('。') ? '' : '。';
  return '$text$sep请选择下方的处理方式。';
}

/// 檢核帳號名稱（1–60 字、不含換行或空字元）；合規時回傳 null。
String? validateAccountName(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.runes.length > accountNameLimit || trimmed.contains(RegExp(r'[\n\r\x00]'))) {
    return '请输入 1–$accountNameLimit 字的账号名称，不能包含换行';
  }
  return null;
}

/// 為首次收錄產生不重複的中性預設名稱（須經使用者確認，取消不收錄）。
String suggestAccountName(List<AgentAccount> existing) {
  final used = {for (final item in existing) item.name.trim()};
  for (var index = 1; index <= existing.length + 20; index++) {
    final candidate = '账号 $index';
    if (!used.contains(candidate)) return candidate;
  }
  return '账号 ${existing.length + 1}';
}

/// 單一帳號狀態的簡體中文標籤。
String accountStatusLabel(AgentAccount account) {
  if (account.isNeedsConfirm) return '待确认';
  if (account.isNeedsRelogin) return '需重新登录';
  if (account.isNeedsLogin) return '待登录';
  if (account.active) return '当前使用';
  return switch (account.status) {
    'active' => '当前使用',
    'parked' => '已保存',
    'leasing' => '切换中',
    'logged_out' => '已登出',
    _ => '未知状态',
  };
}

/// 原生登入槽狀態的一行書面摘要。
String slotStatusSummary(AgentAccountSlotStatus slot) => switch (slot.identityStatus) {
  'matched' => '本机登录已收录',
  'unregistered' => '检测到未收录的本机登录',
  'mismatch' => '本机登录与当前记录的账号不一致',
  'unknown_identity' => '本机登录身份未识别',
  'error' => '本机登录文件异常',
  _ => '本机尚未登录',
};

/// 依後端規則決定 `needs_manual` 鎖定下顯示哪些解除選項：
/// - 僅在登入檔損壞（`slot.isCorrupted`）時提供 `replace`（須有停放帳號）與 `discard`；
/// - 登入檔有效時提供 `bind`（須有既有帳號且本機身分已識別）與 `capture`；
/// - 本機未登入時提供 `empty`。
List<ManualResolveAction> availableManualActions(AgentAccountsState state) {
  if (!state.needsManual) return const [];
  if (state.slot.isCorrupted) {
    return [if (state.parkedAccounts.isNotEmpty) ManualResolveAction.replace, ManualResolveAction.discard];
  }
  if (state.slot.loggedIn) {
    return [
      if (state.accounts.isNotEmpty && state.slot.identityKnown) ManualResolveAction.bind,
      ManualResolveAction.capture,
    ];
  }
  return const [ManualResolveAction.empty];
}

/// 格式化帳號的本機時間（`MM-DD HH:mm`，跨年加年份；時間無效時回空字串）。
String formatAccountTime(int ms, {DateTime? now}) {
  if (ms <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toLocal();
  final ref = now ?? DateTime.now();
  String two(int n) => n < 10 ? '0$n' : '$n';
  final md = '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  return dt.year == ref.year ? md : '${dt.year}-$md';
}

/// 本機 CLI 官方帳號的 HTTP 接口封裝。
class AgentAccountsApi {
  const AgentAccountsApi(this.api, this.agent);

  final Api api;
  final String agent;

  String get _base => '/agents/${Uri.encodeComponent(agent)}/accounts';
  String _account(String id) => '$_base/${Uri.encodeComponent(id)}';

  Future<AgentAccountsState> list() async => AgentAccountsState.fromJson(await api.get<Json>(_base));

  /// 將該 CLI 的帳號風險確認寫入伺服器設定（SQLite `settings` 表）。
  Future<bool> acknowledgeRisk() async {
    final json = await api.put<Json>('$_base/risk-ack', const <String, Object?>{});
    return json['riskAcknowledged'] != false;
  }

  Future<AgentAccountCaptureResult> capture(String name) async =>
      AgentAccountCaptureResult.fromJson(await api.post<Json>('$_base/capture', {'name': name.trim()}));

  /// 建立獨立設定檔目錄帳號，回傳帳號與官方終端登入命令參數／環境變數。
  Future<AgentAccountCreateResult> create(String name) async =>
      AgentAccountCreateResult.fromJson(await api.post<Json>(_base, {'name': name.trim()}));

  /// 為既有帳號準備設定檔目錄並取得官方終端登入命令參數／環境變數（供待登入、需重新登入或已登出帳號使用）。
  Future<AgentAccountCreateResult> prepareLogin(String accountId) async => AgentAccountCreateResult.fromJson(
    await api.post<Json>('${_account(accountId)}/login', const <String, Object?>{}),
  );

  /// 清理該 CLI 殘留的舊版 `login.pack`、備份與未完成切換記錄。
  Future<AgentAccountsState> cleanupLegacy() async =>
      AgentAccountsState.fromJson(await api.post<Json>('$_base/cleanup-legacy', const <String, Object?>{}));

  Future<AgentAccountSwitchResult> switchTo(String accountId, {String? captureName}) async {
    final trimmed = captureName?.trim();
    final body = trimmed != null && trimmed.isNotEmpty ? {'captureName': trimmed} : const <String, Object?>{};
    return AgentAccountSwitchResult.fromJson(await api.post<Json>('${_account(accountId)}/switch', body));
  }

  Future<AgentAccount> rename(String accountId, String name) async {
    final json = await api.patch<Json>(_account(accountId), {'name': name.trim()});
    return AgentAccount.fromJson((json['account'] as Map).cast<String, dynamic>());
  }

  Future<void> remove(String accountId) async {
    await api.delete<Json>(_account(accountId));
  }

  Future<AgentAccountsState> resolveBind(String accountId) async =>
      AgentAccountsState.fromJson(await api.post<Json>('$_base/resolve', {'action': 'bind', 'accountId': accountId}));

  Future<AgentAccountsState> resolveCapture(String name) async =>
      AgentAccountsState.fromJson(await api.post<Json>('$_base/resolve', {'action': 'capture', 'name': name.trim()}));

  Future<AgentAccountsState> resolveEmpty() async =>
      AgentAccountsState.fromJson(await api.post<Json>('$_base/resolve', {'action': 'empty'}));

  Future<AgentAccountsState> resolveReplace(String accountId) async {
    final json = await api.post<Json>('$_base/resolve', {'action': 'replace', 'accountId': accountId});
    return AgentAccountsState.fromJson(json);
  }

  Future<AgentAccountsState> resolveDiscard() async =>
      AgentAccountsState.fromJson(await api.post<Json>('$_base/resolve', {'action': 'discard'}));
}
