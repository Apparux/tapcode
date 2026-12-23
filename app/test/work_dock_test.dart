// 輸入卡上方的工作小卡（pages/session/work_dock.dart，網頁端 Conversation.tsx 的 WorkDock）：這一輪最新的命令（還在跑時轉圈、
// 寫跑了多久，點了展開完整的命令）、想好的下一步、任務進度（點了展開每一項）；工作膠囊浮在它上緣上面 2。會話畫面裡接在
// 輸入卡上：輸入區上面不留白、輸入卡上面兩角變直角，像素寵物蹲在小卡上（session_screen.dart）。
// 什麼時候寫什麼見 test/logic/work_dock_test.dart。
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/view_prefs.dart' show chatColumn;
import 'package:tap_code/logic/work_dock.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/dispatch_dock.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/work_dock.dart';
import 'package:tap_code/pages/team/team_lead.dart' show TeamLeadSetup;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show Spinner;
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/pet.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ChatColumn;

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'login_test.dart' show wrap;
import 'reconnect_test.dart' show FakeApi;

/// 截圖的時刻：這一輪的提問放在之後（工作膠囊的用時照 DateTime.now() 算，放到以後才藏著、截圖固定），命令從 5 秒前開始跑
/// （小卡上的用時照 clock 算）。
final now = DateTime(2100, 1, 1, 12);
final _now = now.millisecondsSinceEpoch;

/// 這一輪：先檢查代碼風格（做完了），接著跑構建（還沒結果）；[tasks] 時有一份任務清單（一項做完、一項在做、一項還沒做）。
List<TranscriptEvent> building({bool tasks = false, String? description}) => [
  UserEvent(uuid: 'u1', at: _now + 3600000, text: '用子代理慢慢查一下'),
  if (tasks)
    TasksEvent(
      at: _now - 9000,
      items: [
        Task(id: '1', subject: '查第 1 部分', status: 'completed'),
        Task(id: '2', subject: '查第 2 部分', status: 'in_progress'),
        Task(id: '3', subject: '查第 3 部分', status: 'pending'),
      ],
    ),
  ToolEvent(uuid: 't1', at: _now - 8000, id: 'lint', name: 'Bash', summary: 'npm run lint', description: '检查代码风格'),
  ResultEvent(uuid: 'r1', at: _now - 6000, id: 'lint', ok: true, text: 'ok'),
  ToolEvent(uuid: 't2', at: _now - 5000, id: 'build', name: 'Bash', summary: 'npm run build', description: description),
];

Widget chat(
  List<TranscriptEvent> events, {
  bool live = true,
  bool floats = false,
  LayerLink? pet,
  bool desk = false,
  String agent = 'claude',
}) => Builder(
  builder: (context) {
    final conversation = Conversation(
      feed: Fixed(events),
      agent: agent,
      live: live,
      onMissing: (_) {},
      workDockFloats: floats,
      workDockPet: pet,
    );
    if (!desk) return ColoredBox(color: TapTheme.colorsOf(context).bg, child: conversation);
    // 電腦：對話區在會話欄右邊、頂欄下面、輸入區上面（網頁端量的位置），對話欄照「跟随页面」。
    return UiScale(
      touch: false,
      child: ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(272 * desktopPx, 46 * desktopPx, 0, 172.8 * desktopPx),
          child: ChatColumn(
            width: chatColumn(1008 * desktopPx, 'full', px: desktopPx),
            child: conversation,
          ),
        ),
      ),
    );
  },
);

/// 小卡裡的字（動詞與命令是同一段 Text.rich）。
Finder words(String text) =>
    find.descendant(of: find.byType(WorkDock), matching: find.textContaining(text, findRichText: true));

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;
  final _listeners = <void Function(Map<String, dynamic>)>[];

  @override
  Api get api => fake;

  @override
  void listen(void Function(Map<String, dynamic>) listener) => _listeners.add(listener);

  @override
  void unlisten(void Function(Map<String, dynamic>) listener) => _listeners.remove(listener);

  void emit(Map<String, dynamic> message) {
    for (final listener in List<void Function(Map<String, dynamic>)>.of(_listeners)) {
      listener(message);
    }
  }
}

class _UpdatingFeed extends Fixed {
  _UpdatingFeed(this.list) : super(list);

  List<TranscriptEvent> list;

  @override
  EventLog get events => EventLog.of(list);

  @override
  Timeline get timeline => buildTimeline(list);

  void append(TranscriptEvent event) {
    list = [...list, event];
    notifyListeners();
  }
}

const _longCommand = 'ssh remote-server "cd /srv/projects/example && npm run test -- --reporter=verbose --runInBand"';
const _longThought =
    'Checking the remote workspace and reviewing the complete command output before running the remaining tests';
const _prompt = '检查远程项目的测试结果';

void _expectChatHeight(WidgetTester tester, {double minimum = 500}) {
  expect(tester.takeException(), isNull);
  final dock = tester.getRect(find.byType(WorkDock));
  expect(dock.height, closeTo(34 * 13 / 14 + 1, 0.01));
  final viewport = tester.getRect(find.ancestor(of: find.byType(LivePill), matching: find.byType(Stack)).first);
  expect(viewport.height, greaterThan(minimum));
  expect(tester.getRect(find.text(_prompt)).overlaps(viewport), isTrue);
  expect(dock.top - tester.getRect(find.byType(LivePill)).bottom, closeTo(2, 0.01));
}

void main() {
  testWidgets('長命令開始跑馬燈時保留對話高度，工作膠囊仍在小卡上方', (tester) async {
    await phone(tester);
    final events = [
      UserEvent(uuid: 'long-u', at: _now + 3600000, text: _prompt),
      ToolEvent(uuid: 'long-t', at: _now - 5000, id: 'long-command', name: 'Bash', summary: _longCommand),
    ];
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(wrap(chat(events), Brightness.dark));
      await tester.pump(const Duration(milliseconds: 500));
    });
    expect(find.descendant(of: find.byType(LiveTool), matching: find.byType(OverflowBox)), findsOneWidget);
    _expectChatHeight(tester, minimum: 700);
    await tester.pumpWidget(const SizedBox());
  });

  for (final agent in ['codex', 'claude']) {
    testWidgets('$agent 更新長命令、完成命令與長思考標題後對話仍可見', (tester) async {
      await phone(tester);
      final feed = _UpdatingFeed([
        UserEvent(uuid: 'u1', at: _now + 3600000, text: _prompt),
        ToolEvent(uuid: 't1', at: _now - 5000, id: 'short', name: 'Bash', summary: 'pwd'),
      ]);
      addTearDown(feed.dispose);
      await withClock(Clock.fixed(now), () async {
        await tester.pumpWidget(
          wrap(Conversation(feed: feed, agent: agent, live: true, onMissing: (_) {}), Brightness.light),
        );
        await tester.pump(const Duration(milliseconds: 500));
        _expectChatHeight(tester);
        final state = tester.state(find.byType(Conversation));
        final updates = [
          ResultEvent(uuid: 'r1', at: _now - 4000, id: 'short', ok: true, text: '/srv/projects/example'),
          ToolEvent(uuid: 't2', at: _now - 3000, id: 'long', name: 'Bash', summary: _longCommand),
          ResultEvent(uuid: 'r2', at: _now - 2000, id: 'long', ok: true, text: 'All tests passed'),
          ThinkingEvent(uuid: 'k1', at: _now - 1000, text: 'Reviewing the results', title: _longThought),
          ToolEvent(uuid: 't3', at: _now, id: 'next', name: 'Bash', summary: 'pwd'),
        ];
        for (final (index, update) in updates.indexed) {
          feed.append(update);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 1600));
          expect(tester.state(find.byType(Conversation)), same(state));
          _expectChatHeight(tester);
          final marquee = find.descendant(of: find.byType(LiveTool), matching: find.byType(OverflowBox));
          expect(marquee, index == 0 || index == 4 ? findsNothing : findsOneWidget);
        }
      });
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('視窗變窄而啟用跑馬燈、停用動畫時，工作卡都維持單列高度', (tester) async {
    await phone(tester);
    tester.view.physicalSize = const Size(1280 * 3, 860 * 3);
    final events = [
      UserEvent(uuid: 'u1', at: _now + 3600000, text: _prompt),
      ThinkingEvent(uuid: 'k1', at: _now - 1000, text: 'Checking results', title: _longThought),
    ];
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(wrap(chat(events, agent: 'codex'), Brightness.dark));
      await tester.pump(const Duration(milliseconds: 500));
      _expectChatHeight(tester);
      expect(find.descendant(of: find.byType(LiveTool), matching: find.byType(OverflowBox)), findsNothing);
      tester.view.physicalSize = const Size(390 * 3, 844 * 3);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      _expectChatHeight(tester);
      expect(find.descendant(of: find.byType(LiveTool), matching: find.byType(OverflowBox)), findsOneWidget);
      tester.platformDispatcher.accessibilityFeaturesTestValue = FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await tester.pump();
      _expectChatHeight(tester);
      expect(find.descendant(of: find.byType(LiveTool), matching: find.byType(OverflowBox)), findsNothing);
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('還在跑的命令：轉圈、寫「运行 npm run build」，跑了 3 秒以上寫用時；點了展開完整的命令', (tester) async {
    await phone(tester);
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(wrap(chat(building()), Brightness.light));
      await tester.pump(const Duration(milliseconds: 500));
    });
    expect(find.byType(WorkDock), findsOneWidget);
    expect(words('运行 npm run build'), findsOneWidget);
    expect(find.descendant(of: find.byType(WorkDock), matching: find.byType(Spinner)), findsOneWidget);
    expect(find.descendant(of: find.byType(WorkDock), matching: find.text('5s')), findsOneWidget);
    // 手機：跟輸入卡一樣寬（左右各留 6），貼著對話區的底；工作膠囊的底邊在小卡上緣上面 2。
    final dock = tester.getRect(find.byType(WorkDock));
    expect(dock.left, 6);
    expect(dock.width, 390);
    expect(dock.bottom, 874);
    // 一列 34×縮放 高，加上上面的框線 1。
    expect(dock.height, closeTo(34 * 13 / 14 + 1, 0.01));
    expect(dock.top - tester.getRect(find.byType(LivePill)).bottom, closeTo(2, 0.01));
    await withClock(Clock.fixed(now), () async {
      await tester.tap(words('运行 npm run build'));
      await tester.pump(const Duration(milliseconds: 300));
    });
    // 展開：下面一段等寬的完整命令。
    expect(
      find.descendant(of: find.byType(WorkDock), matching: find.text('npm run build', findRichText: true)),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('有 CLI 寫的說明就寫說明（一般的字）；命令跑完、下一個還沒開始時字淡一點、圖示換成工具', (tester) async {
    await phone(tester);
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(wrap(chat(building(description: '构建前端')), Brightness.light));
      await tester.pump(const Duration(milliseconds: 500));
    });
    expect(words('运行 构建前端'), findsOneWidget);
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(
        wrap(
          chat([...building(), ResultEvent(uuid: 'r2', at: _now - 1000, id: 'build', ok: true, text: 'built')]),
          Brightness.light,
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
    });
    expect(words('运行 npm run build'), findsOneWidget);
    expect(find.descendant(of: find.byType(WorkDock), matching: find.byType(Spinner)), findsNothing);
    expect(
      find.descendant(
        of: find.byType(WorkDock),
        matching: find.byWidgetPredicate((widget) => widget is TapIconView && widget.icon == TapIcon.squareTerminal),
      ),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Opacity>(find.ancestor(of: words('运行 npm run build'), matching: find.byType(Opacity)).first)
          .opacity,
      0.6,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('任務清單：手機預設收合為單行「任务 1/3」，點擊展開後顯示在做的那一項、再點展開每一項並劃掉已完成', (tester) async {
    await phone(tester);
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(wrap(chat(building(tasks: true)), Brightness.light));
      await tester.pump(const Duration(milliseconds: 500));
    });
    // 手機多行預設收合為單行摘要列：顯示命令與「任务 1/3」徽章，不顯示任務主題。
    expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);
    expect(find.text('任务 1/3'), findsOneWidget);
    expect(find.text('查第 2 部分'), findsNothing);
    expect(find.text('查第 1 部分'), findsNothing);
    expect(tester.getRect(find.byType(WorkDock)).height, closeTo(34 * 13 / 14 + 1, 0.01));

    // 點擊單行摘要列展開為完整多行明細。
    await withClock(Clock.fixed(now), () async {
      await tester.tap(find.byKey(const ValueKey('work-dock-collapsed')));
      await tester.pump(const Duration(milliseconds: 300));
    });
    expect(find.byKey(const ValueKey('work-dock-collapsed')), findsNothing);
    expect(find.byKey(const ValueKey('work-dock-collapse-button')), findsOneWidget);
    expect(find.text('任务 1/3'), findsOneWidget);
    expect(find.text('查第 2 部分'), findsOneWidget);
    expect(find.text('查第 1 部分'), findsNothing);

    await withClock(Clock.fixed(now), () async {
      await tester.tap(find.text('任务 1/3'));
      await tester.pump(const Duration(milliseconds: 300));
    });
    expect(find.text('查第 1 部分'), findsOneWidget);
    expect(find.text('查第 3 部分'), findsOneWidget);
    expect(tester.widget<Text>(find.text('查第 1 部分')).style?.decoration, TextDecoration.lineThrough);

    // 點擊「收起为单行」按鈕一鍵收回單行摘要列（同時收起任務清單）。
    await withClock(Clock.fixed(now), () async {
      await tester.tap(find.bySemanticsLabel('收起为单行'));
      await tester.pump(const Duration(milliseconds: 300));
    });
    expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);
    expect(find.text('查第 1 部分'), findsNothing);
    expect(find.text('查第 2 部分'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('agy 的步驟：跳過的是減號、失敗的是警示色的叉；那一輪收尾後沒走完的清單不再掛著（其他 CLI 照舊列出）', (tester) async {
    await phone(tester);
    final steps = TasksEvent(
      at: _now - 9000,
      items: [
        Task(id: '0', subject: '读代码', status: 'completed'),
        Task(id: '1', subject: '补文档', status: 'skipped'),
        Task(id: '2', subject: '跑测试', status: 'failed'),
        Task(id: '3', subject: '收尾', status: 'in_progress'),
      ],
    );
    final asked = UserEvent(uuid: 'u1', at: _now + 3600000, text: '修一下');
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(wrap(chat([asked, steps], agent: 'agy'), Brightness.light));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('任务 1/4'));
      await tester.pump(const Duration(milliseconds: 300));
    });
    // 在做的那一項也寫在標題列上：取清單裡的那一行（最後一個）。
    Finder icon(String subject) => find.descendant(
      of: find.ancestor(of: find.text(subject).last, matching: find.byType(Row)).first,
      matching: find.byType(TapIconView),
    );
    final c = TapTheme.colorsOf(tester.element(find.byType(WorkDock)));
    expect(tester.widget<TapIconView>(icon('补文档')).icon, TapIcon.circleMinus);
    expect(tester.widget<TapIconView>(icon('补文档')).color, c.mutedFg);
    expect(tester.widget<Text>(find.text('补文档')).style?.decoration, isNot(TextDecoration.lineThrough));
    expect(tester.widget<TapIconView>(icon('跑测试')).icon, TapIcon.circleX);
    expect(tester.widget<TapIconView>(icon('跑测试')).color, c.destructive);
    expect(tester.widget<TapIconView>(icon('收尾')).icon, TapIcon.circleDot);

    // 模型忘了最後補一次「每一步都完成」，那一輪就收尾了。
    final ended = [
      asked,
      steps,
      AssistantEvent(uuid: 'a1', at: _now + 3601000, text: '都处理好了。'),
      TurnEvent(at: _now + 3601100, ms: 1100),
    ];
    await tester.pumpWidget(wrap(chat(ended, live: false, agent: 'agy'), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.byType(WorkDock), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(wrap(chat(ended, live: false, agent: 'codex'), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.byType(WorkDock), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('想好了下一步（Codex 思考的標題）：寫「思考 <標題>」', (tester) async {
    await phone(tester);
    final events = [
      UserEvent(uuid: 'u1', at: _now + 3600000, text: '跑一下测试'),
      ThinkingEvent(uuid: 'k1', at: _now - 1000, text: '想一想', title: 'Running tests'),
    ];
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(wrap(chat(events), Brightness.light));
      await tester.pump(const Duration(milliseconds: 500));
    });
    expect(words('思考 Running tests'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('這一輪做完、任務也都做完了：不佔位置；下面不是輸入卡時浮成一張完整的卡（離下面 8）', (tester) async {
    await phone(tester);
    final done = [
      UserEvent(uuid: 'u1', at: 1000, text: '看一下'),
      AssistantEvent(uuid: 'a1', at: 2000, text: '好的。'),
      TurnEvent(at: 2100, ms: 1000),
    ];
    await tester.pumpWidget(wrap(chat(done, live: false), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.byType(WorkDock), findsNothing);
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(wrap(chat(building(), floats: true), Brightness.light));
      await tester.pump(const Duration(milliseconds: 500));
    });
    expect(tester.widget<WorkDock>(find.byType(WorkDock)).floats, isTrue);
    // 卡片裡的內容（框線 1 裡面）離畫面底 8 加 1。
    final inner = tester.getRect(find.descendant(of: find.byType(WorkDock), matching: find.byType(Column)).first);
    expect(874 - inner.bottom, closeTo(9, 0.01));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('像素寵物蹲在小卡上：小卡的右上角是牠跟著的位置', (tester) async {
    await phone(tester);
    final link = LayerLink();
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(wrap(chat(building(), pet: link), Brightness.light));
      await tester.pump(const Duration(milliseconds: 500));
    });
    final target = find.descendant(of: find.byType(WorkDock), matching: find.byType(CompositedTransformTarget));
    expect(target, findsOneWidget);
    expect(tester.getTopRight(target), tester.getTopRight(find.byType(WorkDock)));
    await tester.pumpWidget(const SizedBox());
  });

  for (final brightness in Brightness.values) {
    testWidgets('工作小卡（手機，${brightness.name}）', (tester) async {
      await phone(tester);
      await withClock(Clock.fixed(now), () async {
        await tester.pumpWidget(wrap(chat(building(tasks: true)), brightness));
        await tester.pump(const Duration(milliseconds: 500));
        await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/work_dock_${brightness.name}.png'));
      });
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('工作小卡（電腦，${brightness.name}）', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await withClock(Clock.fixed(now), () async {
        await tester.pumpWidget(wrap(chat(building(tasks: true), desk: true), brightness));
        await tester.pump(const Duration(milliseconds: 500));
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/work_dock_desk_${brightness.name}.png'));
      });
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('會話畫面：小卡接在輸入卡上，輸入區上面不留白、輸入卡上面兩角是直角，像素寵物蹲在小卡上', (tester) async {
    await phone(tester);
    final fake = FakeApi()
      ..answer = (method, path) => path.startsWith('/sessions/s1/transcript')
          ? {
              'available': true,
              'agentSessionId': 'c1',
              'start': 0,
              'cursor': 4,
              'size': 4,
              'events': [
                {'kind': 'user', 'uuid': 'u1', 'at': _now + 3600000, 'text': '构建前端'},
                {
                  'kind': 'tool',
                  'uuid': 't1',
                  'at': _now - 5000,
                  'id': 'b',
                  'name': 'Bash',
                  'summary': 'npm run build',
                },
              ],
            }
          : null;
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '构建',
      'agent': 'claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'busy', 'since': 5},
    });
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(
        wrap(
          SessionScreen(
            session: session,
            space: _Space(fake),
            now: 10,
            waiting: 0,
            visible: false,
            onMenu: () {},
            onMissing: (_) {},
          ),
          Brightness.light,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
    });
    expect(find.byType(WorkDock), findsOneWidget);
    expect(tester.widget<WorkDock>(find.byType(WorkDock)).floats, isFalse);
    // 小卡的下緣就是輸入卡的上緣。
    expect(tester.getRect(find.byType(WorkDock)).bottom, closeTo(tester.getRect(find.byType(Composer)).top, 0.01));
    expect(tester.widget<Composer>(find.byType(Composer)).flatTop, isTrue);
    // 寵物跟著小卡右上角的那一個（輸入卡那裡不再放）。
    expect(find.byType(Pet), findsOneWidget);
    final pet = tester.widget<Pet>(find.byType(Pet));
    expect(pet.sink, 1);
    final target = find.descendant(of: find.byType(WorkDock), matching: find.byType(CompositedTransformTarget));
    expect(tester.widget<CompositedTransformTarget>(target).link, pet.link);
    expect(
      find.byWidgetPredicate((widget) => widget is CompositedTransformTarget && widget.link == pet.link),
      findsOneWidget,
    );
    // 會話串流連不上，10 秒逾時走完。
    await tester.pump(const Duration(seconds: 11));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('R63 手機整合單行收合：命令＋任務＋子代理預設收為單行並隱藏 DispatchDock，點開顯示完整明細再一鍵收回', (tester) async {
    await phone(tester);
    final fake = FakeApi()
      ..answer = (method, path) => path.startsWith('/sessions/s1/transcript')
          ? {
              'available': true,
              'agentSessionId': 'c1',
              'start': 0,
              'cursor': 4,
              'size': 4,
              'events': [
                {'kind': 'user', 'uuid': 'u1', 'at': _now + 3600000, 'text': '排查建置'},
                {
                  'kind': 'tasks',
                  'at': _now - 9000,
                  'items': [
                    {'id': '1', 'subject': '查第 1 部分', 'status': 'completed'},
                    {'id': '2', 'subject': '查第 2 部分', 'status': 'in_progress'},
                    {'id': '3', 'subject': '查第 3 部分', 'status': 'pending'},
                  ],
                },
                {
                  'kind': 'tool',
                  'uuid': 't1',
                  'at': _now - 5000,
                  'id': 'b',
                  'name': 'Bash',
                  'summary': 'npm run build',
                },
              ],
            }
          : null;
    final space = _Space(fake)..capabilities = const {'teamLeaderControl': true, 'teamDashboard': true};
    addTearDown(space.dispose);
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '构建',
      'agent': 'claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'busy', 'since': 5},
    });
    final child = Session.fromJson({
      'id': 's-child',
      'projectId': 'p1',
      'title': '子任務',
      'name': '修好首页闪烁',
      'origin': 's1',
      'agent': 'claude',
      'createdAt': 2,
      'status': 'running',
      'cli': {'state': 'busy', 'since': 5},
    });
    space.sessions = [session, child];

    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(
        wrap(
          SessionScreen(
            session: session,
            space: space,
            now: 10,
            waiting: 0,
            visible: true,
            onMenu: () {},
            onMissing: (_) {},
          ),
          Brightness.light,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      // 透過 workspace 事件管線推入 2 個運行中子代理。
      space.emit({
        'id': 's1',
        'type': 'subagents',
        'subagents': [
          {
            'id': 'a1',
            'agentType': 'Explore',
            'description': '排查子代理 1',
            'startedAt': _now - 4000,
            'updatedAt': _now - 1000,
            'tools': 2,
            'state': 'running',
          },
          {
            'id': 'a2',
            'agentType': 'Plan',
            'description': '排查子代理 2',
            'startedAt': _now - 3000,
            'updatedAt': _now - 1000,
            'tools': 1,
            'state': 'running',
          },
        ],
      });
      await tester.pump(const Duration(milliseconds: 300));

      // 1. 手機預設收合為單行：約 1 列高，顯示命令＋任务 1/3＋子代理 2＋派工 1，隱藏下方獨立 DispatchDock。
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);
      expect(tester.getRect(find.byType(WorkDock)).height, closeTo(34 * 13 / 14 + 1, 0.5));
      expect(words('运行 npm run build'), findsOneWidget);
      expect(find.text('任务 1/3'), findsOneWidget);
      expect(find.text('子代理 2'), findsOneWidget);
      expect(find.text('派工 1'), findsOneWidget);
      expect(find.byType(DispatchDock), findsNothing);
      expect(tester.widget<WorkDock>(find.byType(WorkDock)).floats, isFalse);
      expect(tester.widget<Composer>(find.byType(Composer)).flatTop, isTrue);

      // 2. 點擊單行摘要列展開：顯示命令列、任務進度列與下方 DispatchDock，卡片以獨立浮卡銜接不直角懸空。
      await tester.tap(find.byKey(const ValueKey('work-dock-collapsed')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsNothing);
      expect(find.byKey(const ValueKey('work-dock-collapse-button')), findsOneWidget);
      expect(find.text('任务 1/3'), findsOneWidget);
      expect(find.text('查第 2 部分'), findsOneWidget);
      expect(find.byType(DispatchDock), findsOneWidget);
      expect(tester.widget<WorkDock>(find.byType(WorkDock)).floats, isTrue);
      expect(tester.widget<Composer>(find.byType(Composer)).flatTop, isFalse);

      // 3. 點擊「收起为单行」恢復單行且不誤展開完整命令詳情。
      await tester.tap(find.bySemanticsLabel('收起为单行'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);
      expect(find.byType(DispatchDock), findsNothing);
      expect(tester.widget<WorkDock>(find.byType(WorkDock)).floats, isFalse);
      expect(tester.widget<Composer>(find.byType(Composer)).flatTop, isTrue);
    });

    await tester.pump(const Duration(seconds: 11));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('R63 電腦預設展開，點擊「收起为单行」可收成單行並隱藏下方 DispatchDock', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final fake = FakeApi()
      ..answer = (method, path) => path.startsWith('/sessions/s1/transcript')
          ? {
              'available': true,
              'agentSessionId': 'c1',
              'start': 0,
              'cursor': 4,
              'size': 4,
              'events': [
                {'kind': 'user', 'uuid': 'u1', 'at': _now + 3600000, 'text': '排查建置'},
                {
                  'kind': 'tasks',
                  'at': _now - 9000,
                  'items': [
                    {'id': '1', 'subject': '查第 1 部分', 'status': 'completed'},
                    {'id': '2', 'subject': '查第 2 部分', 'status': 'in_progress'},
                  ],
                },
                {
                  'kind': 'tool',
                  'uuid': 't1',
                  'at': _now - 5000,
                  'id': 'b',
                  'name': 'Bash',
                  'summary': 'npm run build',
                },
              ],
            }
          : null;
    final space = _Space(fake)..capabilities = const {'teamLeaderControl': true, 'teamDashboard': true};
    addTearDown(space.dispose);
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '构建',
      'agent': 'claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'busy', 'since': 5},
    });
    space.sessions = [session];

    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: 'TapSans'),
          builder: (context, child) => UiScale(
            touch: false,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: SessionScreen(
            session: session,
            space: space,
            now: 10,
            waiting: 0,
            visible: true,
            onMenu: () {},
            onMissing: (_) {},
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      // 電腦預設落在終端：先切至「对话」視圖。
      await tester.tap(find.bySemanticsLabel('对话'));
      await tester.pump(const Duration(milliseconds: 300));
      space.emit({
        'id': 's1',
        'type': 'subagents',
        'subagents': [
          {
            'id': 'a1',
            'agentType': 'Explore',
            'description': '排查子代理 1',
            'startedAt': _now - 4000,
            'updatedAt': _now - 1000,
            'tools': 2,
            'state': 'running',
          },
        ],
      });
      await tester.pump(const Duration(milliseconds: 300));

      // 電腦端預設展開：同時顯示任務進度列與下方 DispatchDock，第一列右側提供「收起为单行」，且寵物蹲在最上方 WorkDock 上緣不夾在卡片之間。
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsNothing);
      expect(find.byKey(const ValueKey('work-dock-collapse-button')), findsOneWidget);
      expect(find.text('查第 2 部分'), findsOneWidget);
      expect(find.byType(DispatchDock), findsOneWidget);
      // 雙卡間距與「派工／子代理卡 → 輸入卡」一致（8px）：WorkDock 自帶 8*px 下距，輸入區不再疊加頂部留白。
      expect(
        tester.getRect(find.byType(DispatchDock)).top - tester.getRect(find.byType(WorkDock)).bottom,
        closeTo(0.0, 0.5),
      );
      expect(
        tester.getRect(find.byType(DispatchDock)).top -
            tester.getRect(find.descendant(of: find.byType(WorkDock), matching: find.byType(Column)).first).bottom,
        closeTo(9.0, 1.5),
      );
      expect(
        find.descendant(of: find.byType(WorkDock), matching: find.byType(CompositedTransformTarget)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byType(DispatchDock), matching: find.byType(CompositedTransformTarget)),
        findsNothing,
      );

      // 點擊「收起为单行」：切為單行摘要列並隱藏下方 DispatchDock。
      await tester.tap(find.bySemanticsLabel('收起为单行'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);
      expect(find.text('任务 1/2'), findsOneWidget);
      expect(find.text('子代理 1'), findsOneWidget);
      expect(find.byType(DispatchDock), findsNothing);
    });

    await tester.pump(const Duration(seconds: 11));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('R63 統籌分頁切換保持收合／展開狀態，切換會話 ID 重置回預設，且折疊時已完成子代理 15 秒到期即時更新徽章', (tester) async {
    await phone(tester);
    var offset = Duration.zero;
    final fake = FakeApi()
      ..answer = (method, path) {
        if (path == '/teams/team_1') {
          return {
            'team': {'id': 'team_1', 'name': '开发组', 'projectId': 'p1', 'leaderSessionId': 's1', 'createdAt': 1},
            'members': [
              {'sessionId': 's1', 'role': 'leader', 'name': '统筹', 'agent': 'claude', 'sortOrder': 0},
            ],
            'events': const [],
            'tasks': const [],
            'batches': const [],
            'verifications': const [],
          };
        }
        if (path.startsWith('/teams/team_1/dashboard')) {
          return {
            'generatedAt': _now,
            'range': '7d',
            'summary': {'tasksDone': 0, 'tasksFailed': 0, 'reworkRate': 0.0, 'avgLeadMs': 0},
            'members': const [],
            'batches': const [],
            'openTasks': const [],
            'recentDone': const [],
            'verifications': const [],
          };
        }
        if (path.startsWith('/sessions/s1/transcript') || path.startsWith('/sessions/s2/transcript')) {
          return {
            'available': true,
            'agentSessionId': 'c1',
            'start': 0,
            'cursor': 4,
            'size': 4,
            'events': [
              {'kind': 'user', 'uuid': 'u1', 'at': _now + 3600000, 'text': '推进批次'},
              {
                'kind': 'tasks',
                'at': _now - 9000,
                'items': [
                  {'id': '1', 'subject': '查第 1 部分', 'status': 'completed'},
                  {'id': '2', 'subject': '查第 2 部分', 'status': 'in_progress'},
                ],
              },
              {'kind': 'tool', 'uuid': 't1', 'at': _now - 5000, 'id': 'b', 'name': 'Bash', 'summary': 'npm run build'},
            ],
          };
        }
        return null;
      };
    final space = _Space(fake)..capabilities = const {'teamLeaderControl': true, 'teamDashboard': true};
    addTearDown(space.dispose);
    final s1 = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '统筹',
      'agent': 'claude',
      'teamId': 'team_1',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'busy', 'since': 5},
    });
    final s2 = Session.fromJson({
      'id': 's2',
      'projectId': 'p1',
      'title': '其他会话',
      'agent': 'claude',
      'createdAt': 2,
      'status': 'running',
      'cli': {'state': 'busy', 'since': 5},
    });
    space.sessions = [s1, s2];
    final teamSetup = TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []);

    Widget buildFor(Session s, {TeamLeadSetup? team}) => wrap(
      SessionScreen(
        session: s,
        space: space,
        teamLead: team,
        now: 10,
        waiting: 0,
        visible: true,
        onMenu: () {},
        onMissing: (_) {},
      ),
      Brightness.light,
    );

    await withClock(Clock(() => now.add(offset)), () async {
      await tester.pumpWidget(buildFor(s1, team: teamSetup));
      await tester.pump(const Duration(milliseconds: 400));
      // 推入 2 個運行中子代理，隨後讓其中 1 個完成並驗證 15 秒後徽章即時從「子代理 1/2」更新為「子代理 1」。
      space.emit({
        'id': 's1',
        'type': 'subagents',
        'subagents': [
          {
            'id': 'a1',
            'agentType': 'Explore',
            'description': '子代理 1',
            'startedAt': _now - 4000,
            'updatedAt': _now - 1000,
            'tools': 2,
            'state': 'running',
          },
          {
            'id': 'a2',
            'agentType': 'Plan',
            'description': '子代理 2',
            'startedAt': _now - 3000,
            'updatedAt': _now - 1000,
            'tools': 1,
            'state': 'running',
          },
        ],
      });
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);
      expect(find.text('子代理 2'), findsOneWidget);

      // 點擊單行摘要列展開，切到「团队动态」分頁再切回「对话」：兩分頁皆保持展開態不重置。
      await tester.tap(find.byKey(const ValueKey('work-dock-collapsed')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('work-dock-collapse-button')), findsOneWidget);
      await tester.tap(find.text('团队动态').first);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('暂无成员动态。成员的任务进展与直接消息将显示在这里。'), findsOneWidget);
      expect(find.byKey(const ValueKey('work-dock-collapse-button')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsNothing);
      await tester.tap(find.text('对话').first);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('work-dock-collapse-button')), findsOneWidget);

      // 收回單行後，推入子代理完成狀態並推進 16 秒：收合態下 a1 到期移除，徽章即時從「子代理 1/2」更新為「子代理 1」。
      await tester.tap(find.bySemanticsLabel('收起为单行'));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);

      offset = const Duration(seconds: 1);
      space.emit({
        'id': 's1',
        'type': 'subagents',
        'subagents': [
          {
            'id': 'a1',
            'agentType': 'Explore',
            'description': '子代理 1',
            'startedAt': _now - 4000,
            'updatedAt': _now + 1000,
            'tools': 2,
            'state': 'done',
          },
          {
            'id': 'a2',
            'agentType': 'Plan',
            'description': '子代理 2',
            'startedAt': _now - 3000,
            'updatedAt': _now + 1000,
            'tools': 1,
            'state': 'running',
          },
        ],
      });
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('子代理 1/2'), findsOneWidget);

      offset = const Duration(seconds: 17);
      await tester.pump(const Duration(seconds: 16));
      expect(find.text('子代理 1'), findsOneWidget);
      expect(find.text('子代理 1/2'), findsNothing);

      // 讓 a2 進入完成保留窗後切換不同會話 s2：收合狀態重置回手機預設單行收合，且 _dockSubagents 同步清空不殘留已完成子代理。
      offset = const Duration(seconds: 18);
      space.emit({
        'id': 's1',
        'type': 'subagents',
        'subagents': [
          {
            'id': 'a2',
            'agentType': 'Plan',
            'description': '子代理 2',
            'startedAt': _now - 3000,
            'updatedAt': _now + 18000,
            'tools': 1,
            'state': 'done',
          },
        ],
      });
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('子代理 1'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('work-dock-collapsed')));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const ValueKey('work-dock-collapse-button')), findsOneWidget);
      await tester.pumpWidget(buildFor(s2));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);
      expect(find.text('子代理 1'), findsNothing);
    });

    await tester.pump(const Duration(seconds: 11));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('R63 窄屏放大字級與大 TextScaler 下多徽章摺疊為 +N，主文字保底可讀、無溢位且讀屏保留完整資訊', (tester) async {
    await phone(tester);
    final manyTasks = [
      for (var i = 0; i < 12; i++) Task(id: 'd$i', subject: '完成 $i', status: 'completed'),
      for (var i = 0; i < 12; i++) Task(id: 'p$i', subject: '待做 $i', status: i == 0 ? 'in_progress' : 'pending'),
    ];
    final data = workDockOf(
      buildTimeline([
        UserEvent(uuid: 'u1', at: _now - 10000, text: '构建前端'),
        TasksEvent(at: _now - 8000, items: manyTasks),
        ToolEvent(uuid: 't1', at: _now - 5000, id: 'b', name: 'Bash', summary: 'npm run build -- --production'),
      ]),
      live: true,
      pending: false,
    )!;
    const dispatch = WorkDockDispatchSummary(tasks: 10, asides: 10, subagents: 12, runningSubagents: 10);

    Future<void> checkCase({required int uiSize, required TextScaler scaler}) async {
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: 'TapSans'),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: scaler),
            child: UiScale(
              touch: true,
              size: uiSize,
              child: TapThemeScope(brightness: Brightness.light, child: child!),
            ),
          ),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: WorkDock(data: data, dispatch: dispatch, collapsed: true),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);
      // 左側主步驟文字保有可讀寬度，不被多徽章壓縮至 0px。
      expect(tester.getSize(find.byType(LiveTool)).width, greaterThanOrEqualTo(72));
      // 放不下的尾部徽章摺疊為緊湊「+N」。
      expect(find.textContaining(RegExp(r'^\+\d+$')), findsOneWidget);
      // 讀屏語意仍完整保留全部四項徽章資訊。
      expect(find.bySemanticsLabel(RegExp(r'工作详情已收起.*任务 12/24.*子代理 10/12.*派工 10.*顺便问 10')), findsOneWidget);
    }

    await withClock(Clock.fixed(now), () async {
      await checkCase(uiSize: 17, scaler: TextScaler.noScaling);
      await checkCase(uiSize: 13, scaler: const TextScaler.linear(1.4));
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('R63 電腦統籌切至「面板」分頁時不將子代理藏進 Offstage 工作小卡，切回「对话」維持收合偏好', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final fake = FakeApi()
      ..answer = (method, path) {
        if (path == '/teams/team_1') {
          return {
            'team': {'id': 'team_1', 'name': '开发组', 'projectId': 'p1', 'leaderSessionId': 's1', 'createdAt': 1},
            'members': [
              {'sessionId': 's1', 'role': 'leader', 'name': '统筹', 'agent': 'claude', 'sortOrder': 0},
            ],
            'events': const [],
            'tasks': const [],
            'batches': const [],
            'verifications': const [],
          };
        }
        if (path.startsWith('/teams/team_1/dashboard')) {
          return {
            'generatedAt': _now,
            'range': '7d',
            'summary': {'tasksDone': 0, 'tasksFailed': 0, 'reworkRate': 0.0, 'avgLeadMs': 0},
            'members': const [],
            'batches': const [],
            'openTasks': const [],
            'recentDone': const [],
            'verifications': const [],
          };
        }
        if (path.startsWith('/sessions/s1/transcript')) {
          return {
            'available': true,
            'agentSessionId': 'c1',
            'start': 0,
            'cursor': 4,
            'size': 4,
            'events': [
              {'kind': 'user', 'uuid': 'u1', 'at': _now + 3600000, 'text': '推进批次'},
              {
                'kind': 'tasks',
                'at': _now - 9000,
                'items': [
                  {'id': '1', 'subject': '查第 1 部分', 'status': 'completed'},
                  {'id': '2', 'subject': '查第 2 部分', 'status': 'in_progress'},
                ],
              },
              {'kind': 'tool', 'uuid': 't1', 'at': _now - 5000, 'id': 'b', 'name': 'Bash', 'summary': 'npm run build'},
            ],
          };
        }
        return null;
      };
    final space = _Space(fake)..capabilities = const {'teamLeaderControl': true, 'teamDashboard': true};
    addTearDown(space.dispose);
    final leader = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '统筹',
      'agent': 'claude',
      'teamId': 'team_1',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'busy', 'since': 5},
    });
    space.sessions = [leader];
    final teamSetup = TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []);

    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: 'TapSans'),
          builder: (context, child) => UiScale(
            touch: false,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: SessionScreen(
            session: leader,
            space: space,
            teamLead: teamSetup,
            now: 10,
            waiting: 0,
            visible: true,
            onMenu: () {},
            onMissing: (_) {},
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      space.emit({
        'id': 's1',
        'type': 'subagents',
        'subagents': [
          {
            'id': 'a1',
            'agentType': 'Explore',
            'description': '排查子代理 1',
            'startedAt': _now - 4000,
            'updatedAt': _now - 1000,
            'tools': 2,
            'state': 'running',
          },
        ],
      });
      await tester.pump(const Duration(milliseconds: 300));

      // 先在「对话」分頁收起為單行：此時下方 DispatchDock 被吸收至單行摘要列。
      await tester.tap(find.bySemanticsLabel('收起为单行'));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);
      expect(find.byType(DispatchDock), findsNothing);

      // 切換到「面板」分頁（Conversation 退到 Offstage）：下方 DispatchDock 正常顯露、輸入卡恢復頂圓角、寵物改蹲在 DispatchDock 上。
      await tester.tap(find.byKey(const ValueKey('leader-tab:dashboard')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DispatchDock), findsOneWidget);
      expect(tester.widget<Composer>(find.byType(Composer)).flatTop, isFalse);
      expect(
        find.descendant(of: find.byType(DispatchDock), matching: find.byType(CompositedTransformTarget)),
        findsOneWidget,
      );

      // 切回「对话」分頁：恢復原收合偏好（仍為單行摘要列）。
      await tester.tap(find.byKey(const ValueKey('leader-tab:chat')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);
      expect(find.byType(DispatchDock), findsNothing);
    });

    await tester.pump(const Duration(seconds: 11));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('R63 手機單行命令展開明細與收起不改寫會話預設收合，且收合鈕點擊熱區至少 32×32', (tester) async {
    await phone(tester);
    final fake = FakeApi()
      ..answer = (method, path) => path.startsWith('/sessions/s1/transcript')
          ? {
              'available': true,
              'agentSessionId': 'c1',
              'start': 0,
              'cursor': 2,
              'size': 2,
              'events': [
                {'kind': 'user', 'uuid': 'u1', 'at': _now + 3600000, 'text': '构建前端'},
                {
                  'kind': 'tool',
                  'uuid': 't1',
                  'at': _now - 5000,
                  'id': 'b',
                  'name': 'Bash',
                  'summary': 'npm run build',
                  'detail': 'npm run build -- --mode production',
                },
              ],
            }
          : null;
    final space = _Space(fake)..capabilities = const {'teamLeaderControl': true, 'teamDashboard': true};
    addTearDown(space.dispose);
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '工作',
      'agent': 'claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'busy', 'since': 5},
    });
    space.sessions = [session];

    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(
        wrap(
          SessionScreen(
            session: session,
            space: space,
            now: 10,
            waiting: 0,
            visible: true,
            onMenu: () {},
            onMissing: (_) {},
          ),
          Brightness.light,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      // 只有單一命令列且未展開時不顯示收合鈕。
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsNothing);
      expect(find.byKey(const ValueKey('work-dock-collapse-button')), findsNothing);

      // 點擊命令列展開完整明細：右側出現「收起为单行」，點擊熱區至少 32×32px。
      await tester.tap(words('npm run build'));
      await tester.pump(const Duration(milliseconds: 200));
      expect(words('--mode production'), findsOneWidget);
      final collapseBtn = find.byKey(const ValueKey('work-dock-collapse-button'));
      expect(collapseBtn, findsOneWidget);
      final btnSize = tester.getSize(collapseBtn);
      expect(btnSize.width, greaterThanOrEqualTo(32));
      expect(btnSize.height, greaterThanOrEqualTo(32));

      // 點擊「收起为单行」收回明細，回到單行命令列。
      await tester.tap(collapseBtn);
      await tester.pump(const Duration(milliseconds: 200));
      expect(words('--mode production'), findsNothing);
      expect(collapseBtn, findsNothing);

      // 隨後新增子代理進入多列狀態：因方才操作未覆寫會話預設收合，手機端仍預設呈現單行摘要列。
      space.emit({
        'id': 's1',
        'type': 'subagents',
        'subagents': [
          {
            'id': 'a1',
            'agentType': 'Explore',
            'description': '排查子代理 1',
            'startedAt': _now - 4000,
            'updatedAt': _now - 1000,
            'tools': 2,
            'state': 'running',
          },
        ],
      });
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('work-dock-collapsed')), findsOneWidget);
      expect(find.text('子代理 1'), findsOneWidget);
      expect(find.byType(DispatchDock), findsNothing);
    });

    await tester.pump(const Duration(seconds: 11));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });
}
