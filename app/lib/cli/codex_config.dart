// Codex 的 config.toml：審批與沙箱的說法、總覽每一列寫的摘要。對應 web/src/cli/codex/config.ts；測試在
// test/logic/agent_config_test.dart（搬自 web/src/agentConfig.test.ts）。
import '../api/models.dart' show Json;
import '../logic/agent_config.dart';
import '../logic/agent_native.dart';

const codexApprovalLabels = <String, String>{'untrusted': '只信任只读命令', 'on-request': '按需询问', 'never': '从不询问'};

const codexSandboxLabels = <String, String>{
  'read-only': '只读',
  'workspace-write': '可写工作区',
  'danger-full-access': '完全放开',
};

/// Codex 的一個模型供應者（`GET /agents/codex/current` 的 providers：config.toml 的 model_providers）。
typedef CodexProvider = ({String id, String? name, String? host, String? key});

String? _text(Object? value) => value is String && value.isNotEmpty ? value : null;

/// 後端整理過的供應者清單；還沒讀到、沒有時是空的。
List<CodexProvider> codexProviders(Json? current) => [
  for (final item in current?['providers'] is List ? current!['providers'] as List : const [])
    if (item is Map && item['id'] is String)
      (id: item['id'] as String, name: _text(item['name']), host: _text(item['host']), key: _text(item['key'])),
];

/// Codex 自己的 profiles（config.toml 的 `[profiles.名稱]`）。
List<String> codexProfiles(Json? current) => [
  for (final item in current?['profiles'] is List ? current!['profiles'] as List : const [])
    if (item is String) item,
];

typedef CodexSummary = ({String provider, String model, String approval});

/// Codex 的總覽每一列寫的（config.toml 最上層的鍵，供應者照整理過的清單寫名稱）。
CodexSummary codexSummary(String text, Json? current) {
  final provider = tomlTop(text, 'model_provider');
  final known = codexProviders(current).where((item) => item.id == provider).firstOrNull;
  final effort = tomlTop(text, 'model_reasoning_effort');
  final approval = tomlTop(text, 'approval_policy');
  final sandbox = tomlTop(text, 'sandbox_mode');
  final model = tomlTop(text, 'model');
  final profile = tomlTop(text, 'profile');
  final rules = [
    if (approval.isNotEmpty) codexApprovalLabels[approval] ?? approval,
    if (sandbox.isNotEmpty) codexSandboxLabels[sandbox] ?? sandbox,
    if (profile.isNotEmpty) 'profile $profile',
  ].join(' · ');
  return (
    provider: provider.isEmpty || provider == 'openai'
        ? 'OpenAI（官方）'
        : [known?.name ?? provider, ?known?.host].join(' · '),
    model: [model.isNotEmpty ? model : '默认', if (effort.isNotEmpty) effortText[effort] ?? effort].join(' · '),
    approval: rules.isNotEmpty ? rules : '默认',
  );
}
