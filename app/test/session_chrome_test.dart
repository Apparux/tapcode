// 會話畫面的頂欄與輸入卡：
// - 手機上沒有對話／終端切換鍵時（終端、加進來的 CLI），切換鍵的位置是「新建会话」（square-pen 17、31.6 見方），「⋯」裡
//   不再列；有切換鍵的（Claude Code）照舊收在「⋯」裡（web/src/SessionView.tsx 的 `viewToggle || (mobile && 新建会话)`）。
// - 輸入卡「+」旁邊的「直接键入」（Composer.tsx 的 `terminalLike(agent)` 那一顆）：手機只有鍵盤圖示，電腦後面寫字；點了
//   直接鍵入。有對話紀錄的 CLI 沒有這一顆。
// - 電腦上打開會話、第一次能輸入時焦點放進輸入卡（SessionView.tsx 的 `autoFocus={visible && !touch && canInput}`，只一次）；
//   觸控不聚焦，藏起來的會話不聚焦。
// - 輸入卡跟狀態列隔 2（`.session-status` 的 margin-top；以前會話畫面另外又隔了 2，整張卡高了 2）。
// 數字照網頁端量的（app/tool/spec/measure.mjs 的 shell 情境；電腦版加 `CLICK=返回输入框 TAG=composer`）：
// 手機頂欄「新建会话」[305.3,5.7 31.6×31.6]、輸入卡 [6,768.9 390×73]、「+」
// [13,803.3]、「直接键入」[46.6,803.3 31.6×31.6]、狀態列 843.9；電腦（沒有會話欄時）輸入卡 88 高、「直接键入」高 28、
// 左右 8、圖示 16、隔 5，狀態列 824。截圖：手機 402×874、電腦 1280×860，淺色、深色（跟 shell-phone-*.png、
// shell-composer-desktop-*.png 比；電腦的網頁端參考圖左邊多一條 272 寬的會話欄；截圖不畫像素寵物，牠跟著真的時間動）。
// 會話串流連一個假的 WebSocket 伺服器（照 test/terminal_focus_test.dart），登入後就給輸入權。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/status_row.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(String address) : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
  }

  final fake = FakeApi();

  @override
  Api get api => fake;
}

Session _session(String agent) => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': agent == 'shell' ? 'web-app · 终端' : '跑一下测试，看看哪里有问题',
  'agent': agent,
  'executable': agent == 'shell' ? '/bin/bash' : agent,
  'createdAt': 1,
  'status': 'running',
  if (agent != 'shell') 'cli': {'state': 'idle', 'since': 1},
});

/// 假的會話串流：登入後就給輸入權，送一次終端的大小（144×52，網頁端量的時候電腦開著的那個終端）。`granted` 是給了幾次。
Future<({HttpServer server, List<int> granted})> _serve(WidgetTester tester) async {
  final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
  final granted = <int>[];
  server.listen((request) async {
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen((data) {
      if (data is! String) return;
      final message = jsonDecode(data) as Map<String, dynamic>;
      if (message['type'] != 'auth') return;
      socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 0}));
      socket.add(jsonEncode({'type': 'size', 'cols': 144, 'rows': 52}));
      socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
      granted.add(1);
    });
  });
  return (server: server, granted: granted);
}

/// 等串流連上、拿到輸入權，再多畫幾格（焦點、直接鍵入在畫完那一格之後才要）。
Future<void> _connect(WidgetTester tester, List<int> granted) async {
  for (var i = 0; i < 300 && granted.isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  expect(granted, isNotEmpty, reason: '串流沒連上');
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
}

Future<void> _finish(WidgetTester tester, HttpServer server) async {
  await tester.pumpWidget(const SizedBox());
  await tester.runAsync(() => server.close(force: true));
  // 會話串流的計時（連線逾時、重連）走完。
  await tester.pump(const Duration(seconds: 11));
}

/// 手機 402×874 或電腦 1280×860（滑鼠操作），1 倍。
void _size(WidgetTester tester, {required bool touch}) {
  tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _screen(
  ServerSpace space,
  Session session, {
  required bool touch,
  bool visible = true,
  Brightness brightness = Brightness.light,
  VoidCallback? onNew,
  bool mascots = true,
}) => MaterialApp(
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
        mascots: mascots,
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
    session: session,
    space: space,
    now: 10,
    waiting: 0,
    visible: visible,
    prefs: Prefs.memory({'swipeHinted': true}),
    onMenu: touch ? () {} : null,
    // 工作區只在手機上給「新建会话」。
    onNew: touch ? (onNew ?? () {}) : null,
    onMissing: (_) {},
  ),
);

Finder _label(String text) => find.bySemanticsLabel(text);

/// 輸入卡的輸入框有沒有焦點。
bool _composerFocused(WidgetTester tester) =>
    tester.widget<Composer>(find.byType(Composer, skipOffstage: false)).focusNode.hasPrimaryFocus;

void main() {
  // 測試的 binding 讓 HttpClient 一律回 400：這裡要真的連假的伺服器。
  setUpAll(() => HttpOverrides.global = null);

  testWidgets('連續壓縮輸出尚未停止就顯示進度，完成即收起', (tester) async {
    _size(tester, touch: true);
    final (:server, :granted) = await _serve(tester);
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '压缩测试',
      'agent': 'codex',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 1},
    });
    await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), session, touch: true, mascots: false));
    await _connect(tester, granted);
    final state = tester.state(find.byType(SessionScreen)) as dynamic;
    for (var i = 0; i < 6; i++) {
      state.terminal.write(
        Uint8List.fromList(utf8.encode('\x1b[2J\x1b[H• Compacting context (${i}s • esc to interrupt)')),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('正在压缩上下文，完成后将继续回复。'), findsOneWidget);
    state.terminal.write(Uint8List.fromList(utf8.encode('\x1b[2J\x1b[H• Working (0s • esc to interrupt)')));
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('正在压缩上下文，完成后将继续回复。'), findsNothing);
    await _finish(tester, server);
  });

  testWidgets('正文空白不成為整區點按目標，點空白仍收起鍵盤，真正按鈕保留語意', (tester) async {
    _size(tester, touch: true);
    final semantics = tester.ensureSemantics();
    final (:server, :granted) = await _serve(tester);
    await tester.pumpWidget(
      _screen(_Space('http://127.0.0.1:${server.port}'), _session('claude'), touch: true, mascots: false),
    );
    await _connect(tester, granted);
    final buttons = <SemanticsNode>[];
    void visit(SemanticsNode node) {
      if (node.getSemanticsData().hasAction(SemanticsAction.tap)) buttons.add(node);
      node.visitChildren((child) {
        visit(child);
        return true;
      });
    }

    visit(tester.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!);
    expect(buttons, isNotEmpty);
    expect(buttons.where((node) => node.rect.width > 300 && node.rect.height > 300), isEmpty);
    final composer = tester.widget<Composer>(find.byType(Composer));
    composer.focusNode.requestFocus();
    await tester.pump();
    expect(_composerFocused(tester), isTrue);
    await tester.tapAt(const Offset(200, 250));
    await tester.pump();
    expect(_composerFocused(tester), isFalse);
    semantics.dispose();
    await _finish(tester, server);
  });

  group('A5 頂欄的「新建会话」', () {
    testWidgets('手機的終端會話：切換鍵的位置是「新建会话」，點了在同一個專案、同一個 CLI 新建；「⋯」裡不再列', (tester) async {
      _size(tester, touch: true);
      final (:server, :granted) = await _serve(tester);
      var created = 0;
      await tester.pumpWidget(
        _screen(_Space('http://127.0.0.1:${server.port}'), _session('shell'), touch: true, onNew: () => created++),
      );
      await _connect(tester, granted);
      // shell-phone-light.txt：button.icon-button [305.3,5.7 31.6×31.6] aria="新建会话"，後面是右側欄與「⋯」。
      expect(
        tester.getRect(_label('新建会话')),
        rectMoreOrLessEquals(const Rect.fromLTWH(305.3, 5.7, 31.6, 31.6), epsilon: 0.2),
      );
      expect(tester.getRect(_label('打开右侧栏（详情、改动、文件、Git、终端）')).left, closeTo(336.9, 0.2));
      expect(_label('显示方式'), findsNothing);
      await tester.tap(_label('新建会话'));
      await tester.pump();
      expect(created, 1);
      await tester.tap(_label('更多操作'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('复制终端输出'), findsOneWidget);
      expect(find.text('新建会话'), findsNothing, reason: '頂欄已經有了，「⋯」裡不再列');
      await _finish(tester, server);
    });

    testWidgets('手機的 Claude Code：頂欄照舊是對話／終端的切換，「新建会话」在「⋯」裡', (tester) async {
      _size(tester, touch: true);
      final (:server, :granted) = await _serve(tester);
      var created = 0;
      await tester.pumpWidget(
        _screen(_Space('http://127.0.0.1:${server.port}'), _session('claude'), touch: true, onNew: () => created++),
      );
      await _connect(tester, granted);
      expect(_label('显示方式'), findsOneWidget);
      expect(_label('新建会话'), findsNothing);
      await tester.tap(_label('更多操作'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('新建会话'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(created, 1);
      await _finish(tester, server);
    });
  });

  group('A6 輸入卡的「直接键入」', () {
    testWidgets('手機的終端會話：「+」旁邊一顆鍵盤圖示（31.6 見方、圖示 16），點了直接鍵入；Claude Code 沒有', (tester) async {
      _size(tester, touch: true);
      final (:server, :granted) = await _serve(tester);
      await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), _session('shell'), touch: true));
      await _connect(tester, granted);
      final add = tester.getRect(_label('更多输入方式'));
      final direct = tester.getRect(_label('直接键入'));
      // `.composer-tools` 的間距 2：「+」[13,803.3]、「直接键入」[46.6,803.3 31.6×31.6]。
      expect(add.topLeft, offsetMoreOrLessEquals(const Offset(13, 803.3), epsilon: 0.2));
      expect(direct, rectMoreOrLessEquals(const Rect.fromLTWH(46.6, 803.3, 31.6, 31.6), epsilon: 0.2));
      expect(find.text('直接键入'), findsNothing, reason: '手機版只有圖示');
      await tester.tap(_label('直接键入'));
      await tester.pump();
      await tester.pump();
      // 直接鍵入：輸入卡藏起來，狀態列最左邊是按下的「直接键入」（點了返回輸入框）。
      expect(_label('返回输入框'), findsOneWidget);
      await _finish(tester, server);
    });

    testWidgets('Claude Code 的輸入卡沒有「直接键入」（收在「+」選單裡）', (tester) async {
      _size(tester, touch: true);
      final (:server, :granted) = await _serve(tester);
      await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), _session('claude'), touch: true));
      await _connect(tester, granted);
      expect(_label('更多输入方式'), findsOneWidget);
      expect(_label('直接键入'), findsNothing);
      await _finish(tester, server);
    });

    testWidgets('電腦：「直接键入」後面寫字（28 高、左右 8、圖示 16、隔 5、字 12.5），點了回到直接鍵入', (tester) async {
      _size(tester, touch: false);
      final (:server, :granted) = await _serve(tester);
      await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), _session('shell'), touch: false));
      await _connect(tester, granted);
      // 電腦上的終端會話拿到輸入權就直接鍵入：按狀態列的「直接键入」回到輸入卡。
      await tester.tap(_label('返回输入框'));
      await tester.pump();
      await tester.pump();
      final add = tester.getRect(_label('更多输入方式'));
      final direct = tester.getRect(_label('直接键入'));
      final text = tester.getRect(find.text('直接键入'));
      // 網頁端（shell-composer-desktop-light.txt）：「+」28×28，「直接键入」[327,783 89×28]、圖示 [335,789 16×16]、
      // 字 [356, 12.5px/18.75]。字寬跟著字型（網頁端量的是系統字），位置照左緣比。
      expect([add.width, add.height], [closeTo(28, 0.1), closeTo(28, 0.1)]);
      expect(direct.left - add.right, closeTo(2, 0.1));
      expect(direct.top, closeTo(add.top, 0.1));
      expect(direct.height, closeTo(28, 0.1));
      expect(text.left - direct.left, closeTo(8 + 16 + 5, 0.2));
      expect(direct.right - text.right, closeTo(8, 0.2));
      // 行高 18.75（Flutter 的行高取整數：觸控單位 17 再放大 14/13）。
      expect(text.height, closeTo(18.75, 0.5));
      await tester.tap(_label('直接键入'));
      await tester.pump();
      await tester.pump();
      expect(_label('返回输入框'), findsOneWidget);
      await _finish(tester, server);
    });
  });

  group('輸入卡與狀態列', () {
    testWidgets('手機：輸入卡 [6,768.9 390×73]，跟狀態列隔 2（狀態列從 843.9 起）', (tester) async {
      _size(tester, touch: true);
      final (:server, :granted) = await _serve(tester);
      await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), _session('shell'), touch: true));
      await _connect(tester, granted);
      final card = tester.getRect(find.byType(Composer));
      expect(card, rectMoreOrLessEquals(const Rect.fromLTWH(6, 768.9, 390, 73), epsilon: 0.2));
      // StatusRow 的範圍含上面 2 的外距：內容從 843.9 起、24.14 高。
      final status = tester.getRect(find.byType(StatusRow));
      expect(status.top - card.bottom, closeTo(0, 0.1));
      expect(status.top + 2, closeTo(843.9, 0.2));
      expect(status.height, closeTo(2 + 26 * 13 / 14, 0.1));
      await _finish(tester, server);
    });

    testWidgets('電腦：輸入卡 88 高，跟狀態列隔 2（狀態列 26 高、離底 10）', (tester) async {
      _size(tester, touch: false);
      final (:server, :granted) = await _serve(tester);
      await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), _session('shell'), touch: false));
      await _connect(tester, granted);
      await tester.tap(_label('返回输入框'));
      await tester.pump();
      await tester.pump();
      final card = tester.getRect(find.byType(Composer));
      final status = tester.getRect(find.byType(StatusRow));
      // 網頁端：div.composer [288,734 976×88]、div.session-status [288,824 976×26]（底下 10 是 `.dock` 的內距）。
      expect(card.height, closeTo(88, 0.3));
      expect(card.top, closeTo(734, 0.3));
      expect(status.top + 2, closeTo(824, 0.3));
      expect(status.bottom, closeTo(850, 0.3));
      await _finish(tester, server);
    });

    for (final brightness in Brightness.values) {
      testWidgets('截圖：手機的終端會話（${brightness.name}）', (tester) async {
        _size(tester, touch: true);
        final (:server, :granted) = await _serve(tester);
        // 不畫像素寵物：牠的動作跟著真的時間走，截圖會隨負載不同（網頁端的參考圖裡有）。
        await tester.pumpWidget(
          _screen(
            _Space('http://127.0.0.1:${server.port}'),
            _session('shell'),
            touch: true,
            brightness: brightness,
            mascots: false,
          ),
        );
        await _connect(tester, granted);
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/shell_phone_${brightness.name}.png'));
        await _finish(tester, server);
      });

      testWidgets('截圖：電腦的終端會話回到輸入卡（${brightness.name}）', (tester) async {
        _size(tester, touch: false);
        final (:server, :granted) = await _serve(tester);
        await tester.pumpWidget(
          _screen(
            _Space('http://127.0.0.1:${server.port}'),
            _session('shell'),
            touch: false,
            brightness: brightness,
            mascots: false,
          ),
        );
        await _connect(tester, granted);
        await tester.tap(_label('返回输入框'));
        await tester.pump();
        // 輸入卡拿到焦點：紫色的外框淡入（200ms）。
        await tester.pump(const Duration(milliseconds: 300));
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/shell_composer_desktop_${brightness.name}.png'),
        );
        await _finish(tester, server);
      });
    }
  });

  group('A7 電腦上打開會話時輸入卡自動聚焦', () {
    testWidgets('第一次能輸入時焦點在輸入卡；之後點掉、切走再回來不再搶', (tester) async {
      _size(tester, touch: false);
      final (:server, :granted) = await _serve(tester);
      final space = _Space('http://127.0.0.1:${server.port}');
      await tester.pumpWidget(_screen(space, _session('claude'), touch: false));
      await _connect(tester, granted);
      expect(_composerFocused(tester), isTrue);
      // 點掉之後（焦點去了別處）切走再回來：同一個會話畫面只聚焦一次（網頁端 Composer 的 focused.current）。
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      expect(_composerFocused(tester), isFalse);
      await tester.pumpWidget(_screen(space, _session('claude'), touch: false, visible: false));
      await tester.pump();
      await tester.pumpWidget(_screen(space, _session('claude'), touch: false));
      await tester.pump();
      await tester.pump();
      expect(_composerFocused(tester), isFalse);
      await _finish(tester, server);
    });

    testWidgets('藏起來的會話拿到輸入權不聚焦；換到眼前才聚焦', (tester) async {
      _size(tester, touch: false);
      final (:server, :granted) = await _serve(tester);
      final space = _Space('http://127.0.0.1:${server.port}');
      await tester.pumpWidget(_screen(space, _session('claude'), touch: false, visible: false));
      await _connect(tester, granted);
      expect(_composerFocused(tester), isFalse);
      await tester.pumpWidget(_screen(space, _session('claude'), touch: false));
      await tester.pump();
      await tester.pump();
      expect(_composerFocused(tester), isTrue);
      await _finish(tester, server);
    });

    testWidgets('觸控的裝置不聚焦（免得鍵盤蓋住輸出）', (tester) async {
      _size(tester, touch: true);
      final (:server, :granted) = await _serve(tester);
      await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), _session('claude'), touch: true));
      await _connect(tester, granted);
      expect(_composerFocused(tester), isFalse);
      await _finish(tester, server);
    });

    testWidgets('電腦的終端會話：直接鍵入，焦點在終端（輸入卡藏著，不搶）', (tester) async {
      _size(tester, touch: false);
      final (:server, :granted) = await _serve(tester);
      await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), _session('shell'), touch: false));
      await _connect(tester, granted);
      expect(_composerFocused(tester), isFalse);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'terminal');
      await _finish(tester, server);
    });

    testWidgets('右上角更多選單的「强制重载终端」會以 after=0 重拉完整回放並清空舊緩衝', (tester) async {
      _size(tester, touch: false);
      final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
      final auths = <Map<String, dynamic>>[];
      Uint8List outputFrame(int seq, String text) {
        final data = utf8.encode(text);
        final out = Uint8List(9 + data.length);
        out[0] = 0x11;
        ByteData.sublistView(out, 1, 9)
          ..setUint32(0, seq ~/ 0x100000000)
          ..setUint32(4, seq & 0xffffffff);
        out.setRange(9, out.length, data);
        return out;
      }

      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.listen((data) {
          if (data is! String) return;
          final message = jsonDecode(data) as Map<String, dynamic>;
          if (message['type'] != 'auth') return;
          final round = auths.length;
          auths.add(message);
          socket
            ..add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'r$round', 'latest': 1}))
            ..add(outputFrame(1, round == 0 ? 'stale-line\r\n' : 'clean-reloaded\r\n'))
            ..add(jsonEncode({'type': 'size', 'cols': 120, 'rows': 40}))
            ..add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}))
            ..add(jsonEncode({'type': 'status', 'status': 'running'}));
        });
      });

      await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), _session('agy'), touch: false));
      for (var i = 0; i < 200 && auths.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      await tester.pump(const Duration(milliseconds: 50));
      // 切換至終端視圖以直接驗證終端畫面內容（頂欄切換為圖示按鈕，以語意名稱定位）。
      await tester.tap(_label('终端'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final term = tester.widget<TerminalStage>(find.byType(TerminalStage)).terminal;
      expect(term.text(), contains('stale-line'));

      await tester.tap(_label('更多操作'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('强制重载终端'), findsOneWidget);
      await tester.tap(find.text('强制重载终端'));
      for (var i = 0; i < 200 && auths.length < 2; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(auths, hasLength(2));
      expect(auths[1]['after'], 0);
      expect(auths[1].containsKey('tail'), isFalse);
      expect(term.text(), isNot(contains('stale-line')));
      expect(term.text(), contains('clean-reloaded'));
      expect(find.text('已重载终端'), findsOneWidget);
      await _finish(tester, server);
    });
  });
}
