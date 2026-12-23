// lib/logic/local_service.dart：部署腳本的遷移結果給「本机执行内核」面板看的寫法。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/local_service.dart';

void main() {
  const login = '如曾开启旧版托管应用的「登录时打开」，请在「系统设置 → 通用 → 登录项与扩展」中移除 Tap-Code。';

  test('拿掉開頭那一句（面板上面那一行已寫完成），留下移除的結果與登录项的提醒', () {
    expect(
      retireNoteText('已迁移到系统服务，请使用「Tap Code」维护。旧版托管应用已移至废纸篓，其访问凭据与应用数据已清除。$login'),
      '旧版托管应用已移至废纸篓，其访问凭据与应用数据已清除。$login',
    );
    expect(
      retireNoteText('已迁移到系统服务，请使用「Tap-Code 客户端」维护。旧版托管应用已移至废纸篓，其访问凭据与应用数据已清除。$login'),
      '旧版托管应用已移至废纸篓，其访问凭据与应用数据已清除。$login',
    );
  });

  test('沒移乾淨：前面的提醒一行一則照原樣，算沒做成', () {
    final text = retireNoteText(
      '未能将旧版托管应用（/Users/me/Applications/Tap-Code.app）移至废纸篓；已停用其中的部署工具，再次打开时不会接管执行内核\n'
      '已迁移到系统服务，请使用「Tap Code」维护。旧版托管应用未能完全移除（见上方提示），请勿再打开它；处理后可执行：tap-code retire-app。$login',
    )!;
    expect(text.split('\n'), hasLength(2));
    expect(text.split('\n').last, startsWith('旧版托管应用未能完全移除'));
    expect(retireNoteFailed(text), isTrue);
    expect(retireNoteFailed('旧版托管应用已移至废纸篓，其访问凭据与应用数据已清除。$login'), isFalse);
  });

  test('沒有遷移：沒有這一段', () {
    expect(retireNoteText(null), isNull);
    expect(retireNoteText('  '), isNull);
    expect(retireNoteText('已迁移到系统服务，请使用「Tap Code」维护。'), isNull);
    expect(retireNoteText('已迁移到系统服务，请使用「Tap-Code 客户端」维护。'), isNull);
  });

  test('監聽埠號與自訂地址格式驗證：僅接受 IPv4（含回環、萬用與內網單播），拒絕 IPv6 與非法格式', () {
    expect(validateLocalListenPort('3001'), (port: 3001, error: null));
    expect(validateLocalListenPort('1'), (port: 1, error: null));
    expect(validateLocalListenPort('65535'), (port: 65535, error: null));
    expect(validateLocalListenPort('  ').error, '请输入端口');
    expect(validateLocalListenPort('3001\n').error, '不能包含换行');
    expect(validateLocalListenPort('0').error, contains('1–65535'));
    expect(validateLocalListenPort('70000').error, contains('1–65535'));
    expect(validateLocalListenPort('abc').error, contains('格式有误'));

    final loopback4 = validateLocalListenAddress('127.0.0.1:3001').parsed!;
    expect(loopback4.formatted, '127.0.0.1:3001');
    expect(loopback4.isLoopback, isTrue);
    expect(loopback4.isLanEnabled, isFalse);

    final wildcard = validateLocalListenAddress('0.0.0.0:3080').parsed!;
    expect(wildcard.formatted, '0.0.0.0:3080');
    expect(wildcard.isWildcard, isTrue);
    expect(wildcard.isLanEnabled, isTrue);

    final lan4 = validateLocalListenAddress(' 192.168.1.20:3001 ').parsed!;
    expect(lan4.formatted, '192.168.1.20:3001');
    expect(lan4.host, '192.168.1.20');
    expect(lan4.port, 3001);
    expect(lan4.isLanEnabled, isTrue);
    expect(lan4.isWildcard, isFalse);

    expect(validateLocalListenAddress('').error, '请输入监听地址');
    expect(validateLocalListenAddress('192.168.1.20:3001\n').error, '不能包含换行');
    expect(validateLocalListenAddress('http://192.168.1.20:3001').error, contains('格式有误'));
    expect(validateLocalListenAddress('localhost:3001').error, contains('格式有误'));
    expect(validateLocalListenAddress('192.168.1.20').error, contains('格式有误'));
    expect(validateLocalListenAddress('999.168.1.20:3001').error, contains('格式有误'));
    expect(validateLocalListenAddress('[::1]:3005').error, contains('仅支持 IPv4'));
    expect(validateLocalListenAddress('[FD00:0000:0000:0000::0001]:3001').error, contains('仅支持 IPv4'));
    expect(validateLocalListenAddress('[ff02::1]:3001').error, contains('仅支持 IPv4'));
    expect(validateLocalListenAddress('fd00::1:3001').error, contains('仅支持 IPv4'));
    expect(validateLocalListenAddress('0.1.2.3:3001').error, '不支持 0.0.0.0 以外的 0.x.x.x 地址');
    expect(validateLocalListenAddress('255.255.255.255:3001').error, '不支持广播、多播或保留地址');
    expect(validateLocalListenAddress('224.0.0.1:3001').error, '不支持广播、多播或保留地址');
  });

  test('手機瀏覽器訪問網址、網卡失效判斷與風險提示生成', () {
    expect(localLanBrowserUrls('127.0.0.1:3001', ['192.168.1.20']), isEmpty);
    expect(localLanBrowserUrls('0.0.0.0:3080', ['192.168.1.20', '10.0.0.8', '192.168.1.20']), [
      'http://192.168.1.20:3080',
      'http://10.0.0.8:3080',
    ]);
    expect(localLanBrowserUrls('0.0.0.0:3080', const []), isEmpty);
    expect(localLanBrowserUrls('192.168.50.12:3001', ['10.0.0.8']), ['http://192.168.50.12:3001']);
    expect(localLanBrowserUrls('[fd00::2]:3001', const []), isEmpty);

    expect(isLocalLanAddressUnavailable('127.0.0.1:3001', const [], running: false), isFalse);
    expect(isLocalLanAddressUnavailable('0.0.0.0:3001', const [], running: false), isFalse);
    expect(isLocalLanAddressUnavailable('192.168.1.20:3001', ['192.168.1.20'], running: false), isFalse);
    expect(isLocalLanAddressUnavailable('192.168.1.20:3001', ['10.0.0.8'], running: true), isFalse);
    expect(isLocalLanAddressUnavailable('192.168.1.20:3001', ['10.0.0.8'], running: false), isTrue);
    expect(isLocalLanAddressUnavailable('[fd00::1]:3001', ['10.0.0.8'], running: false), isTrue);
    expect(isLocalLanAddressUnavailable('[::1]:3001', const [], running: false), isFalse);
    expect(localListenPortOrDefault('[fd00::1]:3090'), 3090);

    final risks = localLanRiskPoints(3080).join('\n');
    expect(risks, contains('HTTP 明文传输'));
    expect(risks, contains('不安全来源'));
    expect(risks, contains('更换网络后仍然有效'));
    expect(risks, contains('所有网卡'));
    expect(risks, contains('公共 Wi-Fi 与 VPN'));
    expect(risks, contains('指定具体网卡地址'));
    expect(risks, contains('对外监听或更新执行内核后，macOS 防火墙可能询问'));
    expect(risks.contains('首次'), isFalse);
    expect(risks, contains('更新已保存的本机连接'));
    expect(risks, contains('tailscale serve --bg http://127.0.0.1:3080'));
    expect(risks, contains('附近连接'));
  });

  test('手改 server.env 的非迴環地址（含 IPv6 與埠 0）一律算已開啟，網卡實測失效時隱藏啟動按鈕', () {
    // 迴環（含埠 0、展開形式與 IPv4 映射迴環）與空值算未開啟；無法識別的無效格式在未運行時算未開啟。
    for (final raw in [
      '',
      '  ',
      '127.0.0.1:3001',
      '127.0.0.1:0',
      '127.0.1.1:3001',
      '[::1]:3001',
      '[::1]:0',
      '[0:0:0:0:0:0:0:1]:3001',
      '[::ffff:127.0.0.1]:3001',
      'localhost:3001',
      '127.0.0.1',
      'invalid-listen',
      '[ff02::1]:3001',
    ]) {
      expect(isLocalLanAccessEnabled(raw), isFalse, reason: '應視為未開啟區域網：$raw');
    }

    // 手動寫入的有效非迴環 IPv4 與 IPv6 單播／萬用位址（含埠 0）在運行與停止時一律視為已開啟。
    for (final raw in [
      '0.0.0.0:3001',
      '0.0.0.0:0',
      '192.168.1.20:3001',
      '192.168.1.20:0',
      '[::]:3001',
      '[::]:0',
      '[0:0:0:0:0:0:0:0]:3001',
      '[::ffff:0.0.0.0]:3001',
      '[fd00::1]:3001',
      '[fd00::1]:0',
      '[fe80::1%en0]:3001',
    ]) {
      expect(isLocalLanAccessEnabled(raw, running: false), isTrue, reason: '停止時亦應視為已開啟非迴環訪問：$raw');
      expect(isLocalLanAccessEnabled(raw, running: true), isTrue, reason: '運行中應視為已開啟非迴環訪問：$raw');
    }

    expect(isEphemeralPortLocalListen('0.0.0.0:0'), isTrue);
    expect(isEphemeralPortLocalListen('[::]:0'), isTrue);
    expect(isEphemeralPortLocalListen('192.168.1.20:0'), isTrue);
    expect(isEphemeralPortLocalListen('127.0.0.1:0'), isFalse);
    expect(isEphemeralPortLocalListen('0.0.0.0:3001'), isFalse);

    // IPv6 萬用位址在內核已停止時屬於正常停止，不得誤判為網卡失效。
    expect(isLocalLanAddressUnavailable('[::]:3001', const [], running: false), isFalse);
    expect(isLocalLanAddressUnavailable('[0:0:0:0:0:0:0:0]:3001', const [], running: false), isFalse);
    expect(isLocalLanAddressUnavailable('[::ffff:0.0.0.0]:3001', const [], running: false), isFalse);

    // IPv6 迴環展開形式與 IPv4 映射迴環亦不應誤判為網卡失效。
    expect(isLocalLanAddressUnavailable('[0:0:0:0:0:0:0:1]:3001', const [], running: false), isFalse);
    expect(isLocalLanAddressUnavailable('[::ffff:127.0.0.1]:3001', const [], running: false), isFalse);

    // 原生助手提供 addressAvailable 時以其為準：網卡失效（false）時隱藏「启动内核」，Tailscale／IPv6 在線（true）時保留。
    expect(
      isLocalLanAddressUnavailable('192.168.1.20:3001', const [], running: false, addressAvailable: false),
      isTrue,
    );
    expect(shouldHideLocalServiceStart('192.168.1.20:3001', const [], running: false, addressAvailable: false), isTrue);
    expect(
      isLocalLanAddressUnavailable('100.101.102.103:3001', const [], running: false, addressAvailable: true),
      isFalse,
    );
    expect(
      shouldHideLocalServiceStart('100.101.102.103:3001', const [], running: false, addressAvailable: true),
      isFalse,
    );
    expect(isLocalLanAddressUnavailable('[fd00::1]:3001', const [], running: false, addressAvailable: true), isFalse);
    expect(shouldHideLocalServiceStart('[fd00::1]:3001', const [], running: false, addressAvailable: true), isFalse);

    // 手改無效字串（如主機名或非 SocketAddr）在內核未運行時觸發不可用提醒並隱藏「启动内核」。
    expect(isInvalidLocalListen('localhost:3001'), isTrue);
    expect(isInvalidLocalListen('invalid-listen'), isTrue);
    expect(isInvalidLocalListen('[::]:3001'), isFalse);
    expect(isInvalidLocalListen('0.0.0.0:0'), isFalse);
    expect(isLocalLanAddressUnavailable('localhost:3001', const [], running: false), isTrue);
    expect(isLocalLanAddressUnavailable('localhost:3001', const [], running: true), isFalse);
    expect(shouldHideLocalServiceStart('localhost:3001', const [], running: false), isTrue);

    expect(isManualIpv6LocalListen('[::]:3001'), isTrue);
    expect(isManualIpv6LocalListen('[::]:0'), isTrue);
    expect(isManualIpv6LocalListen('[fd00::1]:3001'), isTrue);
    expect(isManualIpv6LocalListen('0.0.0.0:3001'), isFalse);
    expect(isManualIpv6LocalListen('[::1]:3001'), isFalse);
    expect(isManualIpv6LocalListen('localhost:3001'), isFalse);

    // 執行內核運行中而客戶端無法識別監聽位址（如帶 scope 的萬用位址或未知字串）時，依安全防呆原則照已開啟處理。
    for (final raw in ['[::%1]:3001', 'unknown-running-addr']) {
      expect(isLocalLanAccessEnabled(raw, running: false), isFalse, reason: '未運行時不誤判已開啟：$raw');
      expect(isLocalLanAccessEnabled(raw, running: true), isTrue, reason: '運行中應防呆視為已開啟：$raw');
    }
    for (final raw in [
      '',
      '  ',
      '127.0.0.1:3001',
      '127.0.0.1:0',
      '[::1]:3001',
      '[0:0:0:0:0:0:0:1]:3001',
      '[::ffff:127.0.0.1]:3001',
    ]) {
      expect(isLocalLanAccessEnabled(raw, running: true), isFalse, reason: '明確迴環或空值運行中仍為未開啟：$raw');
    }
  });
}
