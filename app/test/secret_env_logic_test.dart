// 私密寫入 `.env` 純邏輯單元測試：連線安全檢查、鍵名自動大寫與危險變數攔截、值校驗零回顯、草稿回執追加不覆蓋。
import 'package:flutter/services.dart' show TextEditingValue, TextSelection;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/secret_env.dart';

void main() {
  group('checkSecretEnvTransport', () {
    test('允許 HTTPS、本機迴環與 Tailscale 直連，攔截中轉與非本機明文 HTTP', () {
      expect(checkSecretEnvTransport(address: 'https://tap.example.com:3001', apiBase: '/api/v1').allowed, isTrue);
      expect(checkSecretEnvTransport(address: 'https://tap.example.com', apiBase: '/sub/api/v1').allowed, isTrue);
      for (final loopback in [
        'http://127.0.0.1:3001',
        'http://127.25.0.9:9000',
        'http://localhost:3001',
        'http://dev.localhost:3001',
        'http://[::1]:3001',
      ]) {
        final res = checkSecretEnvTransport(address: loopback, apiBase: '/api/v1');
        expect(res.allowed, isTrue, reason: 'loopback 應放行: $loopback');
      }

      for (final tailnet in [
        'http://100.64.0.1:3001',
        'http://100.100.42.8:3001',
        'http://100.127.255.254:3001',
        'http://[fd7a:115c:a1e0::1234]:3001',
        'http://workstation.tail1234.ts.net:3001',
      ]) {
        final res = checkSecretEnvTransport(address: tailnet, apiBase: '/api/v1');
        expect(res.allowed, isTrue, reason: 'Tailscale 位址應放行: $tailnet');
      }

      for (final insecure in [
        'http://100.63.255.255:3001',
        'http://100.128.0.1:3001',
        'http://192.168.1.20:3001',
        'http://10.0.0.15:3001',
        'http://172.16.0.5:3001',
        'http://example.com:3001',
        'http://fake',
      ]) {
        final res = checkSecretEnvTransport(address: insecure, apiBase: '/api/v1');
        expect(res.allowed, isFalse, reason: '非本機／非 Tailscale 明文 HTTP 應攔截: $insecure');
        expect(res.reason, isNotNull);
      }

      // 多伺服器中轉即使外層是 HTTPS 亦必須攔截。
      final relayed = checkSecretEnvTransport(
        address: 'https://tap.example.com',
        apiBase: '/api/v1/servers/remote-1/api',
      );
      expect(relayed.allowed, isFalse);
      expect(relayed.reason, contains('中转'));

      // 網頁版同源空 address 時依當前頁面網址判斷。
      expect(
        checkSecretEnvTransport(
          address: '',
          apiBase: '/api/v1',
          isWebOverride: true,
          webUriOverride: Uri.parse('http://127.0.0.1:3001/#/s/s1'),
        ).allowed,
        isTrue,
      );
      expect(
        checkSecretEnvTransport(
          address: '',
          apiBase: '/api/v1',
          isWebOverride: true,
          webUriOverride: Uri.parse('http://192.168.1.50:3001/#/s/s1'),
        ).allowed,
        isFalse,
      );
    });
  });

  group('鍵名正規化與校驗', () {
    test('自動將小寫英文字母轉為大寫並保留游標位置', () {
      const formatter = SecretKeyUpperCaseFormatter();
      final formatted = formatter.formatEditUpdate(
        TextEditingValue.empty,
        const TextEditingValue(text: 'openai_api_key', selection: TextSelection.collapsed(offset: 6)),
      );
      expect(formatted.text, 'OPENAI_API_KEY');
      expect(formatted.selection.baseOffset, 6);
    });

    test('放行合法變數名稱並拒絕危險系統變數、非法格式與重複鍵', () {
      expect(validateSecretKeyName('OPENAI_API_KEY'), isNull);
      expect(validateSecretKeyName('_CUSTOM_SECRET_2'), isNull);

      expect(validateSecretKeyName(''), isNotNull);
      expect(validateSecretKeyName('1_BAD_KEY'), contains('数字开头'));
      expect(validateSecretKeyName('BAD-KEY'), contains('下划线'));
      expect(validateSecretKeyName('A' * 129), contains('128'));

      for (final blocked in [
        '_',
        'PATH',
        'PATHEXT',
        'COMSPEC',
        'SYSTEMROOT',
        'WINDIR',
        'USERPROFILE',
        'APPDATA',
        'LOCALAPPDATA',
        'PSMODULEPATH',
        'LD_PRELOAD',
        'LD_LIBRARY_PATH',
        'DYLD_INSERT_LIBRARIES',
        'GLIBC_TUNABLES',
        'GIT_SSH_COMMAND',
        'BASH_ENV',
        'ENV',
        'PROMPT_COMMAND',
        'NODE_OPTIONS',
        'PYTHONPATH',
        'JAVA_TOOL_OPTIONS',
        'RUSTC_WRAPPER',
        'TAP_CODE_TOKEN',
        'HTTP_PROXY',
        'OPENSSL_CONF',
      ]) {
        expect(validateSecretKeyName(blocked), isNotNull, reason: '應拒絕危險系統變數: $blocked');
      }

      expect(validateSecretKeyName('STRIPE_KEY', duplicateKeys: const ['STRIPE_KEY']), contains('重复'));
    });
  });

  group('私密值校驗與草稿回執', () {
    test('校驗大小、換行、單引號與控制字元，錯誤文案絕不回顯原值片段', () {
      expect(validateSecretValueInput('sk-fake-demo-placeholder-0000'), isNull);
      expect(validateSecretValueInput('  value with spaces # and "double quotes" \n'), isNull);
      expect(validateSecretValueInput('A' * maxSecretEnvValueBytes), isNull);

      expect(validateSecretValueInput('   \t\r\n  '), isNotNull);

      const canary = 'FAKE_CANARY_NEVER_ECHO_778899';
      for (final bad in [
        '$canary\nsecond_line',
        '$canary\rsecond_line',
        "$canary'single_quote",
        '$canary\x07bell',
        '$canary${'X' * maxSecretEnvValueBytes}',
      ]) {
        final err = validateSecretValueInput(bad);
        expect(err, isNotNull);
        expect(err, isNot(contains(canary)));
      }
    });

    test('保存回執在空白草稿直接填入，在既有草稿後另起一行且絕不覆蓋', () {
      expect(appendSecretReceiptToDraft('', name: 'OPENAI_API_KEY', file: '.env'), '已写入 OPENAI_API_KEY → .env');
      expect(
        appendSecretReceiptToDraft('请读取新的密钥运行测试', name: 'OPENAI_API_KEY', file: '.env'),
        '请读取新的密钥运行测试\n已写入 OPENAI_API_KEY → .env',
      );
      expect(
        appendSecretReceiptToDraft('第一行草稿\n', name: 'STRIPE_KEY', file: '.env.local'),
        '第一行草稿\n已写入 STRIPE_KEY → .env.local',
      );
    });

    test('查詢模型正確解析 othersReadable 旗標（預設為 false）', () {
      final parsed = SecretEnvInspection.fromJson({
        'available': true,
        'isGit': true,
        'files': [
          {'name': '.env', 'exists': false, 'keys': <String>[], 'ignored': true, 'available': true},
          {
            'name': '.env.local',
            'exists': true,
            'keys': ['LOCAL_KEY'],
            'ignored': true,
            'othersReadable': true,
            'available': true,
          },
        ],
      });
      expect(parsed.fileNamed('.env')!.othersReadable, isFalse);
      expect(parsed.fileNamed('.env.local')!.othersReadable, isTrue);
    });
  });
}
