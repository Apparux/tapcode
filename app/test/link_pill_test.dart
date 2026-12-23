// 會話串流中斷時的提示（對應網頁端 SessionView.tsx 的 `.link-pill` 與頂欄的 `.link-dot`）：
// - 在另一台裝置的「设备」裡被斷開：對話上方正中間浮出「这个页面已在另一台设备上断开」與「重新连接」，頂欄的連線點是紅點、
//   名稱「已断开」；按「重新连接」接回來，提示收起，連線點「已连接」。以前 App 只在輸入框寫「按上面的「重新连接」接回来」，
//   卻沒有那顆鈕；連線點照工作區的事件連線，仍是綠點。
// - 斷線：4 秒內不浮出（短暫重連時不閃），超過 4 秒浮出「连接已断开，正在重试」與「立即重连」，連線點「重新连接中」；按下
//   後立即重新接上，連上後提示收起。
// 位置與大小照網頁端量的（kicked、offline 情境，手機 402×874）：被斷開的那一條
// div.link-pill [59,66 284×36]、字 [94,75.3 168×17.4] 11.6071/17.4107、按鈕 26 高；斷線的那一條 [83,66 236×36]、「立即重连」
// [246,71 68×26]。截圖：手機淺色、深色（被斷開）、電腦淺色（斷線），跟網頁端的 kicked-*、offline-* 比。
// 會話串流連一個假的 WebSocket 伺服器（照 test/session_chrome_test.dart）。
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/link_pill.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/topbar.dart' show Topbar;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(String address) : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
  }

  final fake = FakeApi();

  @override
  Api get api => fake;
}

final _session = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '跑一下测试，看看哪里有问题',
  'agent': 'claude',
  'executable': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

/// 假的會話串流：登入後就給輸入權。[refuse] 打開時新的連線一律回 503（網路中斷）；[socket] 是最後接上的那一條。
class _Serve {
  late HttpServer server;
  final auths = <int>[];
  WebSocket? socket;
  var refuse = false;
}

Future<_Serve> _serve(WidgetTester tester) async {
  final serve = _Serve();
  serve.server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
  serve.server.listen((request) async {
    if (serve.refuse) {
      request.response.statusCode = 503;
      await request.response.close();
      return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    serve.socket = socket;
    socket.listen((data) {
      if (data is! String) return;
      final message = jsonDecode(data) as Map<String, dynamic>;
      if (message['type'] != 'auth') return;
      socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 0}));
      socket.add(jsonEncode({'type': 'size', 'cols': 62, 'rows': 46}));
      socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
      serve.auths.add(1);
    });
  });
  return serve;
}

/// 讓真的網路走一陣子（連線、斷線），每一步畫一格，直到 [done]。
Future<void> _settle(WidgetTester tester, bool Function() done, {String reason = ''}) async {
  for (var i = 0; i < 300 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  expect(done(), isTrue, reason: reason);
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
}

Future<void> _finish(WidgetTester tester, _Serve serve) async {
  await tester.pumpWidget(const SizedBox());
  await tester.runAsync(() => serve.server.close(force: true));
  // 會話串流的計時（連線逾時、重連）走完。
  await tester.pump(const Duration(seconds: 11));
}

void _size(WidgetTester tester, {required bool touch}) {
  tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _screen(ServerSpace space, {required bool touch, Brightness brightness = Brightness.light}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: touch,
    child: ViewPrefs(
      data: ViewPrefsData(
        uiSize: touch ? 13 : 14,
        chatSize: touch ? 14 : 15,
        enterSends: !touch,
        keybar: touch,
        mascots: false,
      ),
      child: TapThemeScope(
        brightness: brightness,
        child: DefaultTextStyle.merge(
          style: const TextStyle(fontFamily: testSans),
          child: child!,
        ),
      ),
    ),
  ),
  home: SessionScreen(
    session: _session,
    space: space,
    now: 10,
    waiting: 0,
    visible: true,
    prefs: Prefs.memory({'swipeHinted': true}),
    onMenu: touch ? () {} : null,
    onNew: touch ? () {} : null,
    onMissing: (_) {},
  ),
);

Finder get _pill => find.byType(LinkPill);

void main() {
  // 測試的 binding 讓 HttpClient 一律回 400：這裡要真的連假的伺服器。
  setUpAll(() => HttpOverrides.global = null);

  for (final brightness in lightOnly) {
    testWidgets('在別台被斷開：浮出「重新连接」，按下後接回（手機，${brightness.name}）', (tester) async {
      _size(tester, touch: true);
      final semantics = tester.ensureSemantics();
      final serve = await _serve(tester);
      await tester.pumpWidget(
        _screen(_Space('http://127.0.0.1:${serve.server.port}'), touch: true, brightness: brightness),
      );
      await _settle(tester, () => serve.auths.isNotEmpty, reason: '串流沒連上');
      expect(_pill, findsNothing);
      expect(find.bySemanticsLabel('已连接'), findsWidgets);

      // 另一台在「设备」裡斷開這一頁：後端送 kicked 再關掉連線，這一頁不會自己重連。
      await tester.runAsync(() async {
        serve.socket!.add(jsonEncode({'type': 'error', 'code': 'kicked', 'message': '这个页面已在另一台设备上断开'}));
        await serve.socket!.close();
      });
      await _settle(tester, () => _pill.evaluate().isNotEmpty, reason: '被斷開之後沒有浮出提示');
      // 出現的動畫（menu-in 200 毫秒）走完再量。
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('这个页面已在另一台设备上断开'), findsOneWidget);
      expect(find.bySemanticsLabel('已断开'), findsOneWidget);
      // 位置：舞台上緣 22（頂欄 44 下面）、左右置中；字從左框往內 1 + 12 + 14 + 8。
      final box = tester.getRect(find.descendant(of: _pill, matching: find.byType(Container)).first);
      expect(box.top, moreOrLessEquals(66, epsilon: 0.5));
      expect(box.height, moreOrLessEquals(36, epsilon: 0.5));
      expect(box.center.dx, moreOrLessEquals(201, epsilon: 0.5));
      final text = tester.getRect(find.text('这个页面已在另一台设备上断开'));
      expect(text.left - box.left, moreOrLessEquals(35, epsilon: 0.5));
      expect(text.height, moreOrLessEquals(17.4107, epsilon: 0.6));
      final button = tester.getRect(find.bySemanticsLabel('重新连接'));
      expect(button.height, moreOrLessEquals(26, epsilon: 0.5));
      expect(box.right - button.right, moreOrLessEquals(5, epsilon: 0.5));
      // 斷開後不自動重連：等過重連的間隔仍只有一次登入。
      await tester.pump(const Duration(seconds: 5));
      expect(serve.auths, hasLength(1));
      await tester.pump(const Duration(milliseconds: 300));
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/link_pill_kicked_phone_${brightness.name}.png'),
      );

      await tester.tap(find.bySemanticsLabel('重新连接'));
      await _settle(tester, () => serve.auths.length >= 2, reason: '按下「重新连接」後沒有接回');
      expect(_pill, findsNothing);
      expect(find.bySemanticsLabel('已连接'), findsWidgets);
      semantics.dispose();
      await _finish(tester, serve);
    });
  }

  testWidgets('斷線超過 4 秒才浮出「连接已断开，正在重试」，按「立即重连」接回來（電腦）', (tester) async {
    _size(tester, touch: false);
    final semantics = tester.ensureSemantics();
    final serve = await _serve(tester);
    await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${serve.server.port}'), touch: false));
    await _settle(tester, () => serve.auths.isNotEmpty, reason: '串流沒連上');

    // 網路中斷：現在這一條關掉，之後的連線都連不上。
    serve.refuse = true;
    await tester.runAsync(() => serve.socket!.close());
    await _settle(tester, () => find.bySemanticsLabel('重新连接中').evaluate().isNotEmpty, reason: '斷線後連線點沒變');
    expect(_pill, findsNothing);
    await tester.pump(const Duration(seconds: 3));
    expect(_pill, findsNothing, reason: '4 秒內不浮出');
    await tester.pump(const Duration(milliseconds: 1200));
    expect(find.text('连接已断开，正在重试'), findsOneWidget);
    expect(find.bySemanticsLabel('立即重连'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    // 電腦（網頁端量的 div.link-pill [651,68 250×36]，會話區從標籤列下面的 46 起）：離頂欄下緣 22、高 36，照 CSS 像素
    // （這裡沒有標籤列，頂欄是手機的那一種）。
    final box = tester.getRect(find.descendant(of: _pill, matching: find.byType(Container)).first);
    expect(box.top - tester.getRect(find.byType(Topbar)).bottom, moreOrLessEquals(22, epsilon: 0.6));
    expect(box.height, moreOrLessEquals(36, epsilon: 0.6));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/link_pill_offline_desktop_light.png'));

    serve.refuse = false;
    await tester.tap(find.bySemanticsLabel('立即重连'));
    await _settle(tester, () => serve.auths.length >= 2, reason: '按下「立即重连」後沒有接回');
    expect(_pill, findsNothing);
    expect(find.bySemanticsLabel('已连接'), findsWidgets);
    semantics.dispose();
    await _finish(tester, serve);
  });
}
