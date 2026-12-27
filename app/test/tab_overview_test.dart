// 標籤頁總覽元件測試（電腦與手機）：
// - 電腦：入口按鈕與快捷鍵開關、標題計數與篩選（標題優先＋方向鍵與 Enter）、卡片直接批准與防重送、
//   拖動排序、停留 0.14 秒以上合併分組（待處理卡片置頂）、向上快速拖出關閉與底部撤銷、減少動態效果直接切換。
// - 手機：頂欄數量按鈕（高度 ≥ 42px）與頂欄下拉開啟總覽、一般卡 130／待處理卡 150、按鈕高度 ≥ 42px、左滑關閉與撤銷。
import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/tabs.dart';
import 'package:tap_code/pages/tab_overview.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/session_digest.dart';
import 'package:tap_code/state/session_handles.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';

class _OverviewHarness extends StatefulWidget {
  const _OverviewHarness({
    required this.mobile,
    required this.workspace,
    required this.prefs,
    required this.initialIds,
    required this.initialActiveId,
    this.initialOpen = false,
  });

  final bool mobile;
  final PagesWorkspace workspace;
  final Prefs prefs;
  final List<String> initialIds;
  final String initialActiveId;
  final bool initialOpen;

  @override
  State<_OverviewHarness> createState() => _OverviewHarnessState();
}

class _OverviewHarnessState extends State<_OverviewHarness> {
  late List<String> openIds = [...widget.initialIds];
  late String? activeId = widget.initialActiveId;
  late bool open = widget.initialOpen;
  double? pull;

  @override
  void didUpdateWidget(covariant _OverviewHarness oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.initialIds, widget.initialIds)) {
      openIds = [...widget.initialIds];
    }
    if (oldWidget.initialActiveId != widget.initialActiveId) {
      activeId = widget.initialActiveId;
    }
  }

  void _toggle() => setState(() {
    open = !open;
    pull = null;
  });

  @override
  Widget build(BuildContext context) {
    final waitingCount = [
      for (final id in openIds)
        if (widget.workspace.session(id)?.approval != null) id,
    ].length;

    return TabOverviewScope(
      open: open,
      tabCount: openIds.length,
      waitingCount: waitingCount,
      mac: false,
      toggle: _toggle,
      openOverview: () => setState(() {
        open = true;
        pull = null;
      }),
      closeOverview: () => setState(() {
        open = false;
        pull = null;
      }),
      updatePull: (dy) => setState(() => pull = (dy / 220.0).clamp(0.0, 1.0)),
      endPull: (dy, vy) => setState(() {
        if ((vy > 350 && dy > 44) || dy > 72) open = true;
        pull = null;
      }),
      child: TabOverviewStage(
        open: open,
        pullProgress: pull,
        mobile: widget.mobile,
        workspace: widget.workspace,
        prefs: widget.prefs,
        openIds: openIds,
        activeId: activeId,
        placeOf: (_) => 'web-app',
        titleOf: (s) => s.name ?? s.title,
        onSelect: (id) => setState(() => activeId = id),
        onCloseOverview: () => setState(() {
          open = false;
          pull = null;
        }),
        onSetOrder: (ids) => setState(() {
          openIds = [...ids];
          widget.prefs.tabs = TabState(openIds);
        }),
        onCloseTab: (id) => setState(() {
          openIds = [
            for (final item in openIds)
              if (item != id) item,
          ];
          widget.prefs.tabs = TabState(openIds);
          if (activeId == id) activeId = openIds.firstOrNull;
        }),
        onRestoreTabs: (ids, prevActive) => setState(() {
          openIds = [...ids];
          widget.prefs.tabs = TabState(openIds);
          if (prevActive != null) activeId = prevActive;
        }),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.mobile)
              TopbarPullOpenDetector(
                enabled: true,
                child: Container(
                  key: const ValueKey('fake-mobile-topbar'),
                  height: 44,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Row(
                    children: [
                      Expanded(child: Text('当前会话：$activeId')),
                      const MobileTabCountButton(),
                    ],
                  ),
                ),
              )
            else
              Container(
                key: const ValueKey('fake-desktop-tabbar'),
                height: 44,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    Expanded(child: Text('当前会话：$activeId')),
                    const TabOverviewButton(),
                  ],
                ),
              ),
            Expanded(child: Center(child: Text('正文：$activeId'))),
          ],
        ),
      ),
    );
  }
}

List<Session> _sampleSessions() => [
  pagesSession('s1', {
    'name': '修复重连状态',
    'topic': '请检查断线后的自动重连逻辑',
    'cli': {
      'state': 'busy',
      'since': pagesNow - 45000,
      'workingSince': pagesNow - 72000,
      'step': {'tool': 'Edit', 'text': 'src/reconnect.ts', 'open': true},
    },
  }),
  pagesSession('s2', {
    'name': '发布脚本检查',
    'topic': '核对打包与校验脚本',
    'cli': {'state': 'waiting', 'since': pagesNow - 10000},
    'approval': {
      'id': 'ap-cmd-1',
      'tool': 'Bash',
      'summary': '执行预检脚本',
      'detail': 'scripts/release-check.sh --verify',
      'detailKind': 'command',
    },
  }),
  pagesSession('s3', {
    'name': '选择数据库引擎',
    'topic': '评估本地存储方案',
    'cli': {'state': 'waiting', 'since': pagesNow - 8000},
    'approval': {
      'id': 'ap-ask-1',
      'tool': 'AskUserQuestion',
      'summary': '选择存储方案',
      'questions': [
        {
          'question': '采用哪种存储模式？',
          'multiSelect': false,
          'options': [
            {'label': 'WAL 模式'},
            {'label': '内存模式'},
          ],
        },
      ],
    },
  }),
  pagesSession('s4', {
    'name': '整理命令文档',
    'topic': '补齐安装参数说明',
    'cli': {'state': 'idle', 'since': pagesNow - 120000},
  }),
];

Widget _wrapApp(
  Widget child, {
  required bool mobile,
  bool disableAnimations = false,
  Brightness brightness = Brightness.light,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, inner) {
    final mq = MediaQuery.of(context).copyWith(disableAnimations: disableAnimations);
    return MediaQuery(
      data: mq,
      child: UiScale(
        touch: mobile,
        child: TapThemeScope(brightness: brightness, child: inner!),
      ),
    );
  },
  home: child,
);

void main() {
  setUp(() {
    SessionHandles.reset();
    SessionDigests.instance.reset();
  });

  tearDown(() {
    SessionHandles.reset();
    SessionDigests.instance.reset();
  });

  testWidgets('電腦總覽：顯示標題計數、直接在卡片批准命令與防重送、篩選（標題優先）與鍵盤 Enter 打開', (tester) async {
    tester.view.physicalSize = const Size(1008, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final approvalCompleter = Completer<Map<String, Object?>>();
    var approvalCalls = 0;
    final api = PagesApi({
      'GET /sessions': (_, _) => [for (final s in _sampleSessions()) s.toJson()],
      'GET /sessions/s1/transcript': (_, _) => {
        'available': true,
        'start': 0,
        'cursor': 10,
        'size': 10,
        'more': false,
        'events': [
          {'kind': 'user', 'text': '请检查断线后的自动重连逻辑'},
          {'kind': 'assistant', 'text': '正在核对指数退避与状态同步，稍后回报。'},
        ],
      },
      'GET /sessions/s4/transcript': (_, _) => {
        'available': true,
        'start': 0,
        'cursor': 10,
        'size': 10,
        'more': false,
        'events': [
          {'kind': 'user', 'text': '补齐发布检查与安装参数说明'},
          {'kind': 'assistant', 'text': '已整理好全部选项表格。'},
        ],
      },
      'POST /sessions/s2/approvals/ap-cmd-1': (_, body) {
        approvalCalls++;
        return {'ok': true};
      },
    });
    api.hold.add('POST /sessions/s2/approvals/ap-cmd-1');

    final workspace = PagesWorkspace(api, sessions: _sampleSessions());
    final prefs = Prefs.memory({
      'tabs': {
        'ids': ['s1', 's2', 's3', 's4'],
        'preview': null,
      },
    });

    await tester.pumpWidget(
      _wrapApp(
        _OverviewHarness(
          mobile: false,
          workspace: workspace,
          prefs: prefs,
          initialIds: const ['s1', 's2', 's3', 's4'],
          initialActiveId: 's1',
        ),
        mobile: false,
        disableAnimations: true,
      ),
    );
    await tester.pump();

    // 點擊電腦標籤列入口按鈕打開總覽（減少動態效果開啟時立即切換）。
    await tester.tap(find.byType(TabOverviewButton));
    await tester.pump();
    await tester.pump();

    expect(find.text('4 个标签页'), findsOneWidget);
    expect(find.text('2 个待处理'), findsOneWidget);
    expect(find.bySemanticsLabel('4 个标签页，2 个待处理'), findsOneWidget);
    expect(find.text('scripts/release-check.sh --verify'), findsOneWidget);
    expect(find.text('正在核对指数退避与状态同步，稍后回报。'), findsOneWidget);

    // 連續點擊兩次「允许」：防重送鎖生效，只送出一次請求。
    await tester.tap(find.text('允许'));
    await tester.pump();
    expect(find.text('处理中…'), findsOneWidget);
    await tester.tap(find.text('处理中…'), warnIfMissed: false);
    await tester.pump();
    expect(api.sent('POST', '/sessions/s2/approvals/ap-cmd-1').length, 1);

    // 放行請求並重試回答單選提問。
    api.hold.remove('POST /sessions/s2/approvals/ap-cmd-1');
    SessionHandles.approvals.markResolved('ap-cmd-1', working: true);
    approvalCompleter.complete(const {'ok': true});
    await tester.pump();
    expect(approvalCalls, 0); // 第一次被 hold 攔住，確認只發送 1 筆請求
    expect(find.text('1 个待处理'), findsOneWidget);

    // 篩選：s4 內文含「发布」，s2 標題含「发布」，標題符合的 s2 優先被選中，按 Enter 直接切換至 s2 並收起總覽。
    await tester.enterText(find.byType(EditableText), '发布');
    await tester.pump();
    expect(find.bySemanticsLabel('清除筛选条件'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(find.text('当前会话：s2'), findsOneWidget);
    expect(find.text('4 个标签页'), findsNothing);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('電腦總覽：拖到另一張上停留 0.14 秒以上合併分組（待處理置頂），向上快速拋出關閉並可撤銷', (tester) async {
    tester.view.physicalSize = const Size(1008, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = PagesApi({
      'GET /sessions': (_, _) => [for (final s in _sampleSessions()) s.toJson()],
      'GET /sessions/s1/transcript': (_, _) => {'available': false, 'events': <Object>[]},
      'GET /sessions/s4/transcript': (_, _) => {'available': false, 'events': <Object>[]},
    });
    final workspace = PagesWorkspace(api, sessions: _sampleSessions());
    final prefs = Prefs.memory();

    await tester.pumpWidget(
      _wrapApp(
        _OverviewHarness(
          mobile: false,
          workspace: workspace,
          prefs: prefs,
          initialIds: const ['s1', 's2', 's4'],
          initialActiveId: 's1',
          initialOpen: true,
        ),
        mobile: false,
        disableAnimations: true,
      ),
    );
    await tester.pump();

    // 將空閒的 s4 拖到待處理的 s2 卡片中心並停留 200ms（> 140ms）後放開 → 合成一組，且待處理的 s2 排在最上層（較大 y）。
    final s4Center = tester.getCenter(find.byKey(const ValueKey('tab-card:s4')));
    final s2Center = tester.getCenter(find.byKey(const ValueKey('tab-card:s2')));
    final drag = await tester.startGesture(s4Center, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 16));
    await drag.moveTo(s2Center);
    await tester.pump(const Duration(milliseconds: 220));
    await drag.up();
    await tester.pump();

    expect(prefs.tabPiles.length, 2);
    expect(prefs.tabPiles['s2'], isNotNull);
    expect(prefs.tabPiles['s2'], prefs.tabPiles['s4']);
    final s4Top = tester.getTopLeft(find.byKey(const ValueKey('tab-card:s4'))).dy;
    final s2Top = tester.getTopLeft(find.byKey(const ValueKey('tab-card:s2'))).dy;
    expect(s2Top, greaterThan(s4Top));

    // 將 s1 向上快速拋出關閉標籤 → 顯示底部撤銷列，點擊「撤销」還原。
    final s1Center = tester.getCenter(find.byKey(const ValueKey('tab-card:s1')));
    final flick = await tester.startGesture(s1Center, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 10));
    await flick.moveBy(const Offset(0, -40));
    await tester.pump(const Duration(milliseconds: 16));
    await flick.moveBy(const Offset(0, -90));
    await tester.pump(const Duration(milliseconds: 16));
    await flick.up();
    await tester.pump();

    expect(find.text('2 个标签页'), findsOneWidget);
    expect(find.textContaining('已关闭标签页「修复重连状态」'), findsOneWidget);
    expect(find.bySemanticsLabel('撤销关闭标签页'), findsOneWidget);

    await tester.tap(find.text('撤销'));
    await tester.pump();
    expect(find.text('3 个标签页'), findsOneWidget);
    expect(find.byKey(const ValueKey('tab-card:s1')), findsOneWidget);
  });

  testWidgets('手機總覽（390×844）：頂欄下拉開啟、按鈕高度 ≥ 42px、卡片高 130／150、左滑關閉與撤銷', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = PagesApi({
      'GET /sessions': (_, _) => [for (final s in _sampleSessions()) s.toJson()],
      'GET /sessions/s1/transcript': (_, _) => {'available': false, 'events': <Object>[]},
      'GET /sessions/s4/transcript': (_, _) => {'available': false, 'events': <Object>[]},
    });
    final workspace = PagesWorkspace(api, sessions: _sampleSessions());
    final prefs = Prefs.memory();

    await tester.pumpWidget(
      _wrapApp(
        _OverviewHarness(
          mobile: true,
          workspace: workspace,
          prefs: prefs,
          initialIds: const ['s1', 's2', 's4'],
          initialActiveId: 's1',
        ),
        mobile: true,
        disableAnimations: true,
      ),
    );
    await tester.pump();

    // 頂欄標籤數量按鈕高度至少 42px。
    expect(tester.getSize(find.byType(MobileTabCountButton)).height, greaterThanOrEqualTo(42));

    // 在手機頂欄往下拉開啟總覽。
    final barCenter = tester.getCenter(find.byKey(const ValueKey('fake-mobile-topbar')));
    final pull = await tester.startGesture(barCenter);
    await tester.pump(const Duration(milliseconds: 16));
    await pull.moveBy(const Offset(0, 30));
    await tester.pump(const Duration(milliseconds: 16));
    await pull.moveBy(const Offset(0, 70));
    await tester.pump(const Duration(milliseconds: 16));
    await pull.up();
    await tester.pump();

    expect(find.text('3 个标签页'), findsOneWidget);
    // 一般卡高 130，待批准命令卡高 150，命令文字不被垂直裁切（至少 1 完整行高 18px），且「允许」「拒绝」按鈕高度皆 ≥ 42px。
    expect(tester.getSize(find.byKey(const ValueKey('tab-card:s1'))).height, 130);
    expect(tester.getSize(find.byKey(const ValueKey('tab-card:s2'))).height, 150);
    expect(tester.getSize(find.text('scripts/release-check.sh --verify')).height, greaterThanOrEqualTo(18));
    final allowButtonRect = tester.getRect(
      find.ancestor(of: find.text('允许'), matching: find.byType(GestureDetector)).first,
    );
    expect(allowButtonRect.height, greaterThanOrEqualTo(42));

    // 左滑關閉 s4 並點擊「撤销」恢復。
    final s4Center = tester.getCenter(find.byKey(const ValueKey('tab-card:s4')));
    final swipe = await tester.startGesture(s4Center);
    await tester.pump(const Duration(milliseconds: 16));
    await swipe.moveBy(const Offset(-80, 0));
    await tester.pump(const Duration(milliseconds: 16));
    await swipe.moveBy(const Offset(-120, 0));
    await tester.pump(const Duration(milliseconds: 16));
    await swipe.up();
    await tester.pump();

    expect(find.text('2 个标签页'), findsOneWidget);
    await tester.tap(find.text('撤销'));
    await tester.pump();
    expect(find.text('3 个标签页'), findsOneWidget);
  });

  testWidgets('同一條長命令在寬卡片完整顯示時給「允许」，在窄卡片與手機截斷時改為「打开处理」；長題目提問同理', (tester) async {
    // 三行命令：每行約 32 個等寬字元（Inconsolata 約 193px），在 300px 寬電腦卡（內寬 246px，3 行額度）完整放下；
    // 在 228px 窄電腦卡（內寬 174px，單行折行超過 3 行）與手機（最多 2 行）皆因截斷自動改為「打开处理」。
    const borderCommand =
        'cargo test --package core --bins\n'
        'cargo test --package auth --bins\n'
        'scripts/verify-release-bundle.sh';

    final cmdOnly = [
      pagesSession('cmd', {
        'name': '边界长度命令验证',
        'cli': {'state': 'waiting', 'since': pagesNow - 5000},
        'approval': {
          'id': 'ap-border',
          'tool': 'Bash',
          'summary': '验证多包测试',
          'detail': borderCommand,
          'detailKind': 'command',
        },
      }),
      pagesSession('idle1', {'name': '辅助标签一'}),
      pagesSession('idle2', {'name': '辅助标签二'}),
    ];
    final api = PagesApi({
      'GET /sessions': (_, _) => [for (final s in cmdOnly) s.toJson()],
      'GET /sessions/idle1/transcript': (_, _) => {'available': false, 'events': <Object>[]},
      'GET /sessions/idle2/transcript': (_, _) => {'available': false, 'events': <Object>[]},
    });
    final workspace = PagesWorkspace(api, sessions: cmdOnly);
    final prefs = Prefs.memory();

    // 1) 寬電腦視窗（1008 寬 → 3 欄 × 300px 寬卡片）：3 行完整放下，顯示「允许」與「拒绝」。
    tester.view.physicalSize = const Size(1008, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      _wrapApp(
        _OverviewHarness(
          mobile: false,
          workspace: workspace,
          prefs: prefs,
          initialIds: const ['cmd', 'idle1', 'idle2'],
          initialActiveId: 'idle1',
          initialOpen: true,
        ),
        mobile: false,
        disableAnimations: true,
      ),
    );
    await tester.pump();
    expect(find.text('允许'), findsOneWidget);
    expect(find.text('打开处理'), findsNothing);

    // 2) 窄電腦視窗（788 寬 → 3 欄 × 228px 窄卡片）：同一條命令折行超過 3 行，改為「打开处理」。
    tester.view.physicalSize = const Size(788, 860);
    await tester.pump();
    expect(find.text('允许'), findsNothing);
    expect(find.text('打开处理'), findsOneWidget);

    // 3) 手機視窗（390×844 → 待處理卡高 150、命令區最多 2 行）：同一條 3 行命令放不下，改為「打开处理」。
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpWidget(
      _wrapApp(
        _OverviewHarness(
          mobile: true,
          workspace: workspace,
          prefs: prefs,
          initialIds: const ['cmd', 'idle1', 'idle2'],
          initialActiveId: 'idle1',
          initialOpen: true,
        ),
        mobile: true,
        disableAnimations: true,
      ),
    );
    await tester.pump();
    expect(find.text('允许'), findsNothing);
    expect(find.text('打开处理'), findsOneWidget);

    // 4) 單題提問但題目過長被截斷時，同樣改為「打开处理」而不直接列出不完整上下文的選項。
    final longAsk = [
      pagesSession('askLong', {
        'name': '长题目确认',
        'cli': {'state': 'waiting', 'since': pagesNow - 4000},
        'approval': {
          'id': 'ap-long-q',
          'tool': 'AskUserQuestion',
          'summary': '迁移策略确认',
          'questions': [
            {
              'question': '检测到当前生产数据库存在三个历史分区的复合索引与待清理的归档表，若现在立刻执行在线重建将会在约十五分钟内持续占用写锁并阻塞定时同步任务，请选择本次维护窗口应当采用的执行方式？',
              'multiSelect': false,
              'options': [
                {'label': '立即执行'},
                {'label': '延后执行'},
              ],
            },
          ],
        },
      }),
    ];
    workspace.put(longAsk);
    tester.view.physicalSize = const Size(1008, 860);
    await tester.pumpWidget(
      _wrapApp(
        _OverviewHarness(
          mobile: false,
          workspace: workspace,
          prefs: prefs,
          initialIds: const ['askLong'],
          initialActiveId: 'askLong',
          initialOpen: true,
        ),
        mobile: false,
        disableAnimations: true,
      ),
    );
    await tester.pump();
    expect(find.text('立即执行'), findsNothing);
    expect(find.text('打开处理'), findsOneWidget);
  });
}
