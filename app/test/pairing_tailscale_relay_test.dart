import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/pages/login.dart';
import 'package:tap_code/pages/qr_scan.dart';
import 'package:tap_code/pages/settings/pool_invite.dart';
import 'package:tap_code/ui/dark_screen.dart';
import 'package:tap_code/ui/pairing_code_boxes.dart';

import 'login_test.dart' show wrap;
import 'settings_test.dart' show FakeApi, fakeInfo, open, tapText;

void main() {
  group('PairingCodeBoxes 八格配对码输入', () {
    testWidgets('小写输入自动转大写、忽略连字号与空白、粘贴一次填满 8 格', (tester) async {
      final ctl = TextEditingController();
      addTearDown(ctl.dispose);
      String? submitted;

      await tester.pumpWidget(
        wrap(
          Center(
            child: SizedBox(
              width: 380,
              child: PairingCodeBoxes(controller: ctl, onSubmitted: (val) => submitted = val),
            ),
          ),
          Brightness.light,
        ),
      );

      // 1. 小写且不带连字号输入
      await tester.enterText(find.bySemanticsLabel('配对码'), 'abcd2345');
      await tester.pump();
      expect(ctl.text, 'ABCD2345');
      for (final ch in ['A', 'B', 'C', 'D', '2', '3', '4', '5']) {
        expect(find.text(ch), findsOneWidget);
      }

      // 2. 粘贴含连字号、空格与超长字符时，自动清洗并截断为 8 位大写
      await tester.enterText(find.bySemanticsLabel('配对码'), ' wxyz - 6789 - extra ');
      await tester.pump();
      expect(ctl.text, 'WXYZ6789');

      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(submitted, 'WXYZ6789');
    });
  });

  group('QrScanPage 手动输入配对码跳转', () {
    testWidgets('全屏扫码页底部提供「手动输入配对码」，点击后关闭扫码并切入 8 格配对码输入', (tester) async {
      debugPairScanner = (ctx) => Navigator.of(ctx, rootNavigator: true).push(
        PageRouteBuilder(
          pageBuilder: (_, _, _) => DarkScreen(
            child: QrScanPage(camera: (_, _, _) => const ColoredBox(color: Color(0xFF000000))),
          ),
        ),
      );
      addTearDown(() => debugPairScanner = null);

      await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
      await tester.pumpAndSettle();

      await tester.tap(find.text('扫描二维码'));
      await tester.pumpAndSettle();
      expect(find.text('手动输入配对码'), findsOneWidget);

      await tester.tap(find.text('手动输入配对码'));
      await tester.pumpAndSettle();

      // 已自动跳转到「用配对码登录」并显示 8 格配对码输入框。
      expect(find.text('用配对码登录'), findsOneWidget);
      expect(find.byType(PairingCodeBoxes), findsOneWidget);
    });
  });

  group('Tailscale 在线机器按需选择与协议一键切换', () {
    testWidgets('点击「从 Tailscale 选择」读取在线机器、填入 IP:3001 并可一键切换 HTTPS 域名', (tester) async {
      final api = FakeApi();
      var tailscaleCalls = 0;
      api.extra = (method, path, body) {
        if (method == 'GET' && path == '/servers/tailscale-peers') {
          tailscaleCalls++;
          return {
            'state': 'ready',
            'peers': [
              {
                'name': 'Mac-Studio',
                'hostName': 'Mac-Studio',
                'os': 'macOS',
                'ipv4': '100.101.20.11',
                'dnsName': 'mac-studio.tail1a2b3c.ts.net',
                'defaultUrl': 'http://100.101.20.11:3001',
                'httpsUrl': 'https://mac-studio.tail1a2b3c.ts.net',
                'alreadyAdded': false,
              },
              {
                'name': 'linux-worker',
                'hostName': 'linux-worker',
                'os': 'linux',
                'ipv4': '100.101.20.10',
                'defaultUrl': 'http://100.101.20.10:3001',
                'alreadyAdded': true,
              },
            ],
          };
        }
        return null;
      };

      await tester.pumpWidget(
        wrap(
          SingleChildScrollView(
            child: PoolOutboundConnect(api: api, title: '连接远程执行内核', nextStep: '继续授权。', onConnected: (_) async {}),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();

      // 未点击前绝不自动调用 /servers/tailscale-peers。
      expect(tailscaleCalls, 0);

      await tester.tap(find.text('从 Tailscale 选择'));
      await tester.pumpAndSettle();
      expect(tailscaleCalls, 1);
      expect(find.text('Mac-Studio'), findsOneWidget);
      expect(find.text('linux-worker'), findsOneWidget);
      expect(find.text('已添加中转'), findsOneWidget);

      await tester.tap(find.text('Mac-Studio'));
      await tester.pumpAndSettle();

      final urlInput = tester.widget<EditableText>(
        find.descendant(of: find.bySemanticsLabel('远程内核网址'), matching: find.byType(EditableText)),
      );
      expect(urlInput.controller.text, 'http://100.101.20.11:3001');
      expect(find.text('改用 HTTPS 域名'), findsOneWidget);

      await tester.tap(find.text('改用 HTTPS 域名'));
      await tester.pumpAndSettle();
      expect(urlInput.controller.text, 'https://mac-studio.tail1a2b3c.ts.net');
      expect(find.text('改用 Tailscale IP:3001'), findsOneWidget);
    });
  });

  group('中转远程管理开关与中转维护页解锁', () {
    testWidgets('局域网访问页可切换「允许通过中转远程管理此内核」，中转目标开启后解锁软件更新页', (tester) async {
      var localRelayAdmin = false;
      final opened = await open(
        tester,
        desktop: true,
        section: SectionId.lan,
        extra: (method, path, body) => switch ((method, path)) {
          ('GET', '/info') => fakeInfo(capabilities: {'relayAdmin': localRelayAdmin}),
          ('GET', '/system/relay-admin') => {'enabled': localRelayAdmin, 'writable': true},
          ('PUT', '/system/relay-admin') => () {
            localRelayAdmin = (body as Map)['enabled'] == true;
            return {'enabled': localRelayAdmin, 'writable': true};
          }(),
          _ => null,
        },
      );
      opened.workspace.relayApi.extra = (method, path, body) => switch ((method, path)) {
        ('GET', '/info') => fakeInfo(capabilities: {'relayAdmin': true}),
        ('GET', '/system/update') => {
          'available': true,
          'canRestart': true,
          'channel': 'preview',
          'channels': const ['stable', 'preview'],
          'installed': {'version': 'pre-0.5.1', 'channel': 'preview'},
          'download': {'state': 'idle'},
        },
        _ => null,
      };
      addTearDown(opened.workspace.dispose);

      // 1. 本机「局域网访问」显示「允许通过中转远程管理此内核」并可开启。
      expect(find.text('允许通过中转远程管理此内核'), findsOneWidget);
      await tapText(tester, '允许通过中转远程管理此内核');
      await tester.pumpAndSettle();
      expect(localRelayAdmin, isTrue);

      // 2. 切换查看已开启 relayAdmin 的中转服务器「nas-01」并进入「版本与更新」页，更新频道与重启按钮已解锁。
      await tester.tap(find.bySemanticsLabel('查看哪台服务器的设置'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('nas-01'));
      await tester.pumpAndSettle();

      await tapText(tester, '版本与更新');
      await tester.tap(find.byKey(const ValueKey('update-tab:core')));
      await tester.pumpAndSettle();

      expect(find.text('中转连接仅可查看版本。请直接连接以管理执行内核。'), findsNothing);
      expect(find.text('更新频道与开发源'), findsOneWidget);
      expect(find.text('重启执行内核'), findsOneWidget);
    });
  });
}
