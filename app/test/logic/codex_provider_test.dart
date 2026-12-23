// Codex 供應者表單的識別名稱、後端資料與驗證方式。TOML 的轉換只在後端測試，不複製一份解析器。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/codex_provider.dart';

void main() {
  test('標識名稱拒絕內置供應者、空白與符號', () {
    expect(codexProviderIdError('proxy-1_local'), isNull);
    expect(codexProviderIdError(''), '请输入标识名称');
    expect(codexProviderIdError('with space'), isNotNull);
    expect(codexProviderIdError('nested.name'), isNotNull);
    expect(codexProviderIdError(List.filled(65, 'a').join()), isNotNull);
    expect(codexProviderIdError('proxy', ['proxy']), '标识名称已存在');
    for (final id in ['openai', 'ollama', 'lmstudio']) {
      expect(codexProviderIdError(id), '不能使用内置供应者的标识名称');
    }
  });

  test('設定值照後端讀取，高階驗證優先並維持原文維護', () {
    final provider = codexProviderDetails({
      'providers': [
        {
          'id': 'proxy',
          'baseUrl': 'https://example.com/v1',
          'envKey': 'PROXY_KEY',
          'authManaged': true,
          'authNote': '通过命令获取密钥',
        },
      ],
    }, 'proxy')!;
    expect(provider.baseUrl, 'https://example.com/v1');
    expect(provider.envKey, 'PROXY_KEY');
    expect(provider.auth, 'advanced');
    expect(provider.authNote, '通过命令获取密钥');
    expect(const CodexProviderDetails(id: 'p', wireApi: 'chat_completions').protocol, 'chat_completions（在原文中维护）');
    expect(codexProviderDetails({}, 'proxy'), isNull);
    expect(codexProviderDetails({'providers': []}, 'proxy'), isNull);
    expect(const CodexProviderDetails(id: 'p', requiresOpenaiAuth: true).auth, 'openai');
    expect(const CodexProviderDetails(id: 'p', envKey: 'KEY').auth, 'env');
    expect(const CodexProviderDetails(id: 'p', bearerToken: 'test').auth, 'token');
    expect(const CodexProviderDetails(id: 'p').auth, 'none');
  });

  test('切換驗證方式同時清除互斥欄位', () {
    expect(codexProviderAuthFields('env', 'PROXY_KEY'), {
      'envKey': 'PROXY_KEY',
      'bearerToken': null,
      'requiresOpenaiAuth': false,
    });
    expect(codexProviderAuthFields('token', 'test-token'), {
      'envKey': null,
      'bearerToken': 'test-token',
      'requiresOpenaiAuth': false,
    });
    expect(codexProviderAuthFields('openai'), {'envKey': null, 'bearerToken': null, 'requiresOpenaiAuth': true});
    expect(codexProviderAuthFields('none'), {'envKey': null, 'bearerToken': null, 'requiresOpenaiAuth': false});
  });
}
