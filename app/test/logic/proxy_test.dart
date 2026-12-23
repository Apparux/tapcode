// 原生端 HTTP 與 WebSocket 代理繞過規則（lib/logic/proxy.dart）與 dart:io 實連線驗證。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:tap_code/logic/proxy.dart';
import 'package:tap_code/platform/native.dart' show connectSocket, createHttpClient;

void main() {
  group('shouldBypassProxy：內建本機、區域網與 Tailscale 直連範圍', () {
    test('回環位址、localhost 子網域與 .local（mDNS）一律直連', () {
      for (final raw in [
        'http://127.0.0.1:3001/api/v1/info',
        'http://127.0.1.2:8080/',
        'http://127.255.255.254/',
        'http://0.0.0.0:3001/',
        'http://localhost:3001/',
        'http://LOCALHOST.:3001/',
        'http://p3000.localhost:3001/',
        'https://a.b.localhost/',
        'http://macbook.local:3001/',
        'https://my-mini.local./',
        'http://[::1]:3001/api/v1/info',
        'http://[::]:3001/',
        'http://[::ffff:127.0.0.1]:3001/',
        'http://[::ffff:7f00:1]:3001/',
        '/relative/path',
      ]) {
        expect(shouldBypassProxy(Uri.parse(raw)), isTrue, reason: raw);
      }
    });

    test('RFC 1918 私有區域網與鏈路本地位址一律直連，鄰近公網位址不誤判', () {
      for (final raw in [
        'http://10.0.0.1:3001/',
        'http://10.255.255.254:3001/',
        'http://172.16.0.1:3001/',
        'http://172.24.10.5:3001/',
        'http://172.31.255.254:3001/',
        'http://192.168.1.50:3001/',
        'http://192.168.255.254/',
        'http://169.254.1.1:3001/',
        'http://[fe80::1%eth0]:3001/',
        'http://[fe80::abcd%25en0]:3001/',
        'http://[febf::1]:3001/',
        'http://[::ffff:192.168.1.50]:3001/',
        'http://[::ffff:172.20.0.1]:3001/',
      ]) {
        expect(shouldBypassProxy(Uri.parse(raw)), isTrue, reason: raw);
      }

      for (final publicUrl in [
        'https://11.0.0.1/',
        'https://172.15.255.255/',
        'https://172.32.0.1/',
        'https://192.169.1.1/',
        'https://169.253.255.255/',
        'https://8.8.8.8/',
        'https://[fec0::1]/',
        'https://[2001:4860:4860::8888]/',
        'https://[::ffff:8.8.8.8]/',
        'https://github.com/tapaixx/tapcode',
      ]) {
        expect(shouldBypassProxy(Uri.parse(publicUrl)), isFalse, reason: publicUrl);
      }
    });

    test('Tailscale／WireGuard CGNAT（100.64.0.0/10）與 ULA（fc00::/7）一律直連，邊界外公網不繞過', () {
      for (final tailnet in [
        'http://100.64.0.1:3001/',
        'ws://100.82.45.67:3001/api/v1/events',
        'https://100.127.255.254:8443/',
        'http://[::ffff:100.100.100.100]:3001/',
        'http://[fd7a:115c:a1e0::1]:3001/',
        'https://[fc00::1]:8443/',
        'https://[fdff:ffff::1]/',
      ]) {
        expect(shouldBypassProxy(Uri.parse(tailnet)), isTrue, reason: tailnet);
      }

      for (final nonCgnat in [
        'https://100.63.255.255/',
        'https://100.128.0.1/',
        'https://[fbff::1]/',
        'https://[fe00::1]/',
      ]) {
        expect(shouldBypassProxy(Uri.parse(nonCgnat)), isFalse, reason: nonCgnat);
      }
    });
  });

  group('shouldBypassProxy：noProxy 規則解析', () {
    test('* 萬用字元繞過所有外部網址', () {
      expect(shouldBypassProxy(Uri.parse('https://github.com/'), noProxy: 'example.com, *'), isTrue);
    });

    test('網域後綴與前導點：example.com 與 .example.com 匹配自身與子網域，不誤中 myexample.com', () {
      for (final rule in ['example.com', '.example.com', ' .EXAMPLE.COM ']) {
        expect(shouldBypassProxy(Uri.parse('https://example.com/a'), noProxy: rule), isTrue, reason: rule);
        expect(shouldBypassProxy(Uri.parse('https://api.example.com/a'), noProxy: rule), isTrue, reason: rule);
        expect(shouldBypassProxy(Uri.parse('https://a.b.example.com./a'), noProxy: rule), isTrue, reason: rule);
        expect(shouldBypassProxy(Uri.parse('https://myexample.com/a'), noProxy: rule), isFalse, reason: rule);
        expect(shouldBypassProxy(Uri.parse('https://badexample.com/a'), noProxy: rule), isFalse, reason: rule);
      }
    });

    test('萬用字元樣式（*.internal.example.com、198.51.100.*）', () {
      const noProxy = '*.internal.example.com, 198.51.100.*';
      expect(shouldBypassProxy(Uri.parse('https://api.internal.example.com/'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('https://a.b.internal.example.com/'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('https://internal.example.com/'), noProxy: noProxy), isFalse);
      expect(shouldBypassProxy(Uri.parse('https://myinternal.example.com/'), noProxy: noProxy), isFalse);
      expect(shouldBypassProxy(Uri.parse('http://198.51.100.42:8080/'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('http://198.51.101.42:8080/'), noProxy: noProxy), isFalse);
    });

    test('IPv4 與 IPv6 CIDR（逐位元組比對，不受 32 位元位移限制影響）', () {
      const noProxy = '203.0.113.0/24, 198.51.100.128/25, 2001:db8::/32, [2001:db9:abcd:ef00::]/56';
      expect(shouldBypassProxy(Uri.parse('https://203.0.113.1/'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('https://203.0.113.254/'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('https://203.0.114.1/'), noProxy: noProxy), isFalse);
      expect(shouldBypassProxy(Uri.parse('https://198.51.100.200/'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('https://198.51.100.127/'), noProxy: noProxy), isFalse);
      expect(shouldBypassProxy(Uri.parse('https://[2001:db8:1234::1]/'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('https://[2001:db9::1]/'), noProxy: noProxy), isFalse);
      expect(shouldBypassProxy(Uri.parse('https://[2001:db9:abcd:ef00::1]/'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('https://[2001:db9:abcd:ef99::1]/'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('https://[2001:db9:abcd:ee99::1]/'), noProxy: noProxy), isFalse);
      expect(
        shouldBypassProxy(
          Uri.parse('https://[2001:db8:abcd:ef00:ffff:ffff:ffff:ffff]/'),
          noProxy: '2001:db8:abcd:ef00::/64',
        ),
        isTrue,
      );
      expect(
        shouldBypassProxy(Uri.parse('https://[2001:db8:abcd:ef01::1]/'), noProxy: '2001:db8:abcd:ef00::/64'),
        isFalse,
      );
    });

    test('指定埠號的規則（網域、IPv4 與方括號 IPv6，含預設埠 80／443 與 ws／wss）', () {
      const noProxy =
          'example.com:8080, secure.example.com:443, plain.example.com:80, '
          '203.0.113.10:9000, [2001:db8::2]:8443';
      expect(shouldBypassProxy(Uri.parse('http://example.com:8080/api'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('http://sub.example.com:8080/api'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('http://example.com:9090/api'), noProxy: noProxy), isFalse);
      expect(shouldBypassProxy(Uri.parse('http://example.com/api'), noProxy: noProxy), isFalse);
      expect(shouldBypassProxy(Uri.parse('https://secure.example.com/api'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('wss://secure.example.com/events'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('http://secure.example.com/api'), noProxy: noProxy), isFalse);
      expect(shouldBypassProxy(Uri.parse('ws://plain.example.com/events'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('http://203.0.113.10:9000/'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('http://203.0.113.10:9001/'), noProxy: noProxy), isFalse);
      expect(shouldBypassProxy(Uri.parse('https://[2001:db8::2]:8443/'), noProxy: noProxy), isTrue);
      expect(shouldBypassProxy(Uri.parse('https://[2001:db8::2]:9443/'), noProxy: noProxy), isFalse);
      // 不帶埠號的純 IPv6 字面值（含縮寫差異）仍能匹配。
      expect(shouldBypassProxy(Uri.parse('https://[2001:db8::9]:8443/'), noProxy: '2001:0db8:0:0:0:0:0:9'), isTrue);
    });
  });

  group('resolveProxyForUri：環境變數、協定分流與格式轉換', () {
    test('http／ws 與 https／wss 各自讀取對應代理並回退至 ALL_PROXY，支援 Windows 混合大小寫鍵名', () {
      const env = {'http_proxy': 'http://127.0.0.1:7890', 'HTTPS_PROXY': 'http://127.0.0.1:7891'};
      expect(resolveProxyForUri(Uri.parse('http://tap.example.com/api'), env), 'PROXY 127.0.0.1:7890');
      expect(resolveProxyForUri(Uri.parse('ws://tap.example.com/api/v1/events'), env), 'PROXY 127.0.0.1:7890');
      expect(resolveProxyForUri(Uri.parse('https://tap.example.com/api'), env), 'PROXY 127.0.0.1:7891');
      expect(resolveProxyForUri(Uri.parse('wss://tap.example.com/api/v1/events'), env), 'PROXY 127.0.0.1:7891');

      const fallbackEnv = {'All_Proxy': 'http://proxy.corp:3128', 'No_Proxy': 'internal.example.com'};
      expect(resolveProxyForUri(Uri.parse('https://github.com/'), fallbackEnv), 'PROXY proxy.corp:3128');
      expect(resolveProxyForUri(Uri.parse('wss://tap.example.com/events'), fallbackEnv), 'PROXY proxy.corp:3128');
      expect(resolveProxyForUri(Uri.parse('https://api.internal.example.com/'), fallbackEnv), 'DIRECT');
    });

    test('裸 host:port、預設埠補齊、帳號密碼與 IPv6 代理格式，以及 socks* 安全忽略', () {
      expect(
        resolveProxyForUri(Uri.parse('https://github.com/'), const {'HTTPS_PROXY': '127.0.0.1:7890'}),
        'PROXY 127.0.0.1:7890',
      );
      expect(
        resolveProxyForUri(Uri.parse('https://github.com/'), const {'HTTPS_PROXY': '[::1]:7890'}),
        'PROXY [::1]:7890',
      );
      expect(
        resolveProxyForUri(Uri.parse('http://example.com/'), const {'HTTP_PROXY': 'http://proxy.example.com'}),
        'PROXY proxy.example.com:80',
      );
      expect(
        resolveProxyForUri(Uri.parse('https://example.com/'), const {'HTTPS_PROXY': 'https://proxy.example.com'}),
        'PROXY proxy.example.com:443',
      );
      expect(
        resolveProxyForUri(Uri.parse('https://example.com/'), const {
          'HTTPS_PROXY': 'http://alice:s3cr3t@proxy.example.com:8080',
        }),
        'PROXY alice:s3cr3t@proxy.example.com:8080',
      );

      for (final unsupported in [
        '',
        '   ',
        'socks5://127.0.0.1:1080',
        'socks5h://127.0.0.1:1080',
        'socks4://127.0.0.1:1080',
        'socks://127.0.0.1:1080',
      ]) {
        expect(
          resolveProxyForUri(Uri.parse('https://github.com/'), {'ALL_PROXY': unsupported}),
          'DIRECT',
          reason: unsupported,
        );
      }
    });
  });

  group('dart:io 實連線驗證', () {
    test('HTTP_PROXY 指向關閉埠 1 時，本機 HTTP GET 與 WebSocket 握手均經 DIRECT 立即成功；外部網址仍走代理', () async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        if (request.uri.path == '/api/v1/events') {
          final socket = await WebSocketTransformer.upgrade(request);
          socket.add('hello-direct');
          await socket.close();
          return;
        }
        request.response
          ..statusCode = HttpStatus.ok
          ..write('direct-ok');
        await request.response.close();
      });

      const deadProxyEnv = {
        'HTTP_PROXY': 'http://127.0.0.1:1',
        'HTTPS_PROXY': 'http://127.0.0.1:1',
        'ALL_PROXY': 'http://127.0.0.1:1',
      };
      final client = HttpClient()..findProxy = (uri) => resolveProxyForUri(uri, deadProxyEnv);
      addTearDown(() => client.close(force: true));

      final request = await client.getUrl(Uri.parse('http://127.0.0.1:${server.port}/api/v1/info'));
      final response = await request.close();
      expect(response.statusCode, HttpStatus.ok);
      expect(await response.transform(utf8.decoder).join(), 'direct-ok');

      final ws = await WebSocket.connect('ws://127.0.0.1:${server.port}/api/v1/events', customClient: client);
      expect(await ws.first, 'hello-direct');
      await ws.close();

      // 同一套判斷對外部網址仍走設定的 HTTP_PROXY（指向本機假代理伺服器驗證實際送達代理）。
      final proxiedUrls = <String>[];
      final fakeProxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => fakeProxy.close(force: true));
      fakeProxy.listen((req) async {
        proxiedUrls.add(req.uri.toString());
        req.response
          ..statusCode = HttpStatus.ok
          ..write('via-proxy');
        await req.response.close();
      });

      final liveProxyEnv = {'HTTP_PROXY': 'http://127.0.0.1:${fakeProxy.port}'};
      final dualClient = HttpClient()..findProxy = (uri) => resolveProxyForUri(uri, liveProxyEnv);
      addTearDown(() => dualClient.close(force: true));

      final extReq = await dualClient.getUrl(Uri.parse('http://example.invalid/check'));
      final extRes = await extReq.close();
      expect(await extRes.transform(utf8.decoder).join(), 'via-proxy');
      expect(proxiedUrls, hasLength(1));

      final localReq = await dualClient.getUrl(Uri.parse('http://127.0.0.1:${server.port}/api/v1/info'));
      final localRes = await localReq.close();
      expect(await localRes.transform(utf8.decoder).join(), 'direct-ok');
      expect(proxiedUrls, hasLength(1));

      // 驗證 platform/native.dart 的 connectSocket 與 createHttpClient 實連線與 runWithClient 相容性。
      final tapSocket = await connectSocket('ws://127.0.0.1:${server.port}/api/v1/events', const Duration(seconds: 5));
      expect(await tapSocket.messages.first, 'hello-direct');
      await tapSocket.close();

      final httpClient = createHttpClient();
      addTearDown(httpClient.close);
      final httpRes = await httpClient.get(Uri.parse('http://127.0.0.1:${server.port}/api/v1/info'));
      expect(httpRes.body, 'direct-ok');

      // createHttpClient 在 http.runWithClient 內仍沿用測試替身（不破壞既有預覽與下載測試）。
      final mocked = await http.runWithClient(
        () async => (await createHttpClient().get(Uri.parse('https://example.com/x'))).body,
        () => MockClient((_) async => http.Response('mock-ok', 200)),
      );
      expect(mocked, 'mock-ok');
    });
  });
}
