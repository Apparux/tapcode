// 後端重啟停掉的會話（state/restarts.dart、pages/sidebar.dart 的 RestartNote、session_screen.dart 的 EndedCard）：
// - 算出這次重啟停掉、接得回原來對話的會話；按叉這台不再提示這一次的；沒恢復成時寫原因（就算按過叉）。
// - 「全部恢复」送 POST /sessions/batch（restore），請求期間按鈕寫「正在恢复…」、叉按不下；部分失敗寫「N 个没有恢复：…」。
// - 會話欄最上面那一塊、結束卡片的「全部恢复（N 个）」照網頁端量的數字比（app/tool/spec/measure.mjs 的 restart、
//   restart-ended 情境，手機 402×874；另開的測試後端，三個 Claude Code 會話加一個終端被重啟停掉），淺色、深色截圖跟
//   restart-phone-*.png、restart-ended-phone-*.png 比。
import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/restarts.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show enabled, phone, wrap;
import 'test_now.dart';

/// 這次啟動的時間（後端 /info 的 bootedAt）。
const boot = 1794479066035;

/// 不連後端的 API：記下送了什麼；批次恢復照 [failing] 回沒恢復成的那幾個，[hold] 給了就等它完成才回，[error] 給了就丟出。
class _Api extends Api {
  _Api() : super('http://fake', 't');

  final sent = <(String, Object?)>[];
  final failing = <String, String>{};
  Completer<void>? hold;
  ApiError? error;

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    sent.add((path, body));
    if (hold != null) await hold!.future;
    if (error != null) throw error!;
    final ids = [for (final id in (body! as Map)['ids'] as List) id as String];
    final result = {
      'done': [
        for (final id in ids)
          if (!failing.containsKey(id)) id,
      ],
      'failed': [
        for (final id in ids)
          if (failing.containsKey(id)) {'id': id, 'error': failing[id]},
      ],
    };
    return jsonDecode(jsonEncode(result)) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => throw const ApiError('没有这个接口', 404);
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _Api fake;

  @override
  Api get api => fake;
}

int get _now => testNow;

Session _session(
  String id, {
  String agent = 'claude',
  String status = 'interrupted',
  int? interruptedAt = boot,
  int age = 4,
}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': agent == 'shell' ? 'web-app · 终端' : 'web-app · Claude Code',
  'agent': agent,
  'createdAt': _now - age * 60000,
  'status': status,
  if (agent != 'shell') 'topic': '跑一下测试，看看哪里有问题',
  'interruptedAt': ?interruptedAt,
});

/// 測試後端被重啟停掉的那一組：三個 Claude Code、一個終端（終端重開也只是新的殼層，不算）。
List<Session> stopped() => [
  _session('c1', age: 6),
  _session('sh', agent: 'shell', age: 5),
  _session('c2', age: 4),
  _session('c3', age: 3),
];

class _Workspace extends Workspace {
  _Workspace(List<Session> sessions) : super(Servers(MemoryStore())) {
    local
      ..capabilities = {'batch': true, 'history': true}
      ..loaded = true
      ..link = Link.online
      ..bootedAt = boot
      ..projects = [const Project(id: 'p1', name: 'web-app', path: '/srv/web-app')]
      ..sessions = sessions;
  }

  late final local = _Space(_Api());

  @override
  List<ServerSpace> get spaces => [local];

  @override
  List<ServerSpace> get relays => const [];
}

/// 手機：402×874 的畫面，左邊 340 寬的抽屜（跟 sidebar_test.dart 一樣的外框），會話欄拿著 [restarts] 算出來的提示。
Future<void> _showSidebar(
  WidgetTester tester,
  _Workspace workspace,
  Restarts restarts, {
  Brightness brightness = Brightness.light,
  String? activeId = 'c1',
}) async {
  await phone(tester);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: true,
        child: TapThemeScope(
          brightness: brightness,
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamily: testSans),
            child: child!,
          ),
        ),
      ),
      home: Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).sessionBg,
          child: Align(
            alignment: Alignment.topLeft,
            child: RepaintBoundary(
              key: const ValueKey('sidebar'),
              child: SizedBox(
                width: 340,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: TapTheme.colorsOf(context).bg,
                    border: Border(right: BorderSide(color: TapTheme.colorsOf(context).border)),
                  ),
                  child: ListenableBuilder(
                    listenable: restarts,
                    builder: (context, _) => Sidebar(
                      workspace: workspace,
                      activeId: activeId,
                      openIds: const {},
                      onSelect: (_) {},
                      onClose: () {},
                      onNew: (_) {},
                      onMissing: (_) {},
                      restart: restarts.promptOf(workspace.local, restarts.idsOf(workspace.local, activeId)),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

/// 結束卡片：402 寬的畫面最下面，左右留 6（網頁端的 .dock），底下留 6（量的時候鍵盤沒開、沒有 Home 指示條）；照會話畫面
/// 的輸入區放在不限高的 Column 裡。
Widget _endedCard({
  int restartCount = 3,
  bool restoringAll = false,
  String status = 'interrupted',
  VoidCallback? onRestoreAll,
}) => RepaintBoundary(
  key: const ValueKey('ended'),
  child: Builder(
    builder: (context) => ColoredBox(
      color: TapTheme.colorsOf(context).sessionBg,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              EndedCard(
                status: status,
                exitCode: null,
                agent: 'claude',
                queued: 0,
                label: '恢复这段对话',
                onRestore: () {},
                onNew: () {},
                restartCount: restartCount,
                restoringAll: restoringAll,
                onRestoreAll: onRestoreAll ?? () {},
              ),
            ],
          ),
        ),
      ),
    ),
  ),
);

void main() {
  group('Restarts', () {
    test('這次重啟停掉、接得回原來對話的才算；按叉這台不再提示這一次的', () {
      final workspace = _Workspace([
        ...stopped(),
        _session('old', interruptedAt: boot - 1000),
        _session('run', status: 'running', interruptedAt: null),
      ]);
      final prefs = Prefs.memory();
      final restarts = Restarts(prefs);
      final ids = restarts.idsOf(workspace.local, 'c1');
      expect(ids..sort(), ['c1', 'c2', 'c3']);
      expect(restarts.promptOf(workspace.local, ids)?.count, 3);
      // 舊的後端沒有啟動時間：認不出來。
      workspace.local.bootedAt = null;
      expect(restarts.idsOf(workspace.local, 'c1'), isEmpty);
      workspace.local.bootedAt = boot;
      restarts.dismiss(workspace.local);
      expect(prefs.restartDismissed, boot);
      expect(restarts.promptOf(workspace.local, ids), isNull);
      // 沒恢復成的原因照樣寫出來。
      restarts.error = '1 个没有恢复：会话已达上限';
      expect(restarts.promptOf(workspace.local, const [])?.error, '1 个没有恢复：会话已达上限');
    });

    test('全部恢复：送 restore 給後端，請求期間在忙；部分失敗寫原因，請求失敗寫錯誤', () async {
      final workspace = _Workspace(stopped());
      final api = workspace.local.fake;
      final restarts = Restarts(Prefs.memory());
      api.hold = Completer<void>();
      final done = restarts.restoreAll(workspace.local, ['c1', 'c2', 'c3']);
      expect(restarts.busy, isTrue);
      expect(restarts.promptOf(workspace.local, ['c1', 'c2', 'c3'])?.busy, isTrue);
      // 正在恢復時再按一次不重送。
      await restarts.restoreAll(workspace.local, ['c1', 'c2', 'c3']);
      api.failing['c2'] = '会话已达上限';
      api.hold!.complete();
      await done;
      // record 的相等對裡面的 Map 只比是不是同一個物件：拆出來比。
      expect([for (final (path, _) in api.sent) path], ['/sessions/batch']);
      expect(api.sent.single.$2, {
        'action': 'restore',
        'ids': ['c1', 'c2', 'c3'],
      });
      expect(restarts.busy, isFalse);
      expect(restarts.error, '1 个没有恢复：会话已达上限');
      api
        ..hold = null
        ..error = const ApiError('无法连接到服务器', 0);
      await restarts.restoreAll(workspace.local, ['c2']);
      expect(restarts.error, '无法连接到服务器');
      api
        ..error = null
        ..failing.clear();
      await restarts.restoreAll(workspace.local, ['c2']);
      expect(restarts.error, isNull);
    });
  });

  group('會話欄最上面那一塊', () {
    for (final brightness in lightOnly) {
      testWidgets('後端重啟過，3 个会话已停止（${brightness.name}）', (tester) async {
        final workspace = _Workspace(stopped());
        await _showSidebar(tester, workspace, Restarts(Prefs.memory()), brightness: brightness);
        expect(find.text('执行内核已重启，3 个会话已停止'), findsOneWidget);
        await expectLater(
          find.byKey(const ValueKey('sidebar')),
          matchesGoldenFile('goldens/restart_note_${brightness.name}.png'),
        );
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('位置照網頁端：在「会话」標題上面，307 寬、96.4 高；按鈕、叉的位置', (tester) async {
      final workspace = _Workspace(stopped());
      await _showSidebar(tester, workspace, Restarts(Prefs.memory()));
      // restart-phone-light.txt：那一塊 [16,108 307×96.4]，「全部恢复」[49,159.4 70×34]，叉 [292,114 26×26]，
      // 「会话」標題那一列在 214.4。
      // App 的抽屜裡會話欄 340 寬、右邊的線壓在內容上（網頁端的線佔 1，內容 339 寬）：整個清單寬 1，這一塊也寬 1。
      final note = tester.getRect(find.byType(RestartNote));
      expect(note.left, moreOrLessEquals(16 - 8, epsilon: 0.1), reason: '外距 8 算在元件裡');
      expect(note.width, moreOrLessEquals(307 + 16 + 1, epsilon: 0.1));
      expect(note.height, moreOrLessEquals(4 + 96.4 + 10, epsilon: 0.6));
      final button = tester.getRect(find.bySemanticsLabel('全部恢复'));
      expect(button.left, moreOrLessEquals(49, epsilon: 0.1));
      expect(button.height, moreOrLessEquals(34, epsilon: 0.1));
      expect(button.top - (note.top + 4), moreOrLessEquals(159.4 - 108, epsilon: 0.6));
      // 叉離那一塊的右緣 5（框 1、留白 4），上緣往上挪 4。
      final close = tester.getRect(find.bySemanticsLabel('不再提示'));
      expect(note.right - 8 - close.right, moreOrLessEquals(323 - 318, epsilon: 0.1));
      expect(close.top - (note.top + 4), moreOrLessEquals(114 - 108, epsilon: 0.1));
      expect(close.width, moreOrLessEquals(26, epsilon: 0.1));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('按「全部恢复」：寫「正在恢复…」、叉按不下；部分失敗換成紅色的原因（43 高），按叉收起', (tester) async {
      final workspace = _Workspace(stopped());
      final api = workspace.local.fake..hold = Completer<void>();
      final prefs = Prefs.memory();
      final restarts = Restarts(prefs);
      await _showSidebar(tester, workspace, restarts);
      await tester.tap(find.bySemanticsLabel('全部恢复'));
      await tester.pump();
      expect(find.text('正在恢复…'), findsOneWidget);
      expect(enabled(tester, '正在恢复…'), isFalse);
      expect(enabled(tester, '不再提示'), isFalse);
      await expectLater(
        find.byKey(const ValueKey('sidebar')),
        matchesGoldenFile('goldens/restart_note_busy_light.png'),
      );
      api.failing
        ..['c1'] = '会话已达上限'
        ..['c2'] = '会话已达上限';
      api.hold!.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('2 个没有恢复：会话已达上限'), findsOneWidget);
      expect(find.bySemanticsLabel('全部恢复'), findsNothing);
      // restart-fail-phone-light.txt：[16,108 307×43]。
      expect(tester.getRect(find.byType(RestartNote)).height, moreOrLessEquals(4 + 43 + 10, epsilon: 0.6));
      await expectLater(
        find.byKey(const ValueKey('sidebar')),
        matchesGoldenFile('goldens/restart_note_error_light.png'),
      );
      await tester.tap(find.bySemanticsLabel('不再提示'));
      await tester.pump();
      expect(find.byType(RestartNote), findsNothing);
      expect(prefs.restartDismissed, boot);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('沒有停掉的會話、按過叉：不提示', (tester) async {
      final workspace = _Workspace([_session('run', status: 'running', interruptedAt: null)]);
      await _showSidebar(tester, workspace, Restarts(Prefs.memory()), activeId: 'run');
      expect(find.byType(RestartNote), findsNothing);
      final again = _Workspace(stopped());
      await _showSidebar(tester, again, Restarts(Prefs.memory({'restartDismissed': boot})));
      expect(find.byType(RestartNote), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('結束卡片的「全部恢复（N 个）」', () {
    for (final brightness in lightOnly) {
      testWidgets('三個按鈕：恢复这段对话、全部恢复（3 个）、新会话（${brightness.name}）', (tester) async {
        await phone(tester);
        await tester.pumpWidget(wrap(_endedCard(), brightness));
        await tester.pump();
        await expectLater(
          find.byKey(const ValueKey('ended')),
          matchesGoldenFile('goldens/restart_ended_${brightness.name}.png'),
        );
      });
    }

    testWidgets('位置照網頁端；點了全部恢復，恢復中轉圈、按不下；只停掉一個、不是被重啟停掉的沒有這顆', (tester) async {
      await phone(tester);
      var calls = 0;
      await tester.pumpWidget(wrap(_endedCard(onRestoreAll: () => calls++), Brightness.light));
      await tester.pump();
      // restart-ended-phone-light.txt：卡片 [6,696.4 390×171.6]，「恢复这段对话」[21,761 131×42]、
      // 「全部恢复（3 个）」[160,761 154×42]、「新会话」[21,811 91×42]。
      final card = tester.getRect(find.byType(EndedCard));
      final all = tester.getRect(find.bySemanticsLabel('全部恢复（3 个）'));
      final restore = tester.getRect(find.bySemanticsLabel('恢复这段对话'));
      final fresh = tester.getRect(find.bySemanticsLabel('新会话'));
      expect(card.height, moreOrLessEquals(171.6, epsilon: 1));
      expect(all.left, moreOrLessEquals(restore.right + 8, epsilon: 0.1));
      expect(all.top, moreOrLessEquals(restore.top, epsilon: 0.1));
      expect(all.height, moreOrLessEquals(42, epsilon: 0.1));
      expect(fresh.top - restore.top, moreOrLessEquals(811 - 761, epsilon: 0.1));
      await tester.tap(find.bySemanticsLabel('全部恢复（3 个）'));
      expect(calls, 1);
      await tester.pumpWidget(wrap(_endedCard(restoringAll: true), Brightness.light));
      await tester.pump();
      expect(enabled(tester, '全部恢复（3 个）'), isFalse);
      await tester.pumpWidget(wrap(_endedCard(restartCount: 1), Brightness.light));
      expect(find.textContaining('全部恢复'), findsNothing);
      await tester.pumpWidget(wrap(_endedCard(status: 'exited'), Brightness.light));
      expect(find.textContaining('全部恢复'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
