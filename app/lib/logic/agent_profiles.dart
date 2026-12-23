// 設定 → Agent 的幾組配置：模型、思考強度、審批模式能選什麼、怎麼寫成一行摘要，新会话頁挑哪一組。對應
// web/src/agentProfiles.ts 的 hasStartOptions、effortChoices、modeChoices、modelSuggestions、profileDefaults、
// profileParts、pickProfile，以及設定 → Agent 的「多组配置」用的 connectionFields、secretName、modelFields、agentSwitches、
// argsProvider、withProvider、switchOn、profileFacts，與 web/src/AgentNative.tsx 的 currentValue、shadowedBy。
// CLI 清單照後端 /info 的 agents（ServerSpace.agents 存的 JSON），配置是裡面的 `profiles` 與 `defaultProfile`。
import '../api/models.dart' show Json, Session;
import '../cli/index.dart';
import 'agent_kinds.dart' show resumes;
import 'transcript.dart' show effortLabels;

/// 一組配置的摘要（後端 agents.rs 的 ProfileSummary）：環境變數只有名稱。
class ProfileSummary {
  const ProfileSummary({
    required this.id,
    required this.name,
    this.env = const [],
    this.args = const [],
    this.model,
    this.effort,
    this.mode,
    this.endpoint,
    this.key,
    this.proxy,
    this.vars = const [],
    this.accountId,
  });

  factory ProfileSummary.fromJson(Json json) {
    List<String> texts(Object? value) => [
      if (value is List)
        for (final item in value)
          if (item is String) item,
    ];
    String? text(String key) => json[key] is String ? json[key] as String : null;
    return ProfileSummary(
      id: text('id') ?? '',
      name: text('name') ?? '',
      env: texts(json['env']),
      args: texts(json['args']),
      model: text('model'),
      effort: text('effort'),
      mode: text('mode'),
      endpoint: text('endpoint'),
      key: text('key'),
      proxy: text('proxy'),
      accountId: text('accountId'),
      vars: [
        if (json['vars'] is List)
          for (final item in json['vars'] as List)
            if (item is Map)
              (
                name: item['name'] is String ? item['name'] as String : '',
                value: item['value'] is String ? item['value'] as String : '',
                secret: item['secret'] == true,
              ),
      ],
    );
  }

  final String id;
  final String name;

  /// 環境變數的名稱。
  final List<String> env;
  final List<String> args;

  /// 新會話預設的模型、思考強度、審批模式；沒設的是 null。
  final String? model;
  final String? effort;
  final String? mode;

  /// 接到哪裡（`*_BASE_URL` 的主機）、哪把金鑰（只露最後四個字）、走哪個代理。
  final String? endpoint;
  final String? key;
  final String? proxy;

  /// 每個環境變數的值（金鑰只留最後四個字，網址裡的密碼遮起來）。
  final List<({String name, String value, bool secret})> vars;

  /// 綁定的本機帳號；沒有是沿用目前的登入。
  final String? accountId;
}

/// 這個 CLI 的配置有沒有模型、思考強度、審批模式可以設（接好的 CLI 才有，見 lib/cli/）。
bool hasStartOptions(String agent) => cliOf(agent) != null;

/// 網頁端的 `a || b`：空字串也算沒有。
String _or(String? value, String fallback) => value != null && value.isNotEmpty ? value : fallback;

/// 思考強度（Codex 是推理強度）能選的；空的是跟著 CLI 自己的。
List<Choice> effortChoices(String agent) => [
  for (final value in cliOf(agent)?.profile?.efforts ?? const <String>[])
    (value: value, label: _or(effortLabels[value], value)),
];

/// 審批模式（Codex 是權限）能選的；空的是跟著 CLI 自己的。
List<Choice> modeChoices(String agent) => cliOf(agent)?.profile?.modes() ?? const [];

/// 模型欄位的建議（Claude Code 的別名；Codex 照它自己的模型清單 `listed`）。
List<Choice> modelSuggestions(String agent, [List<Choice> listed = const []]) =>
    cliOf(agent)?.profile?.models(listed) ?? const [];

String _labelOf(List<Choice> choices, String value) =>
    choices.where((item) => item.value == value).firstOrNull?.label ?? value;

bool _set(String? value) => value != null && value.isNotEmpty;

/// 配置裡的預設值寫成文字：「Opus · Max · Plan mode」；沒設的不寫。
List<String> profileDefaults(String agent, ProfileSummary profile) => [
  if (_set(profile.model)) _labelOf(modelSuggestions(agent), profile.model!),
  if (_set(profile.effort)) _labelOf(effortChoices(agent), profile.effort!),
  if (_set(profile.mode)) _labelOf(modeChoices(agent), profile.mode!),
].where((part) => part.isNotEmpty).toList();

/// 一組配置的摘要：環境變數（只寫名稱）、啟動參數、預設的模型與強度、審批模式。
List<String> profileParts(String agent, ProfileSummary profile) {
  final env = profile.env;
  return [
    env.length > 2 ? '${env.length} 个环境变量' : env.join('、'),
    profile.args.join(' '),
    ...profileDefaults(agent, profile),
  ].where((part) => part.isNotEmpty).toList();
}

/// 那台 /info 裡這個 CLI 的幾組配置（終端沒有）。
List<ProfileSummary> agentProfiles(Json? agent) => [
  if (agent?['profiles'] is List)
    for (final item in agent!['profiles'] as List)
      if (item is Map) ProfileSummary.fromJson(item.cast<String, dynamic>()),
];

/// 這個 CLI 的某一組配置；沒給或找不到時是預設的那一組（`defaultProfile`），再沒有就是第一組。
ProfileSummary? pickProfile(Json? agent, [String? id]) {
  final list = agentProfiles(agent);
  final fallback = agent?['defaultProfile'];
  return list.where((item) => item.id == id).firstOrNull ??
      list.where((item) => item.id == fallback).firstOrNull ??
      list.firstOrNull;
}

/// 這個 CLI 的連線欄位：接好的 CLI 有地址、密鑰（見它的適配器），每個 CLI 都有代理。
List<ConnectionField> connectionFields(String agent) => [
  ...?cliOf(agent)?.profile?.connection,
  const ConnectionField(
    id: 'proxy',
    label: '代理',
    names: [(name: 'HTTPS_PROXY', label: 'HTTPS_PROXY')],
    placeholder: 'http://127.0.0.1:7890',
  ),
];

/// 看起來是密鑰的變數名稱（跟後端的 secret_name 一樣）：值預設遮起來。
bool secretName(String name) {
  final upper = name.toUpperCase();
  return upper == 'API_KEY' ||
      const ['_API_KEY', '_AUTH_TOKEN', '_TOKEN', '_SECRET', '_KEY', '_PASSWORD', '_PAT'].any(upper.endsWith);
}

/// 模型對應（接中轉站或其他供應商時用，例如 Claude Code 把 opus、sonnet… 對到供應商的模型名稱）。
List<ConnectionField> modelFields(String agent) => cliOf(agent)?.profile?.modelFields ?? const [];

/// CLI 的開關（環境變數寫 1 或 0；沒寫是沿用它自己的設定）。
List<AgentSwitch> agentSwitches(String agent) => cliOf(agent)?.profile?.switches ?? const [];

final _providerArg = RegExp(r'''^(?:-c|--config)(?:\s+|=)model_provider\s*=\s*["']?([^"'\s]+)["']?$''');
final _providerLine = RegExp(r'^(?:-c|--config)(?:\s+|=)model_provider\s*=');

/// 啟動參數（一行一組）裡選的 Codex 供應者（`-c model_provider="名稱"`）；沒選是 null。
String? argsProvider(String args) {
  for (final line in args.split('\n')) {
    final found = _providerArg.firstMatch(line.trim());
    if (found != null) return found.group(1);
  }
  return null;
}

/// 換掉啟動參數裡選的 Codex 供應者（null 是拿掉，沿用 config.toml 的）。
String withProvider(String args, String? provider) {
  final kept = args.split('\n').where((line) => !_providerLine.hasMatch(line.trim())).join('\n').trim();
  if (provider == null || provider.isEmpty) return kept;
  return [if (kept.isNotEmpty) kept, '-c model_provider="$provider"'].join('\n');
}

final _on = RegExp(r'^(1|true|yes|on)$', caseSensitive: false);

/// 環境變數的值算不算開著（1、true、yes、on）。
bool switchOn(String value) => _on.hasMatch(value.trim());

/// 配置卡片上寫的幾項（照順序）：這一組改了什麼——綁定的帳號（[account]，後端支援立即換帳號時才給）、接到哪裡、
/// 哪把金鑰、代理、模型對應、開關、新會話的預設、啟動參數，以及其他環境變數的值（金鑰只露尾碼）。沒寫的照 CLI 自己的
/// 設定，不列。
List<(String, String)> profileFacts(String agent, ProfileSummary profile, {String? account}) {
  final vars = profile.vars;
  final connection = {
    for (final field in connectionFields(agent))
      for (final item in field.names) item.name,
  };
  final used = <String>{};
  ({String name, String value, bool secret})? pick(String name) {
    final item = vars.where((entry) => entry.name == name).firstOrNull;
    if (item != null) used.add(name);
    return item;
  }

  final mapped = [
    for (final field in modelFields(agent))
      if (pick(field.names.first.name) case final item?) '${field.label} ${item.value}',
  ];
  final toggles = [
    for (final entry in agentSwitches(agent))
      if (pick(entry.name) case final item?) '${entry.label}${switchOn(item.value) ? '开' : '关'}',
  ];
  final others = [
    for (final item in vars)
      if (!used.contains(item.name) && !connection.contains(item.name)) item,
  ];
  return [
    ('账号', account ?? ''),
    ('地址', profile.endpoint ?? ''),
    ('密钥', profile.key ?? ''),
    ('代理', profile.proxy ?? ''),
    ('模型对应', mapped.join(' · ')),
    ('选项', toggles.join(' · ')),
    ('新会话', profileDefaults(agent, profile).join(' · ')),
    ('参数', profile.args.join(' ')),
    (
      '变量',
      others.length > 3
          ? '${others.length} 个：${others.map((item) => item.name).join('、')}'
          : others.map((item) => '${item.name}=${item.value}').join(' · '),
    ),
  ].where((fact) => fact.$2.isNotEmpty).toList();
}

/// CLI 自己的設定（`GET /agents/{id}/current`）整理過的某一項現在是什麼（配置的表單裡沒填的欄位寫「当前：…」）。
String? currentValue(Json? current, String id) {
  final items = current?['items'];
  if (items is! List) return null;
  for (final item in items) {
    if (item is Map && item['id'] == id) return item['value'] is String ? item['value'] as String : null;
  }
  return null;
}

/// CLI 自己的設定檔裡寫的環境變數（`current.env`，Claude Code 的 settings.json env）：名稱與值。
List<({String name, String value})> currentEnv(Json? current) => [
  if (current?['env'] is List)
    for (final item in current!['env'] as List)
      if (item is Map && item['name'] is String)
        (name: item['name'] as String, value: item['value'] is String ? item['value'] as String : ''),
];

/// 配置裡哪幾個變數會被 CLI 自己的設定蓋過（Claude Code 的 settings.json env：啟動時把那些寫進自己的環境變數），配置
/// 帶進去的同名變數不生效。
List<String> shadowedBy(Json? current, String agent, List<String> names) {
  if (cliOf(agent)?.shadowsEnv == null || current == null) return const [];
  final set = {for (final item in currentEnv(current)) item.name};
  return [
    for (final name in names)
      if (set.contains(name.trim())) name,
  ];
}

// ── 「使用此配置」：新會話預設用這一組，正在運行的會話可以一鍵切換（團隊成員也一起） ──

/// 可以一起切換到 [profile] 的會話：[agent] 正在運行、接得回原來對話的會話（照後端的 `reconnectable`：自訂 CLI、終端
/// 不算），不含附屬終端、藏起來的與已經用這一組的。
List<Session> profileSwitchTargets(List<Session> sessions, String agent, String profile) => [
  for (final session in sessions)
    if (session.agent == agent &&
        resumes(session.agent) &&
        session.status == 'running' &&
        (session.parent ?? '').isEmpty &&
        (session.hiddenAt ?? 0) == 0 &&
        session.profile != profile)
      session,
];

/// 一鍵切換（`POST /agents/{id}/profiles/{profile}/apply`）每個會話的結果：排定了（這一輪做完、安靜下來後
/// 由後端重新連接）、設定一樣不必重開、接不回對話而略過。
enum ProfileApplyResult { scheduled, same, skipped }

Map<String, ProfileApplyResult> profileApplyResults(Json body) => {
  for (final item in body['sessions'] as List? ?? const [])
    if (item is Map && item['id'] is String)
      item['id'] as String: switch (item['result']) {
        'scheduled' => ProfileApplyResult.scheduled,
        'same' => ProfileApplyResult.same,
        _ => ProfileApplyResult.skipped,
      },
};

// ── 綁定帳號與立即換帳號（對應後端 `accounts/` 與 `account-switches` 接口） ──

/// 那台後端能不能替 [agent] 立即換帳號（`capabilities.agentAccountSwitches` 列出的 CLI）。舊後端沒有這一項：綁定帳號、
/// 立即換帳號的介面全部不顯示，「使用此配置」照舊只改新會話的預設。
bool accountSwitchSupported(Map<String, dynamic> capabilities, String agent) =>
    capabilities['agentAccountSwitches'] is List && (capabilities['agentAccountSwitches'] as List).contains(agent);

/// 已收錄的一個帳號（`GET /agents/{id}/accounts` 的 `accounts`，後端 `accounts/mod.rs` 的 AccountView）：不含任何登入資料。
class AgentAccount {
  const AgentAccount({required this.id, required this.name, this.status = '', this.active = false});

  factory AgentAccount.fromJson(Json json) => AgentAccount(
    id: json['id'] is String ? json['id'] as String : '',
    name: json['name'] is String ? json['name'] as String : '',
    status: json['status'] is String ? json['status'] as String : '',
    active: json['active'] == true,
  );

  final String id;
  final String name;

  /// `active` | `parked` | `leasing` | `logged_out`。
  final String status;

  /// 本機現在登入的就是這一個。
  final bool active;
}

/// 帳號清單（`GET /agents/{id}/accounts` 的回應）。
List<AgentAccount> agentAccounts(Json body) => [
  if (body['accounts'] is List)
    for (final item in body['accounts'] as List)
      if (item is Map && item['id'] is String) AgentAccount.fromJson(item.cast<String, dynamic>()),
];

/// 換帳號之後，每個已連線的會話走到哪裡（`sessions[].status`）：已排定（等這一輪做完、沒有背景命令與未送出的字）、
/// 正在重新連接、已重新連接（以原對話接回）、失敗（附原因）、下次啟動時生效（休眠、已停止）。
enum AccountSessionStatus { scheduled, reconnecting, reconnected, failed, nextLaunch }

/// 換號之後看守本機登入（`watchStatus`）：看守中、發現登入被改過（正在核對）、需要人工確認、已收尾。
enum AccountWatchStatus { watching, driftDetected, needsManual, completed }

class AccountSwitchSession {
  const AccountSwitchSession({required this.oldId, this.newId, required this.status, this.reason});

  /// 換號前的會話；重新連接好之後是 [newId]。
  final String oldId;
  final String? newId;

  /// 認不得的狀態是 null（照「已排定」之外的未知狀態寫，不當成功）。
  final AccountSessionStatus? status;

  /// 失敗的原因。
  final String? reason;
}

/// 一次換帳號（`POST /agents/{id}/account-switches` 回的 202 與之後 `GET …/{operationId}` 的進度）。
class AccountSwitch {
  const AccountSwitch({
    required this.operationId,
    this.phase = '',
    this.slotStatus,
    this.activeAccountId,
    this.generation,
    this.watchStatus,
    this.externalAction,
    this.error,
    this.sessions = const [],
    this.polled = false,
  });

  /// [json] 沒寫 `operationId` 時用 [operationId]（查進度時網址上的那一個）；[polled] 未指定時，依是否含
  /// `sessions` 清單或 `watchStatus` 判斷是否已取得進度（`POST` 202 不含這兩欄）。
  factory AccountSwitch.fromJson(Json json, {String operationId = '', bool? polled}) {
    String? text(String key) => json[key] is String && (json[key] as String).isNotEmpty ? json[key] as String : null;
    final hasProgressPayload = json['sessions'] is List || json['watchStatus'] != null;
    return AccountSwitch(
      operationId: text('operationId') ?? operationId,
      phase: text('phase') ?? '',
      slotStatus: text('slotStatus'),
      activeAccountId: text('activeAccountId'),
      generation: json['generation'] is num ? (json['generation'] as num).toInt() : null,
      watchStatus: switch (json['watchStatus']) {
        'watching' => AccountWatchStatus.watching,
        'driftDetected' => AccountWatchStatus.driftDetected,
        'needsManual' => AccountWatchStatus.needsManual,
        'completed' => AccountWatchStatus.completed,
        _ => null,
      },
      externalAction: text('externalAction'),
      error: text('error'),
      polled: polled ?? hasProgressPayload,
      sessions: [
        if (json['sessions'] is List)
          for (final item in json['sessions'] as List)
            if (item is Map && item['oldId'] is String)
              AccountSwitchSession(
                oldId: item['oldId'] as String,
                newId: item['newId'] is String && (item['newId'] as String).isNotEmpty ? item['newId'] as String : null,
                status: switch (item['status']) {
                  'scheduled' => AccountSessionStatus.scheduled,
                  'reconnecting' => AccountSessionStatus.reconnecting,
                  'reconnected' => AccountSessionStatus.reconnected,
                  'failed' => AccountSessionStatus.failed,
                  'nextLaunch' => AccountSessionStatus.nextLaunch,
                  _ => null,
                },
                reason: item['reason'] is String && (item['reason'] as String).isNotEmpty
                    ? item['reason'] as String
                    : null,
              ),
      ],
    );
  }

  final String operationId;

  /// 操作走到哪裡：`switching`（交易進行中）、`committed`（已提交）、`failed`（未發布，原因在 [error]）。
  final String phase;

  /// 只有核對過、已提交的換號才是 `switched`（方案：「僅已核對提交才回 slotStatus=switched」）。
  final String? slotStatus;
  final String? activeAccountId;
  final int? generation;
  final AccountWatchStatus? watchStatus;

  /// 要你另外處理的事（例如 `restartExternal`：外部終端、編輯器裡已打開的 CLI 仍用原帳號）；沒有是 null。
  final String? externalAction;
  final String? error;
  final List<AccountSwitchSession> sessions;

  /// 是否已向 `GET …/account-switches/{operationId}` 查過至少一次進度（區分剛收到 POST 與已收到 GET）。
  final bool polled;

  /// 本機登入已換好（核對過、已提交）。
  bool get switched => slotStatus == 'switched';

  /// 沒換成（本機登入未變）：只有 phase/slotStatus 失敗且未提交為 `switched` 才算未切換；
  /// 已換號但配置未設為預設或個別排程有錯時，`switched` 為真且另列 `error`。
  bool get failed => !switched && (phase == 'failed' || slotStatus == 'failed');

  /// 換好之後本機登入又被改過（正在核對或要人工確認）：不能再寫「已切换」。
  bool get drifted => watchStatus == AccountWatchStatus.driftDetected || watchStatus == AccountWatchStatus.needsManual;

  /// 每個會話都有了結果（已重新連接、失敗、下次啟動時生效；無會話時為真）。
  bool get sessionsSettled => sessions.every(
    (item) =>
        item.status == AccountSessionStatus.reconnected ||
        item.status == AccountSessionStatus.failed ||
        item.status == AccountSessionStatus.nextLaunch,
  );

  /// 不必再查：沒換成；或已收到 GET 進度、本機已換好且所有會話都有結果（若有看守狀態則另等看守收尾／轉人工）。
  bool get done =>
      failed ||
      (switched &&
          polled &&
          sessionsSettled &&
          (watchStatus == null ||
              watchStatus == AccountWatchStatus.completed ||
              watchStatus == AccountWatchStatus.needsManual));

  /// 交易還沒提交、尚未查過 GET 進度，或還有會話在等重新連接：查得勤一點。
  bool get busy => !failed && (!switched || !polled || !sessionsSettled);

  /// 新的進度蓋過舊的；新的沒寫的欄位照舊（POST 的 202 只有幾欄）。
  AccountSwitch merge(AccountSwitch next) => AccountSwitch(
    operationId: next.operationId.isNotEmpty ? next.operationId : operationId,
    phase: next.phase.isNotEmpty ? next.phase : phase,
    slotStatus: next.slotStatus ?? slotStatus,
    activeAccountId: next.activeAccountId ?? activeAccountId,
    generation: next.generation ?? generation,
    watchStatus: next.watchStatus ?? watchStatus,
    externalAction: next.externalAction,
    error: next.error,
    polled: polled || next.polled,
    sessions: next.polled ? next.sessions : sessions,
  );
}

/// 一個會話那一列寫什麼、算不算失敗或完成。
({String label, bool failed, bool done, bool waiting}) accountSessionLabel(AccountSwitchSession session) =>
    switch (session.status) {
      AccountSessionStatus.scheduled => (label: '已排定，这一轮结束后重新连接', failed: false, done: false, waiting: true),
      AccountSessionStatus.reconnecting => (label: '正在重新连接…', failed: false, done: false, waiting: true),
      AccountSessionStatus.reconnected => (label: '已重新连接', failed: false, done: true, waiting: false),
      AccountSessionStatus.failed => (
        label: session.reason != null ? '重新连接失败：${session.reason}' : '重新连接失败',
        failed: true,
        done: false,
        waiting: false,
      ),
      AccountSessionStatus.nextLaunch => (label: '下次启动时生效', failed: false, done: false, waiting: false),
      null => (label: '状态未知', failed: false, done: false, waiting: true),
    };

/// 會話那一段的總結：全部接回才寫「均已重新连接」；有失敗時另寫幾個失敗（部分失敗不寫成全部成功）。
String accountSessionsSummary(AccountSwitch run, String agentName) {
  final sessions = run.sessions;
  if (sessions.isEmpty) return '没有已连接的 $agentName 会话。休眠和已停止的会话下次启动时使用新账号。';
  final labels = sessions.map(accountSessionLabel).toList();
  final reconnected = labels.where((item) => item.done).length;
  final failed = labels.where((item) => item.failed).length;
  final waiting = labels.where((item) => item.waiting).length;
  final later = sessions.where((item) => item.status == AccountSessionStatus.nextLaunch).length;
  final total = sessions.length;
  if (reconnected == total) return '$total 个会话均已重新连接。';
  return [
    '共 $total 个会话：',
    [
      if (reconnected > 0) '$reconnected 个已重新连接',
      if (waiting > 0) '$waiting 个等待重新连接',
      if (failed > 0) '$failed 个重新连接失败',
      if (later > 0) '$later 个下次启动时生效',
    ].join('，'),
    '。',
  ].join();
}
