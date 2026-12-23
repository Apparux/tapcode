// Tap-Code 掛在 CLI 上的 hook（`GET /agents/{id}/hooks`）：Tap-Code 啟動 CLI 時經參數加上的（只對那一個會話，不寫進 CLI
// 的設定檔）。對應 web/src/agentHooks.ts；畫面在 lib/pages/settings/agent_hooks_page.dart。測試在
// test/logic/agent_hooks_test.dart（搬自 web/src/agentHooks.test.ts）。
import '../api/models.dart' show Json, Session;

/// 一個 hook。
class AgentHook {
  const AgentHook({
    required this.id,
    this.event = '',
    this.title = '',
    this.purpose = '',
    this.without = '',
    this.since,
    this.enabled = true,
    this.supported,
    this.trusted,
  });

  factory AgentHook.fromJson(Map<dynamic, dynamic> json) => AgentHook(
    id: _text(json['id']),
    event: _text(json['event']),
    title: _text(json['title']),
    purpose: _text(json['purpose']),
    without: _text(json['without']),
    since: json['since'] is String ? json['since'] as String : null,
    enabled: json['enabled'] == true,
    supported: json['supported'] is bool ? json['supported'] as bool : null,
    trusted: json['trusted'] is bool ? json['trusted'] as bool : null,
  );

  final String id;

  /// 在 CLI 設定裡的名稱（hook 事件，或 statusLine）。
  final String event;
  final String title;
  final String purpose;

  /// 關掉之後的結果。
  final String without;

  /// 從哪一版 CLI 開始加上；沒有是都加。
  final String? since;
  final bool enabled;

  /// 本機這一版 CLI 能不能加上；不知道版本時是 null。
  final bool? supported;

  /// Codex：信任記錄在它的 config.toml 裡（Claude Code 不用信任，是 null）。
  final bool? trusted;
}

String _text(Object? value) => value is String ? value : '';

/// 後端回的清單。
List<AgentHook> hooksOf(Json data) => [
  for (final item in data['hooks'] is List ? data['hooks'] as List : const [])
    if (item is Map) AgentHook.fromJson(item),
];

/// 本機 CLI 的版本（讀不到是 null）。
String? hooksVersion(Json data) => data['version'] is String ? data['version'] as String : null;

/// 現在新開的會話會加上的（開著、這一版 CLI 也加得上）。
List<AgentHook> expectedHooks(List<AgentHook> hooks) => [
  for (final hook in hooks)
    if (hook.enabled && hook.supported != false) hook,
];

/// 執行中的會話跟現在的設定差在哪裡：`missing` 是現在會加、它啟動時沒有加的，`extra` 是它還有、現在已經關掉的。不知道它
/// 啟動時加了什麼（[launched] 是 null：更早的後端開的）時都是空的。
({List<AgentHook> missing, List<AgentHook> extra}) hookDrift(List<String>? launched, List<AgentHook> hooks) {
  if (launched == null) return (missing: const [], extra: const []);
  final expected = expectedHooks(hooks);
  return (
    missing: [
      for (final hook in expected)
        if (!launched.contains(hook.id)) hook,
    ],
    extra: [
      for (final hook in hooks)
        if (launched.contains(hook.id) && !expected.any((item) => item.id == hook.id)) hook,
    ],
  );
}

/// 這個 CLI 執行中、沒有隱藏、不是附屬終端的會話（hook 還沒套用的在這些裡面找）。
List<Session> hookSessions(List<Session> sessions, String agent) => [
  for (final session in sessions)
    if (session.agent == agent && session.status == 'running' && session.parent == null && session.hiddenAt == null)
      session,
];

/// 總覽那一列：開了幾個；有關掉的寫出來。
String hooksSummary(Json data) {
  final hooks = hooksOf(data);
  final on = hooks.where((hook) => hook.enabled).length;
  if (hooks.isEmpty) return '';
  if (on == hooks.length) return '${hooks.length} 个 · 全部开启';
  if (on == 0) return '${hooks.length} 个 · 全部关闭';
  return '开启 $on 个，共 ${hooks.length} 个';
}

/// 總覽那一列要不要標出來：有執行中的會話還沒套用現在的 hook、或有開著的 hook 還沒被 CLI 信任。
bool hooksWarn(Json data, List<Session> sessions, String agent) {
  final hooks = hooksOf(data);
  return hookSessions(sessions, agent).any((session) => hookDrift(session.hooks, hooks).missing.isNotEmpty) ||
      hooks.any((hook) => hook.enabled && hook.trusted == false);
}

/// 版本那一行：要哪一版、本機這一版加不加得上。
String versionText(AgentHook hook, String? version, String cli) {
  if (hook.since == null || hook.since!.isEmpty) return '';
  final need = '需要 $cli ${hook.since} 或更新版本';
  if (version == null || version.isEmpty) return need;
  return hook.supported == false ? '$need，本机 v$version 尚不支持，更新后加上' : '$need · 本机 v$version';
}
