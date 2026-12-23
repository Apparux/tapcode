// 右側欄「终端」的附屬終端在連線出狀況時（對應網頁端 ShellsPanel.tsx 的 ShellTerminal）：
// - 斷線、還沒結束、也不在第一次連線：卡片上緣往下 8（框內）置中的「正在重新连接…」小膠囊（`.shell-hint`）。
// - 在另一台裝置的「设备」裡被斷開：卡片下面一列撐滿的文字按鈕「重新连接终端」，按了才重新連線（不自己重連）。
// - 別台拿著輸入權：「切换到这台」那張卡片排在終端卡片下面、左右置中（`.shell-view > .handoff` 是 `position: static`），
//   不疊在終端上（以前 App 畫在整塊的正中間，蓋住終端的內容）。
// - 後端回的錯誤：卡片下面一條淡紅底的紅字（`.shells-error.is-bar`），點了收起。
// 會話串流連一個假的 WebSocket 伺服器（照 test/link_pill_test.dart）。
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/handoff.dart' show Handoff;
import 'package:tap_code/pages/session/shells_panel.dart';
import 'package:tap_code/pages/session/terminal_view.dart' show TerminalStage;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

final _parent = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '跑一下测试',
  'agent': 'claude',
  'executable': 'claude',
  'createdAt': 1,
  'status': 'running',
});

final _shell = Session.fromJson({
  'id': 'sh1',
  'projectId': 'p1',
  'title': '终端 1',
  'agent': 'shell',
  'createdAt': 1,
  'status': 'running',
  'parent': 's1',
});

class _Space extends ServerSpace {
  _Space(String address) : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
    fake.answer = (method, path) => path.endsWith('/shells') ? [jsonDecode(jsonEncode(_shellJson))] : null;
    putShell(_shell);
  }

  final fake = FakeApi();

  @override
  Api get api => fake;
}

const _shellJson = {
  'id': 'sh1',
  'projectId': 'p1',
  'title': '终端 1',
  'agent': 'shell',
  'createdAt': 1,
  'status': 'running',
  'parent': 's1',
};

/// 假的會話串流：登入後照 [control] 給輸入權；[socket] 是最後接上的那一條。
class _Serve {
  late HttpServer server;
  final auths = <int>[];
  WebSocket? socket;
  Map<String, Object> control = const {'type': 'control', 'mine': true, 'occupied': true};
}

Future<_Serve> _serve(WidgetTester tester) async {
  final serve = _Serve();
  serve.server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
  serve.server.listen((request) async {
    final socket = await WebSocketTransformer.upgrade(request);
    serve.socket = socket;
    socket.listen((data) {
      if (data is! String) return;
      final message = jsonDecode(data) as Map<String, dynamic>;
      if (message['type'] != 'auth') return;
      socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 0}));
      socket.add(jsonEncode({'type': 'size', 'cols': 46, 'rows': 40}));
      socket.add(jsonEncode(serve.control));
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
  await tester.pump(const Duration(seconds: 11));
}

Widget _panel(ServerSpace space, {Brightness brightness = Brightness.light}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: true,
    child: ViewPrefs(
      data: const ViewPrefsData(uiSize: 13, chatSize: 14, enterSends: false, keybar: true, mascots: false),
      child: TapThemeScope(
        brightness: brightness,
        child: DefaultTextStyle.merge(
          style: const TextStyle(fontFamily: testSans, leadingDistribution: TextLeadingDistribution.even),
          child: child!,
        ),
      ),
    ),
  ),
  home: Builder(
    builder: (context) => ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: ShellsPanel(space: space, session: _parent, sheet: true),
    ),
  ),
);

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(402, 816);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  // 測試的 binding 讓 HttpClient 一律回 400：這裡要真的連假的伺服器。
  setUpAll(() => HttpOverrides.global = null);

  for (final brightness in Brightness.values) {
    testWidgets('在別台被斷開：卡片下面「重新连接终端」、卡片上方「正在重新连接…」，按了才接回（${brightness.name}）', (tester) async {
      _phone(tester);
      final semantics = tester.ensureSemantics();
      final serve = await _serve(tester);
      await tester.pumpWidget(_panel(_Space('http://127.0.0.1:${serve.server.port}'), brightness: brightness));
      // 第一次連線時不寫「正在连接会话…」（網頁端的附屬終端沒有這一條）。
      await tester.pump();
      expect(find.text('正在连接会话…'), findsNothing);
      await _settle(tester, () => serve.auths.isNotEmpty, reason: '串流沒連上');
      expect(find.text('重新连接终端'), findsNothing);
      expect(find.text('正在重新连接…'), findsNothing);

      await tester.runAsync(() async {
        serve.socket!.add(jsonEncode({'type': 'error', 'code': 'kicked', 'message': '这个页面已在另一台设备上断开'}));
        await serve.socket!.close();
      });
      await _settle(tester, () => find.text('重新连接终端').evaluate().isNotEmpty, reason: '被斷開之後沒有「重新连接终端」');
      final card = tester.getRect(find.byType(TerminalStage));
      // 撐滿一列（`.shell-view` 左右 6）、字靠左（內距 8），在卡片下面隔 6，--hit 高。
      final button = tester.getRect(find.bySemanticsLabel('重新连接终端'));
      expect(button.top - card.bottom, moreOrLessEquals(6, epsilon: 0.5));
      expect(button.left, moreOrLessEquals(card.left, epsilon: 0.5));
      expect(button.width, moreOrLessEquals(card.width, epsilon: 0.5));
      expect(button.height, moreOrLessEquals(34 * 13 / 14, epsilon: 0.1));
      expect(tester.getRect(find.text('重新连接终端')).left - button.left, moreOrLessEquals(8, epsilon: 0.5));
      // 斷線的提示：框內往下 8、左右置中，內距 2 10、細邊框 1，字 12u、行高 1.5。
      final hint = tester.getRect(find.ancestor(of: find.text('正在重新连接…'), matching: find.byType(Container)).first);
      expect(hint.top - card.top, moreOrLessEquals(9, epsilon: 0.5));
      expect(hint.center.dx, moreOrLessEquals(card.center.dx, epsilon: 0.5));
      expect(hint.height, moreOrLessEquals(12 * 13 / 14 * 1.5 + 6, epsilon: 0.6));
      // 不自己重連。
      await tester.pump(const Duration(seconds: 5));
      expect(serve.auths, hasLength(1));
      await expectLater(find.byType(ShellsPanel), matchesGoldenFile('goldens/shell_kicked_${brightness.name}.png'));

      await tester.tap(find.bySemanticsLabel('重新连接终端'));
      await _settle(tester, () => serve.auths.length >= 2, reason: '按下「重新连接终端」後沒有接回');
      expect(find.text('重新连接终端'), findsNothing);
      expect(find.text('正在重新连接…'), findsNothing);
      semantics.dispose();
      await _finish(tester, serve);
    });
  }

  testWidgets('別台拿著輸入權：「切换到这台」排在終端卡片下面、左右置中，不疊在終端上', (tester) async {
    _phone(tester);
    final serve = await _serve(tester);
    serve.control = const {'type': 'control', 'mine': false, 'occupied': true};
    await tester.pumpWidget(_panel(_Space('http://127.0.0.1:${serve.server.port}')));
    await _settle(tester, () => find.byType(Handoff).evaluate().isNotEmpty, reason: '別台拿著時沒有交接的卡片');
    // 卡片浮上來的動畫（340ms）走完再量。
    await tester.pump(const Duration(milliseconds: 400));
    final card = tester.getRect(find.byType(TerminalStage));
    final handoff = tester.getRect(find.byType(Handoff));
    expect(handoff.top - card.bottom, moreOrLessEquals(6, epsilon: 0.5));
    expect(handoff.width, moreOrLessEquals(card.width, epsilon: 0.5));
    final pill = tester.getRect(find.ancestor(of: find.text('输入权属于其他设备'), matching: find.byType(Container)).last);
    expect(pill.center.dx, moreOrLessEquals(card.center.dx, epsilon: 0.5));
    expect(handoff.height, moreOrLessEquals(pill.height, epsilon: 0.5));
    await _finish(tester, serve);
  });

  testWidgets('後端回的錯誤：卡片下面一條淡紅底的紅字，點了收起', (tester) async {
    _phone(tester);
    final serve = await _serve(tester);
    await tester.pumpWidget(_panel(_Space('http://127.0.0.1:${serve.server.port}')));
    await _settle(tester, () => serve.auths.isNotEmpty, reason: '串流沒連上');
    await tester.runAsync(() async {
      serve.socket!.add(jsonEncode({'type': 'error', 'code': 'busy', 'message': '终端忙，请稍后再试'}));
    });
    await _settle(tester, () => find.text('终端忙，请稍后再试').evaluate().isNotEmpty, reason: '錯誤沒有寫出來');
    final card = tester.getRect(find.byType(TerminalStage));
    final bar = tester.getRect(find.ancestor(of: find.text('终端忙，请稍后再试'), matching: find.byType(Container)).first);
    // 左右各多縮 8，內距 6 10。
    expect(bar.left - card.left, moreOrLessEquals(8, epsilon: 0.5));
    expect(card.right - bar.right, moreOrLessEquals(8, epsilon: 0.5));
    expect(bar.top - card.bottom, moreOrLessEquals(6, epsilon: 0.5));
    expect(tester.getRect(find.text('终端忙，请稍后再试')).left - bar.left, moreOrLessEquals(10, epsilon: 0.5));
    await tester.tap(find.text('终端忙，请稍后再试'));
    await tester.pump();
    expect(find.text('终端忙，请稍后再试'), findsNothing);
    // 別台用很寬的終端（照 PTY 的大小排、換成閱讀版）：附屬終端不浮出「电脑正在用 N 列全宽终端…」（網頁端沒有）。
    await tester.runAsync(() async => serve.socket!.add(jsonEncode({'type': 'size', 'cols': 200, 'rows': 40})));
    await _settle(tester, () => true);
    expect(find.textContaining('列全宽终端'), findsNothing);
    await _finish(tester, serve);
  });
}
