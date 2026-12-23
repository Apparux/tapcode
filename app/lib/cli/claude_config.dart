// Claude Code 的 settings.json：認證方式、模型對應、有自己那一頁的環境變數、總覽每一列寫的摘要。對應
// web/src/cli/claude/config.ts；測試在 test/logic/agent_config_test.dart（搬自 web/src/agentConfig.test.ts 與
// agentNative.test.ts 的認證那一項）。
import 'dart:convert';

import '../logic/agent_config.dart';
import '../logic/agent_native.dart';
import 'claude_permissions.dart';

/// Claude Code 的認證方式：照它自己的順序（Auth Token、API Key、apiKeyHelper、長期令牌、/login 的帳號）。
enum ClaudeAuth { login, oauth, token, key, helper }

typedef ClaudeAuthItem = ({ClaudeAuth id, String label, List<String>? path, String? placeholder});

const claudeAuthItems = <ClaudeAuthItem>[
  (id: ClaudeAuth.login, label: '登录的账号（claude /login）', path: null, placeholder: null),
  (
    id: ClaudeAuth.oauth,
    label: '长期令牌（claude setup-token）',
    path: ['env', 'CLAUDE_CODE_OAUTH_TOKEN'],
    placeholder: 'claude setup-token 生成的令牌',
  ),
  (id: ClaudeAuth.token, label: 'Auth Token', path: ['env', 'ANTHROPIC_AUTH_TOKEN'], placeholder: '中转站或网关提供的密钥'),
  (id: ClaudeAuth.key, label: 'API Key', path: ['env', 'ANTHROPIC_API_KEY'], placeholder: 'sk-ant-…'),
  (id: ClaudeAuth.helper, label: 'apiKeyHelper 命令', path: ['apiKeyHelper'], placeholder: '输出密钥的命令，例如 ~/bin/get-key.sh'),
];

ClaudeAuthItem claudeAuthItem(ClaudeAuth id) => claudeAuthItems.firstWhere((item) => item.id == id);

final _parenthesis = RegExp('（.*）');

/// 認證方式的簡稱（去掉括號裡的補充）：總覽與「移除现在的…」照它寫。
String authName(String label) => label.replaceFirst(_parenthesis, '');

/// 現在用的是哪一種認證（Claude Code 先用排在前面的）與它的值。
({ClaudeAuth mode, String value}) claudeAuth(JsonObject settings) {
  for (final id in const [ClaudeAuth.token, ClaudeAuth.key, ClaudeAuth.helper, ClaudeAuth.oauth]) {
    final value = getText(settings, claudeAuthItem(id).path!);
    if (value.isNotEmpty) return (mode: id, value: value);
  }
  return (mode: ClaudeAuth.login, value: '');
}

/// 換成某一種認證：只留它一種（其他幾種的設定拿掉，免得排在前面的蓋過它）。
JsonObject withClaudeAuth(JsonObject settings, ClaudeAuth mode, String value) {
  var next = settings;
  for (final item in claudeAuthItems) {
    if (item.path != null && item.id != mode) next = setPath(next, item.path!, null);
  }
  final path = claudeAuthItem(mode).path;
  final text = value.trim();
  return path == null ? next : setPath(next, path, text.isEmpty ? null : text);
}

/// Claude Code 的模型對應：接中轉站或其他供應商時把 /model 的別名對到它的模型名稱。
const claudeMappings = <(String, String)>[
  ('Opus', 'ANTHROPIC_DEFAULT_OPUS_MODEL'),
  ('Sonnet', 'ANTHROPIC_DEFAULT_SONNET_MODEL'),
  ('Haiku', 'ANTHROPIC_DEFAULT_HAIKU_MODEL'),
  ('Fable', 'ANTHROPIC_DEFAULT_FABLE_MODEL'),
  ('子代理', 'CLAUDE_CODE_SUBAGENT_MODEL'),
];
const claudeTraffic = 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC';
const claudeAttribution = 'CLAUDE_CODE_ATTRIBUTION_HEADER';

/// 有自己那一頁的環境變數（連線、模型、其他）：「环境变量」那一頁不再列它們。
final claudeManaged = <String>{
  'ANTHROPIC_BASE_URL',
  'HTTPS_PROXY',
  claudeTraffic,
  claudeAttribution,
  for (final (_, name) in claudeMappings) name,
  for (final item in claudeAuthItems)
    if (item.path case ['env', final name]) name,
};

/// settings.json 裡其他的環境變數（沒有自己那一頁的）。
List<(String, String)> otherEnv(JsonObject settings) {
  final env = settings['env'];
  if (env is! Map) return [];
  return [
    for (final entry in env.entries)
      if (!claudeManaged.contains(entry.key))
        ('${entry.key}', entry.value is String ? entry.value as String : jsonEncode(entry.value)),
  ];
}

/// 權限模式的說法（settings.json 的 permissions.defaultMode）。
const claudeModeLabels = <String, String>{
  'default': '每次询问',
  'acceptEdits': '自动接受编辑',
  'plan': '计划模式',
  'auto': '自动',
  'dontAsk': '不询问',
  'bypassPermissions': '跳过所有权限检查',
};

final _scheme = RegExp(r'^[a-z]+://', caseSensitive: false);
final _pathStart = RegExp('[/?#]');
final _userInfo = RegExp(r'^.*@');

String _host(String url) => url.replaceFirst(_scheme, '').split(_pathStart).first.replaceFirst(_userInfo, '');

typedef ClaudeSummary = ({String connection, String model, String permissions, String env, String other});

/// Claude Code 的總覽每一列寫的：現在用的是什麼。
ClaudeSummary claudeSummary(JsonObject settings) {
  final auth = claudeAuth(settings);
  final authLabel = auth.mode == ClaudeAuth.login ? '登录的账号' : claudeAuthItem(auth.mode).label;
  final endpoint = getText(settings, ['env', 'ANTHROPIC_BASE_URL']);
  final proxy = getText(settings, ['env', 'HTTPS_PROXY']);
  final effort = getText(settings, ['effortLevel']);
  final mode = getText(settings, ['permissions', 'defaultMode']);
  final env = otherEnv(settings);
  final channel = getText(settings, ['autoUpdatesChannel']);
  final mapped = claudeMappings.where((item) => getText(settings, ['env', item.$2]).isNotEmpty).length;
  final model = getText(settings, ['model']);
  final other = [
    getText(settings, ['language']),
    if (channel.isNotEmpty) const {'latest': '最新版', 'stable': '稳定版', 'rc': '预览版'}[channel] ?? channel,
    if (getText(settings, ['env', claudeTraffic]) == '1') '少发请求',
  ].where((part) => part.isNotEmpty).join(' · ');
  return (
    connection: [
      authName(authLabel),
      endpoint.isNotEmpty ? _host(endpoint) : '官方',
      if (proxy.isNotEmpty) '代理 ${_host(proxy)}',
    ].join(' · '),
    model: [
      model.isNotEmpty ? model : '默认',
      if (effort.isNotEmpty) effortText[effort] ?? effort,
      if (getText(settings, ['alwaysThinkingEnabled']) == 'true') '总是思考',
      if (mapped > 0) '对应 $mapped 个',
    ].join(' · '),
    permissions: [
      mode.isNotEmpty ? claudeModeLabels[mode] ?? mode : '每次询问',
      ruleCounts(settings),
    ].where((part) => part.isNotEmpty).join(' · '),
    env: env.isNotEmpty ? '${env.length} 个' : '未设置',
    other: other.isNotEmpty ? other : '默认',
  );
}
