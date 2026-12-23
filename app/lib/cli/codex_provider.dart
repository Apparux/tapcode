// Codex 供應者表單（web/src/cli/codex/providers.ts）：讀後端整理過的設定，不在 App 內重新解析或重寫 TOML。
import '../api/models.dart' show Json;
import '../ui/secret_eye.dart' show maskSecret;

String _text(Object? value) => value is String ? value : '';

/// 供應者卡片上「金鑰從哪裡來」那一行：環境變數照寫名稱；寫在設定裡的 Bearer token、HTTP 標頭只露最後四個字
/// （舊版執行內核回的是原文，新版已遮過，遮過的不再遮一次）。
String codexKeyShown(String key) {
  // 舊版執行內核把環境變數寫成「env 名稱」。
  if (key.startsWith('环境变量 ') || key.startsWith('env ') || key.startsWith('••••')) return key;
  final space = key.indexOf(' ');
  if (space <= 0) return maskSecret(key);
  final value = key.substring(space + 1);
  return value.startsWith('••••') ? key : '${key.substring(0, space)} ${maskSecret(value)}';
}

class CodexProviderDetails {
  const CodexProviderDetails({
    required this.id,
    this.name = '',
    this.baseUrl = '',
    this.envKey = '',
    this.bearerToken = '',
    this.requiresOpenaiAuth = false,
    this.authManaged = false,
    this.authNote = '',
    this.wireApi = '',
  });

  factory CodexProviderDetails.fromJson(Json json) => CodexProviderDetails(
    id: _text(json['id']),
    name: _text(json['name']),
    baseUrl: _text(json['baseUrl']),
    envKey: _text(json['envKey']),
    bearerToken: _text(json['bearerToken']),
    requiresOpenaiAuth: json['requiresOpenaiAuth'] == true,
    authManaged: json['authManaged'] == true,
    authNote: _text(json['authNote']),
    wireApi: _text(json['wireApi']),
  );

  final String id;
  final String name;
  final String baseUrl;
  final String envKey;
  final String bearerToken;
  final bool requiresOpenaiAuth;
  final bool authManaged;
  final String authNote;
  final String wireApi;

  String get auth => authManaged
      ? 'advanced'
      : requiresOpenaiAuth
      ? 'openai'
      : envKey.isNotEmpty
      ? 'env'
      : bearerToken.isNotEmpty
      ? 'token'
      : 'none';

  String get protocol => wireApi.isEmpty || wireApi == 'responses' ? 'Responses' : '$wireApi（在原文中维护）';
}

CodexProviderDetails? codexProviderDetails(Json? current, String id) {
  final providers = current?['providers'];
  if (providers is! List) return null;
  for (final item in providers) {
    if (item is Map && item['id'] == id) return CodexProviderDetails.fromJson(item.cast<String, dynamic>());
  }
  return null;
}

String? codexProviderIdError(String id, [Iterable<String> existing = const []]) {
  if (id.isEmpty) return '请输入标识名称';
  if (!RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(id)) return '标识名称须为 1 至 64 个字母、数字、下划线或连字符';
  if (const ['openai', 'ollama', 'lmstudio'].contains(id)) return '不能使用内置供应者的标识名称';
  if (existing.contains(id)) return '标识名称已存在';
  return null;
}

/// 切換驗證方式時一併清除互斥欄位；環境變數與密鑰由輸入欄位填完後才交出，避免清空仍在使用的驗證。
Json codexProviderAuthFields(String auth, [String value = '']) => {
  'envKey': auth == 'env' ? value : null,
  'bearerToken': auth == 'token' ? value : null,
  'requiresOpenaiAuth': auth == 'openai',
};
