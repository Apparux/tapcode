// 左側欄「团队协作」的成員列（聊天清單樣式）：兩行與一行的內容、未讀、上下文圓環、統籌排在最前、成員顏色，
// 以及列高在捲動、選單開著、按著、滑鼠移動時先不變。
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/member_color.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/pages/history_list.dart' show clearHistoryCache;
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/pages/team/team_member_chat_row.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/member_avatar.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';
import 'test_now.dart';

Session _session(
  String id, {
  String cli = 'idle',
  int ageMin = 5,
  bool unread = false,
  bool running = true,
  Map<String, Object?>? approval,
}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'agent': 'claude',
  'status': running ? 'running' : 'exited',
  'title': id,
  'createdAt': testNow - 7200000,
  'seenAt': unread ? testNow - 3600000 : testNow,
  'activity': {'lastOutputAt': testNow - ageMin * 60000},
  'cli': {'state': cli, 'since': testNow - ageMin * 60000},
  'approval': ?approval,
  'teamId': 't1',
  'memberName': id,
});

Map<String, Object?> _member(
  String id,
  String name, {
  String role = 'member',
  String agent = 'claude',
  String live = 'idle',
  int? color,
  String? code,
  String? title,
  String? activity,
  String? reply,
  int ageMin = 5,
  int? context,
}) => {
  'sessionId': id,
  'displayName': name,
  'role': role,
  'agent': agent,
  'liveState': live,
  'colorIndex': ?color,
  'taskCode': ?code,
  'taskTitle': ?title,
  'activity': activity == null ? null : {'kind': 'command', 'text': activity, 'at': testNow - ageMin * 60000},
  if (reply != null) 'latestReply': {'text': reply, 'at': testNow - ageMin * 60000},
  if (context != null) 'cliStatus': {'contextTokens': context * 2000, 'contextWindow': 200000},
};

TeamSummary _team(List<Map<String, Object?>> members) => TeamSummary.fromJson({
  'id': 't1',
  'name': '官网改版组',
  'projectId': 'p1',
  'status': 'active',
  'createdAt': testNow - 86400000,
  'updatedAt': testNow - 60000,
  'members': members,
  'stats': {'totalTasks': 6, 'doneTasks': 3, 'runningTasks': 2, 'waitingApprovals': 1},
});

/// 工作中、在等你、有未讀、目前開啟的各一位，另有空閒、休眠與尚未啟動的成員；統籌刻意不放在名冊第一位。
PagesWorkspace _workspace() {
  final workspace = PagesWorkspace(
    PagesApi({}),
    sessions: [
      _session('s-front', cli: 'busy', ageMin: 1),
      _session('s-lead', cli: 'busy', ageMin: 3),
      _session(
        's-back',
        cli: 'waiting',
        ageMin: 8,
        approval: {'id': 'a1', 'tool': 'Bash', 'summary': 'npm run migrate', 'at': testNow - 8 * 60000},
      ),
      _session('s-qa', unread: true, ageMin: 26),
      _session('s-design', ageMin: 95),
      _session('s-docs', ageMin: 180),
      _session('s-ops', running: false, ageMin: 600),
    ],
  );
  workspace.space
    ..projectsLoaded = true
    ..link = Link.online
    ..teams = [
      _team([
        _member(
          's-front',
          '前端主力',
          live: 'running',
          color: 0,
          code: 'T12',
          title: '导航栏改版',
          activity: 'flutter test test/nav_bar_test.dart',
          reply: '正在跑测试。',
          ageMin: 1,
          context: 46,
        ),
        _member(
          's-lead',
          '统筹',
          role: 'leader',
          live: 'running',
          reply: '## 进度\n\n已收到**前端主力**的截图，正在核对手机版。下一步合入。',
          ageMin: 3,
          context: 84,
        ),
        _member('s-back', '后端开发', agent: 'codex', live: 'waiting_approval', color: 3, code: 'T13', context: 31),
        _member('s-qa', '测试工程师', color: 4, reply: '回归已完成，共 48 项通过。', ageMin: 26, context: 12),
        _member('s-design', '界面设计', color: 2, code: 'T9', title: '首页配色与间距'),
        _member('s-docs', '文档编辑', agent: 'codex', color: 1, code: 'T11', title: '使用指南'),
        _member('s-ops', '运维', live: 'sleeping', color: 5),
        _member('pending:new', '数据分析', live: 'standby', color: 6),
      ]),
    ];
  return workspace;
}

Widget _app(
  PagesWorkspace workspace, {
  Brightness brightness = Brightness.light,
  bool mobile = false,
  bool still = false,
  String? activeId = 's-design',
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: still),
    child: UiScale(
      touch: mobile,
      child: TapThemeScope(
        brightness: brightness,
        child: Builder(
          builder: (context) => ColoredBox(color: TapTheme.colorsOf(context).sidebarBg, child: inner!),
        ),
      ),
    ),
  ),
  home: Sidebar(
    workspace: workspace,
    activeId: activeId,
    openIds: const {},
    mobile: mobile,
    onSelect: (_) {},
    onClose: () {},
    onNew: (_) {},
    onMissing: (_) {},
    onHidden: () {},
    onSelectTeam: (_) {},
  ),
);

Finder _row(String id) => find.byKey(ValueKey('team-member:t1:$id'));
Finder _in(String id, Finder matching) => find.descendant(of: _row(id), matching: matching);

/// 摘要更新：把 [id] 的即時狀態換掉再通知。
void _setLive(PagesWorkspace workspace, String id, String live, {String? reply}) {
  final team = workspace.space.teams.single;
  final members = [
    for (final member in team.members)
      member.sessionId != id
          ? member
          : TeamMember.fromJson(
              _member(id, member.displayName, live: live, color: member.colorIndex, reply: reply, ageMin: 0),
            ),
  ];
  workspace.space.teams = [
    TeamSummary(
      id: team.id,
      name: team.name,
      projectId: team.projectId,
      autoWorktree: team.autoWorktree,
      status: team.status,
      createdAt: team.createdAt,
      updatedAt: team.updatedAt,
      members: members,
      stats: team.stats,
    ),
  ];
  workspace.put([...workspace.sessions]);
}

void main() {
  setUp(clearHistoryCache);

  void view(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  for (final (device, size) in [('desktop', const Size(272, 620)), ('phone', const Size(340, 700))]) {
    final mobile = device == 'phone';
    // 頭像底色在深色另有混色比例，電腦與手機各拍一種深色即可（版面與淺色相同，只拍電腦）。
    for (final brightness in [Brightness.light, if (!mobile) Brightness.dark]) {
      testWidgets('成員列寫最新一句、時間與上下文用量：$device · ${brightness.name}', (tester) async {
        view(tester, size);
        await tester.pumpWidget(_app(_workspace(), brightness: brightness, mobile: mobile));
        await tester.pumpAndSettle();

        // 統籌排在最前（名冊裡是第二位），其餘照名冊。
        final tops = [
          for (final id in ['s-lead', 's-front', 's-back', 's-qa', 's-design', 's-docs'])
            tester.getTopLeft(_row(id)).dy,
        ];
        expect(tops, [...tops]..sort());

        expect(_in('s-lead', find.text('已收到前端主力的截图，正在核对手机版。')), findsOneWidget);
        expect(_in('s-front', find.text('flutter test test/nav_bar_test.dart')), findsOneWidget);
        expect(_in('s-front', find.text('1分钟')), findsOneWidget);
        expect(_in('s-back', find.text('待你处理')), findsOneWidget);
        expect(_in('s-back', find.text('运行 npm run migrate')), findsOneWidget);
        expect(_in('s-qa', find.text('回归已完成，共 48 项通过。')), findsOneWidget);
        expect(_in('s-design', find.text('T9 首页配色与间距')), findsOneWidget);
        // 空閒的維持一行：右邊照舊寫任務編號。
        expect(_in('s-docs', find.text('T11')), findsOneWidget);
        expect(_in('s-docs', find.text('T11 使用指南')), findsNothing);
        expect(tester.getSize(_row('s-docs')).height, lessThan(tester.getSize(_row('s-qa')).height));
        // 休眠與尚未啟動的收在「待命与未启动」。
        expect(_row('s-ops'), findsNothing);
        expect(find.text('待命与未启动 (2)'), findsOneWidget);

        // 未讀只有圓點、沒有數字；目前開啟的不算未讀。
        expect(_in('s-qa', find.byKey(const ValueKey('member-unread'))), findsOneWidget);
        expect(find.byKey(const ValueKey('member-unread')), findsOneWidget);
        // 沒有上下文資料的不畫圓環。
        expect(find.byKey(const ValueKey('member-context')), findsNWidgets(4));
        expect(_in('s-design', find.byKey(const ValueKey('member-context'))), findsNothing);

        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/sidebar_member_chat_${device}_${brightness.name}.png'),
        );
      });
    }
  }

  testWidgets('頭像用成員固定顏色，統籌用品牌色；兩行 26、一行 20', (tester) async {
    view(tester, const Size(272, 620));
    await tester.pumpWidget(_app(_workspace()));
    await tester.pumpAndSettle();
    final brand = TapTheme.colorsOf(tester.element(_row('s-lead'))).brand;
    MemberAvatar avatar(String id) => tester.widget<MemberAvatar>(_in(id, find.byType(MemberAvatar)));
    expect(avatar('s-lead').color, brand);
    expect(avatar('s-front').color, memberPaletteLight[0]);
    expect(avatar('s-docs').color, memberPaletteLight[1]);
    expect(avatar('s-front').size, moreOrLessEquals(26 * desktopPx));
    expect(avatar('s-docs').size, moreOrLessEquals(20 * desktopPx));
  });

  testWidgets('讀屏標籤維持「名稱，狀態」，說明念出最新一句、未讀、上下文與時間', (tester) async {
    view(tester, const Size(272, 620));
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(_app(_workspace()));
    await tester.pumpAndSettle();
    String hint(String label) => tester.getSemantics(find.bySemanticsLabel(label)).hint;
    expect(hint('后端开发，等你批准'), '待你处理：运行 npm run migrate，上下文已用 31%，8分钟');
    expect(hint('测试工程师，待命'), '回归已完成，共 48 项通过。，有新回复，上下文已用 12%，26分钟');
    handle.dispose();
  });

  group('列高切換', () {
    double height(WidgetTester tester) => tester.getSize(_row('s-docs')).height;

    testWidgets('以短動畫長高；減少動態效果時直接切換', (tester) async {
      view(tester, const Size(272, 620));
      for (final still in [false, true]) {
        final workspace = _workspace();
        await tester.pumpWidget(_app(workspace, still: still));
        await tester.pumpAndSettle();
        final before = height(tester);
        _setLive(workspace, 's-docs', 'running', reply: '开始编写。');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        final during = height(tester);
        await tester.pump(const Duration(milliseconds: 400));
        final after = height(tester);
        expect(after, greaterThan(before + 8));
        still ? expect(during, after) : expect(during, inExclusiveRange(before, after));
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('手指或滑鼠按著、清單捲動中先不變，放開後補上', (tester) async {
      view(tester, const Size(340, 420));
      final workspace = _workspace();
      await tester.pumpWidget(_app(workspace, mobile: true));
      await tester.pumpAndSettle();
      final before = height(tester);
      final finger = await tester.startGesture(tester.getCenter(_row('s-front')));
      await finger.moveBy(const Offset(0, -30));
      await tester.pump();
      _setLive(workspace, 's-docs', 'running', reply: '开始编写。');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(height(tester), before);
      await finger.up();
      await tester.pumpAndSettle();
      expect(height(tester), greaterThan(before + 8));
    });

    testWidgets('滑鼠在清單上移動時先不變，停住之後才切換', (tester) async {
      view(tester, const Size(272, 620));
      final workspace = _workspace();
      await tester.pumpWidget(_app(workspace));
      await tester.pumpAndSettle();
      final before = height(tester);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(_row('s-docs')));
      await mouse.moveBy(const Offset(3, 0));
      _setLive(workspace, 's-docs', 'running', reply: '开始编写。');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(height(tester), before);
      await tester.pump(RowHeightHold.settle);
      await tester.pumpAndSettle();
      expect(height(tester), greaterThan(before + 8));
      await mouse.removePointer();
    });

    testWidgets('右鍵選單開著時先不變，關上後切換', (tester) async {
      view(tester, const Size(640, 620));
      final workspace = _workspace();
      await tester.pumpWidget(_app(workspace));
      await tester.pumpAndSettle();
      final before = height(tester);
      final mouse = await tester.startGesture(
        tester.getCenter(_row('s-front')),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await mouse.up();
      await mouse.removePointer();
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      expect(find.text('进入会话'), findsOneWidget);
      _setLive(workspace, 's-docs', 'running', reply: '开始编写。');
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 400));
      expect(height(tester), before);
      await tester.tapAt(const Offset(630, 610));
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      expect(find.text('进入会话'), findsNothing);
      expect(height(tester), greaterThan(before + 8));
    });
  });
}
