// 團隊面板的畫面（pages/team/team_dashboard.dart）：四個分頁、篩選、指標卡、需求與批次
// 的時間文字、「需要处理」「进行中」兩段與待處理卡的互動、固定在頂部的分頁一排，與每個分頁的黃金截圖。
// 時間固定在 fixture 的 [dashboardNow]。
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team.dart' show TeamPendingParts, TeamSummary, TeamVerifyReport;
import 'package:tap_code/logic/team_dashboard.dart';
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/pages/team/team_dashboard.dart';
import 'package:tap_code/state/team_dashboard.dart';
import 'package:tap_code/theme/builtin_themes.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/charts/bar_list.dart' show BarFill;
import 'package:tap_code/ui/charts/chart_palette.dart';
import 'package:tap_code/ui/charts/line_chart.dart' show TrendLineChart;
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'reconnect_test.dart' show FakeApi;
import 'team_dashboard_blocks_fixture.dart' show sampleFullDashboardJson, sampleUsageJson;
import 'team_dashboard_fixture.dart';

/// 面板放在主題底色上；[pack] 預設 Claude（內建），null 給經典時傳 [classic]。
Widget dashboardHost(
  Widget child, {
  Brightness brightness = Brightness.light,
  ThemePack? pack,
  bool classic = false,
  bool touch = false,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, inner) => UiScale(
    touch: touch,
    child: TapThemeScope(
      brightness: brightness,
      pack: classic ? null : pack ?? builtinClaudePack,
      child: Builder(
        builder: (context) => ColoredBox(color: TapTheme.colorsOf(context).bg, child: inner!),
      ),
    ),
  ),
  home: child,
);

/// 主題商店的主題（測試夾具 test/fixtures/theme_tokens.json）。
ThemePack themePack(String id) {
  final fixture = jsonDecode(File('test/fixtures/theme_tokens.json').readAsStringSync()) as Map<String, dynamic>;
  final manifest = ((fixture['themes'] as Map)[id] as Map)['manifest'] as Map<String, dynamic>;
  return ThemePack(id: id, hash: 'test', build: checkTheme(id, manifest));
}

Future<T> atDashboardNow<T>(Future<T> Function() body) =>
    withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(dashboardNow)), body);

Future<(FakeApi, TeamDashboardController)> pumpDashboard(
  WidgetTester tester, {
  Size size = const Size(1280, 860),
  Brightness brightness = Brightness.light,
  bool touch = false,
  int pending = 2,
  TeamPendingParts? pendingParts,
  TeamSummary? team,
  TeamVerifyReport? verify,
  bool omitTeam = false,
  Map<String, dynamic>? json,
  Map<String, dynamic>? usageJson,
  List<String>? opened,
  VoidCallback? onOpenPending,
  List<String>? openedMembers,
  bool visible = true,
  double? sidePaneWidth,
  ThemePack? pack,
  bool classic = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final api = FakeApi()
    ..answer = (method, path) {
      if (path.contains('/dashboard/usage')) {
        return usageJson ?? (json == null ? sampleUsageJson() : const <String, dynamic>{});
      }
      return path.contains('/dashboard') ? json ?? sampleDashboardJson() : null;
    };
  final controller = TeamDashboardController(api: api, teamId: 't1', tz: 480);
  addTearDown(controller.dispose);
  Widget view = TeamDashboardView(
    controller: controller,
    pending: pending,
    pendingParts: pendingParts,
    team: omitTeam ? null : (team ?? sampleDashboardTeam()),
    verify: verify,
    onOpenTask: opened?.add,
    onOpenPending: onOpenPending,
    onOpenMember: openedMembers?.add,
    memberName: _names.get,
    visible: visible,
  );
  if (sidePaneWidth != null) {
    final inner = view;
    view = Builder(
      builder: (context) {
        final c = TapTheme.colorsOf(context);
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              width: sidePaneWidth,
              decoration: BoxDecoration(
                color: c.surface,
                border: Border(right: BorderSide(color: c.border)),
              ),
            ),
            Expanded(child: inner),
          ],
        );
      },
    );
  }
  await tester.pumpWidget(dashboardHost(view, brightness: brightness, touch: touch, pack: pack, classic: classic));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  return (api, controller);
}

/// 成員的名稱（頁面照團隊的成員找）。
const _names = {'s_fe': '前端', 's_be': '后端', 's_full': '全栈'};

extension on Map<String, String> {
  String? get(String id) => this[id];
}

Finder block(String name) => find.byKey(ValueKey('dashboard-block:$name'));

Future<void> golden(Finder finder, String name) =>
    expectLater(finder, matchesGoldenFile('goldens/team_dashboard_$name.png'));

/// 從時間範圍選單選一項（按鈕旁浮出的選單）。
Future<void> pickRange(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(const ValueKey('dashboard-range')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(find.text(label).last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

/// 換到面板的某一個分頁（點分頁一排對應的鍵，支援「成员 N/M」與「概览」琥珀點）。
Future<void> showTab(WidgetTester tester, DashboardTab tab) async {
  await tester.tap(find.byKey(ValueKey('dashboard-tab:${tab.name}')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

/// 每個分頁的區塊（概览：需要处理 ＋ 进行中 → 需求与批次 → 指标卡）。
const tabBlocks = {
  DashboardTab.overview: ['needs', 'running', 'requirements', 'headline'],
  DashboardTab.quality: ['verify-trend', 'reviews', 'flaky'],
  DashboardTab.efficiency: ['durations', 'verify-resources', 'spend'],
  DashboardTab.members: ['members'],
};

void main() {
  // 區塊級黃金截圖（7.3）：Claude 主題，只拍淺色（這幾塊沒有深色專屬處理，golden_tones.dart）；高畫布讓每個區塊都畫出來。
  const tall = Size(1280, 2200);
  for (final brightness in lightOnly) {
    final b = brightness.name;
    testWidgets('区块截图：需要处理、需求、指标卡（$b）', (tester) async {
      await atDashboardNow(() async {
        final (_, controller) = await pumpDashboard(tester, size: tall, brightness: brightness);
        await golden(block('headline'), 'headline_$b');
        await golden(block('needs'), 'open_$b');
        // 需求：展開 R3（顯示当前、时间、原话与子批次）與「未归类」。
        await tester.tap(find.byKey(const ValueKey('dashboard-progress:R:R3')));
        await tester.tap(find.byKey(const ValueKey('dashboard-progress:U')));
        await tester.pump();
        await golden(block('requirements'), 'progress_$b');
        controller.setVisible(false);
      });
    });

    testWidgets('区块截图：全部为 0 的指标卡（$b）', (tester) async {
      await atDashboardNow(() async {
        final (_, controller) = await pumpDashboard(
          tester,
          size: tall,
          brightness: brightness,
          json: emptyDashboardJson(),
          omitTeam: true,
          pending: 0,
        );
        await golden(block('headline'), 'headline_zero_$b');
        controller.setVisible(false);
      });
    });
  }

  // 照主題給色：指標卡另用經典（淺色）、Stripe 深色各一張。
  for (final (name, brightness, classic) in [
    ('classic_light', Brightness.light, true),
    ('stripe_dark', Brightness.dark, false),
  ]) {
    testWidgets('区块截图：照主题给色（$name）', (tester) async {
      await atDashboardNow(() async {
        final (_, controller) = await pumpDashboard(
          tester,
          size: tall,
          brightness: brightness,
          classic: classic,
          pack: classic ? null : themePack('stripe-style'),
        );
        await golden(block('headline'), 'headline_$name');
        controller.setVisible(false);
      });
    });
  }

  testWidgets('分页：四个分页，各页只有自己的区块；切换后记在控制器，换时间窗不回到概览', (tester) async {
    await atDashboardNow(() async {
      final (api, controller) = await pumpDashboard(
        tester,
        size: const Size(1280, 2000),
        json: sampleFullDashboardJson(),
        usageJson: sampleUsageJson(),
      );
      for (final tab in DashboardTab.values) {
        expect(find.byKey(ValueKey('dashboard-tab:${tab.name}')), findsOneWidget);
      }
      // 分頁列顯示「成员 N/M」；切到其他分頁且有待處理時「概览」旁出現琥珀點。
      expect(find.text('成员 3/4'), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-tab-overview-dot')), findsNothing);
      expect(find.text('甘特图'), findsNothing);
      for (final tab in DashboardTab.values) {
        await showTab(tester, tab);
        expect(controller.tab, tab);
        expect(
          find.byKey(const ValueKey('dashboard-tab-overview-dot')),
          tab == DashboardTab.overview ? findsNothing : findsOneWidget,
        );
        for (final (other, names) in tabBlocks.entries.map((e) => (e.key, e.value))) {
          for (final name in names) {
            expect(block(name), other == tab ? findsOneWidget : findsNothing, reason: '${tab.label} 的区块 $name');
          }
        }
      }
      final reads = api.requests.where((r) => !r.$2.contains('/usage')).length;
      // 換分頁不重讀；換時間窗重讀，分頁照舊。
      await pickRange(tester, '近 30 天');
      expect(api.requests.where((r) => !r.$2.contains('/usage')).length, reads + 1);
      expect(controller.tab, DashboardTab.members);
      controller.setVisible(false);
    });
  });

  testWidgets('概览：电脑两栏（需要处理｜进行中）→ 需求与当前批次一行收起 → 指标卡在最下方', (tester) async {
    await atDashboardNow(() async {
      final opened = <String>[];
      final (_, controller) = await pumpDashboard(tester, size: const Size(1280, 2200), opened: opened);
      expect(block('status-card'), findsNothing);
      final yNeeds = tester.getTopLeft(block('needs')).dy;
      final yRunning = tester.getTopLeft(block('running')).dy;
      final yReqs = tester.getTopLeft(block('requirements')).dy;
      final yHeadline = tester.getTopLeft(block('headline')).dy;
      // 電腦寬度 ≥ 760：「需要处理」與「进行中」兩欄並排（y 相同、左右分列）。
      expect(yNeeds, closeTo(yRunning, 1));
      expect(tester.getTopLeft(block('needs')).dx, lessThan(tester.getTopLeft(block('running')).dx));
      expect(yNeeds, lessThan(yReqs));
      expect(yReqs, lessThan(yHeadline));

      // 當前批次收斂在「需求与批次」頂部單行摘要，不另畫頂部狀態卡。
      expect(
        find.descendant(of: block('requirements'), matching: find.byKey(const ValueKey('dashboard-batch-summary'))),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('dashboard-batch-summary')),
          matching: find.text('B10 前后端 · 整合中 · 1/3'),
        ),
        findsOneWidget,
      );

      // 需要处理每項一行、最嚴重原因 +N，整列高度至少 40，右側附快捷按鈕。
      expect(find.byKey(const ValueKey('dashboard-open-line:T311:已停止，未汇报 +1')), findsOneWidget);
      expect(tester.getSize(find.byKey(const ValueKey('dashboard-needs-item:T311'))).height, greaterThanOrEqualTo(40));
      expect(find.byKey(const ValueKey('dashboard-needs-action:T311')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('dashboard-needs-action:T311')));
      expect(opened, ['id_T311']);

      // 進行中兩行：含即時「当前：…」步驟
      expect(find.text('进行中 2'), findsOneWidget);
      expect(
        find.descendant(of: block('running'), matching: find.text('当前：flutter test test/team_dashboard_test.dart')),
        findsOneWidget,
      );

      // 需求与批次：開放需求依急迫度排序（R4 等待你批准 排在 R3 严重卡住 前面），預設收起為一行；已完成合成「已完成 1 项」
      final yR4 = tester.getTopLeft(find.byKey(const ValueKey('dashboard-progress:R:R4'))).dy;
      final yR3 = tester.getTopLeft(find.byKey(const ValueKey('dashboard-progress:R:R3'))).dy;
      expect(yR4, lessThan(yR3), reason: '等待你批准（R4）急迫度高于卡住（R3）');
      expect(find.byKey(const ValueKey('dashboard-req-detail:R3')), findsNothing, reason: '默认收起为一行');
      expect(find.byKey(const ValueKey('dashboard-progress:B:B7')), findsNothing, reason: '批次默认收在需求详情内');
      expect(find.byKey(const ValueKey('dashboard-progress:B:B9')), findsOneWidget, reason: '跨需求进行中批次每批一行');
      expect(find.text('已完成 1 项'), findsOneWidget);
      // 點開 R3 後顯示当前、时间、原话與子批次，切分頁回來展開狀態仍保留
      await tester.tap(find.byKey(const ValueKey('dashboard-progress:R:R3')));
      await tester.pump();
      expect(find.byKey(const ValueKey('dashboard-req-detail:R3')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-progress:B:B7')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('dashboard-req-detail:R3')),
          matching: find.text('当前：flutter test test/team_dashboard_test.dart'),
        ),
        findsOneWidget,
      );
      await showTab(tester, DashboardTab.quality);
      await showTab(tester, DashboardTab.overview);
      expect(find.byKey(const ValueKey('dashboard-req-detail:R3')), findsOneWidget, reason: '切换分页后展开状态保留');

      // 展開「已完成 1 项」再展開 R2，看得到用時與已合入提交編號
      await tester.tap(find.byKey(const ValueKey('dashboard-progress:completed')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('dashboard-progress:R:R2')));
      await tester.pump();
      expect(find.descendant(of: block('requirements'), matching: find.textContaining('已完成 · 用时')), findsOneWidget);
      expect(find.descendant(of: block('requirements'), matching: find.textContaining('提交 a4e4f15')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-block:gantt')), findsNothing);
      controller.setVisible(false);
    });
  });

  testWidgets('无待处理时不画「需要处理」；旧后端缺 requirementId／batchId 时需求展开不写「当前」', (tester) async {
    await atDashboardNow(() async {
      final json = sampleDashboardJson();
      final progress = json['progress'] as Map<String, dynamic>;
      progress['open'] = [
        {
          'taskId': 'id_T320',
          'code': 'T320',
          'title': '面板骨架',
          'assignee': 's_fe',
          'status': 'running',
          'delivered': ago(4 * 3600 * 1000),
          'incidents': <Object>[],
          'blockedSince': null,
          'waitingApproval': false,
        },
      ];
      final (_, controller) = await pumpDashboard(tester, size: const Size(1280, 1800), json: json, pending: 0);
      expect(block('needs'), findsNothing, reason: '没有待处理事项时不画「需要处理」');
      expect(block('running'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('dashboard-progress:R:R3')));
      await tester.pump();
      expect(
        find.descendant(of: block('requirements'), matching: find.textContaining('当前：')),
        findsNothing,
        reason: '旧后端没有 requirementId／batchId 时，需求主题退回不显示「当前：…」',
      );
      controller.setVisible(false);
    });
  });

  testWidgets('电脑：时间范围选单、底部指标卡（3 张）、需要处理与进行中独立区块', (tester) async {
    await atDashboardNow(() async {
      final opened = <String>[];
      final (api, controller) = await pumpDashboard(tester, size: const Size(1280, 2000), opened: opened);
      expect(find.text('近 7 天'), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-kpi:任务完成')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-kpi:首次通过率')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-kpi:返工率')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-kpi:待处理')), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-pending-dot')), findsNothing);
      expect(find.text('任务处理中位'), findsNothing, reason: '处理时长在「效率与资源」');
      expect(find.text('平均 1.4 轮'), findsOneWidget, reason: '返工率卡片写平均返工轮数（T368）');
      expect(
        find.descendant(of: block('needs'), matching: find.text('4 项')),
        findsOneWidget,
        reason: 'T311 两件事故、T330 等你批准、T325 暂停，共 4 项',
      );
      expect(find.descendant(of: block('needs'), matching: find.text('需要处理')), findsOneWidget);
      expect(find.descendant(of: block('running'), matching: find.text('进行中 2')), findsOneWidget);
      expect(find.textContaining('T311'), findsWidgets);
      // 換時間窗：馬上重讀、帶新的 range（分別核對主面板與用量請求，避免兩者混在一起）。
      expect(find.text('近 7 天'), findsOneWidget, reason: '时间范围是一个按钮，不再一排四个');
      expect(find.text('近 30 天'), findsNothing);
      await pickRange(tester, '近 30 天');
      expect(api.requests.any((r) => !r.$2.contains('/usage') && r.$2.contains('range=30d')), isTrue);
      expect(api.requests.any((r) => r.$2.contains('/dashboard/usage') && r.$2.contains('range=30d')), isTrue);
      expect(controller.range.query, '30d');
      await tester.tap(find.byKey(const ValueKey('dashboard-needs-item:T311')));
      expect(opened, ['id_T311']);
      controller.setVisible(false);
    });
  });

  testWidgets('首次直接可见（无预读资料）：用量只请求一次，且更新时间照 window.tz 显示', (tester) async {
    await atDashboardNow(() async {
      final (api, controller) = await pumpDashboard(
        tester,
        json: sampleFullDashboardJson(),
        usageJson: sampleUsageJson(),
      );
      expect(
        api.requests.where((r) => r.$2.contains('/dashboard/usage')),
        hasLength(1),
        reason: 'initState 呼叫 setVisible(true) 通知监听时不应重复触发第二次用量请求（R3）',
      );
      // dashboardNow 在 tz=480（UTC+8）为 15:25，不受跑测试机器系统时区影响。
      expect(find.textContaining('更新于 15:25'), findsOneWidget);
      controller.setVisible(false);
    });
  });

  testWidgets('可见性懒加载：visible=false 时不触发主面板与用量扫描，首次可见才读最新时间窗', (tester) async {
    await atDashboardNow(() async {
      final api = FakeApi()
        ..answer = (method, path) => path.contains('/dashboard/usage') ? sampleUsageJson() : sampleFullDashboardJson();
      final controller = TeamDashboardController(api: api, teamId: 't1', tz: 480);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        dashboardHost(TeamDashboardView(controller: controller, pending: 2, visible: false, memberName: _names.get)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(api.requests, isEmpty, reason: '面板藏起时不读主面板也不扫用量');

      // 不可见期间切换时间窗也不发用量扫描。
      controller.setRange(DashboardRange.month);
      await tester.pump();
      expect(api.requests.where((r) => r.$2.contains('/dashboard/usage')), isEmpty);

      // 首次切到可见后，才发出主面板与 30d 用量请求。
      await tester.pumpWidget(
        dashboardHost(TeamDashboardView(controller: controller, pending: 2, visible: true, memberName: _names.get)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(api.requests.where((r) => r.$2.contains('/dashboard/usage') && r.$2.contains('range=30d')), hasLength(1));
      controller.setVisible(false);
    });
  });

  testWidgets('成员分页：点成员名称触发 onOpenMember', (tester) async {
    await atDashboardNow(() async {
      final openedMembers = <String>[];
      final (_, controller) = await pumpDashboard(
        tester,
        size: const Size(1280, 2000),
        json: sampleFullDashboardJson(),
        usageJson: sampleUsageJson(),
        openedMembers: openedMembers,
      );
      await showTab(tester, DashboardTab.members);
      await tester.tap(find.byKey(const ValueKey('dashboard-member:s_fe')));
      expect(openedMembers, ['s_fe']);
      controller.setVisible(false);
    });
  });

  // 每個分頁的整頁截圖：電腦 1280×1600、手機 390×2400。品質與效率頁有圖表與深色專屬的底色，拍淺色與深色；
  // 概览與成员只拍淺色（golden_tones.dart）。
  for (final tab in DashboardTab.values) {
    final charts = tab == DashboardTab.quality || tab == DashboardTab.efficiency;
    for (final brightness in charts ? Brightness.values : lightOnly) {
      final b = brightness.name;
      testWidgets('分页截图：${tab.label}，电脑（$b）', (tester) async {
        await atDashboardNow(() async {
          final (_, controller) = await pumpDashboard(
            tester,
            size: const Size(1280, 1600),
            brightness: brightness,
            json: sampleFullDashboardJson(),
            usageJson: sampleUsageJson(),
          );
          await showTab(tester, tab);
          await golden(find.byType(MaterialApp), 'tab_${tab.name}_desktop_$b');
          controller.setVisible(false);
        });
      });

      testWidgets('分页截图：${tab.label}，手机（$b）', (tester) async {
        await atDashboardNow(() async {
          final (_, controller) = await pumpDashboard(
            tester,
            size: const Size(390, 2400),
            brightness: brightness,
            touch: true,
            json: sampleFullDashboardJson(),
            usageJson: sampleUsageJson(),
          );
          await showTab(tester, tab);
          await golden(find.byType(MaterialApp), 'tab_${tab.name}_phone_$b');
          controller.setVisible(false);
        });
      });
    }
  }

  testWidgets('整页单栏：电脑 1000 宽开启侧栏后主区窄于 760 自动切单栏', (tester) async {
    await atDashboardNow(() async {
      final (_, controller) = await pumpDashboard(
        tester,
        size: const Size(1000, 1600),
        sidePaneWidth: 260,
        json: sampleFullDashboardJson(),
        usageJson: sampleUsageJson(),
      );
      await golden(find.byType(MaterialApp), 'narrow_desktop_light');
      controller.setVisible(false);
    });
  });

  testWidgets('刚建立没有资料的团队：不画空的区块，各分页只写一行说明', (tester) async {
    await atDashboardNow(() async {
      final (_, desktop) = await pumpDashboard(
        tester,
        size: const Size(1280, 1000),
        pending: 0,
        json: emptyDashboardJson(),
        usageJson: const <String, dynamic>{},
      );
      expect(block('status-card'), findsNothing);
      expect(block('needs'), findsNothing);
      expect(block('running'), findsNothing);
      expect(block('requirements'), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-overview-empty')), findsOneWidget);
      expect(find.text('尚未登记需求与批次，也没有进行中的任务'), findsOneWidget);
      await golden(find.byType(MaterialApp), 'empty_desktop_light');
      for (final tab in [DashboardTab.quality, DashboardTab.efficiency]) {
        await showTab(tester, tab);
        expect(find.byKey(const ValueKey('dashboard-tab-empty')), findsOneWidget, reason: tab.label);
      }
      await golden(find.byType(MaterialApp), 'empty_efficiency_desktop_light');
      desktop.setVisible(false);

      final (_, phone) = await pumpDashboard(
        tester,
        size: const Size(390, 1200),
        touch: true,
        pending: 0,
        json: emptyDashboardJson(),
        usageJson: const <String, dynamic>{},
      );
      await golden(find.byType(MaterialApp), 'empty_phone_light');
      phone.setVisible(false);
    });
  });

  testWidgets('读屏：需求与需要处理整列念出完整状态，切换分页后概览标出待处理项数', (tester) async {
    final semantics = tester.ensureSemantics();
    await atDashboardNow(() async {
      final (_, controller) = await pumpDashboard(tester, size: const Size(1280, 2200));
      expect(find.bySemanticsLabel(RegExp(r'^R3 团队面板，卡住，完成')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp(r'^T311 数据接口 · 全栈，已停止，未汇报')), findsOneWidget);
      await showTab(tester, DashboardTab.quality);
      expect(find.bySemanticsLabel('概览，有 4 项待处理'), findsOneWidget);
      controller.setVisible(false);
    });
    semantics.dispose();
  });

  testWidgets('需要处理：统筹自己的待处理与归不了类的差额合计一致，整列与快捷按钮走 onOpenPending', (tester) async {
    await atDashboardNow(() async {
      var pendingOpened = 0;
      final (_, controller) = await pumpDashboard(
        tester,
        size: const Size(1280, 800),
        pending: 6,
        pendingParts: (approvals: const {}, members: const {}, leader: 1),
        onOpenPending: () => pendingOpened++,
      );
      expect(block('status-card'), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-kpi:待处理')), findsNothing);
      // 任務清單 4 项、統籌直接給的 1 项，剩下的 1 项歸不了類：三者相加跟狀態列的 6 项一樣。
      expect(find.descendant(of: block('needs'), matching: find.text('6 项')), findsOneWidget);
      expect(find.text('统筹的待处理 1 项'), findsOneWidget);
      expect(find.text('其他待处理 1 项'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey('dashboard-open-leader')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('dashboard-open-leader')));
      expect(pendingOpened, 1);
      await tester.ensureVisible(find.byKey(const ValueKey('dashboard-open-other')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('dashboard-open-other')));
      expect(pendingOpened, 2);
      await tester.tap(
        find.descendant(of: find.byKey(const ValueKey('dashboard-open-leader')), matching: find.text('去处理')),
      );
      expect(pendingOpened, 3);
      controller.setVisible(false);
    });
  });

  testWidgets('成员有审批、看守尚未建立异常：任务排进「需要处理」写「等待你批准」，不算成统筹的', (tester) async {
    await atDashboardNow(() async {
      // T320 在接口裡只是「处理中」（沒有事故、沒有 waitingApproval），時間線上有它的成員發出的 1 件審批。
      final (_, controller) = await pumpDashboard(
        tester,
        size: const Size(1280, 2000),
        pending: 5,
        pendingParts: (approvals: const {'id_T320': 1}, members: const {}, leader: 0),
      );
      expect(find.byKey(const ValueKey('dashboard-open-leader')), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-open-other')), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-open-line:T320:等待你批准')), findsOneWidget);
      expect(find.descendant(of: block('needs'), matching: find.textContaining('T320 面板骨架')), findsOneWidget);
      expect(find.descendant(of: block('running'), matching: find.text('进行中 1')), findsOneWidget);
      expect(find.descendant(of: block('needs'), matching: find.text('5 项')), findsOneWidget);
      controller.setVisible(false);
    });
  });

  testWidgets('没写任务的成员审批照成员分列（不推断归到哪一项任务），数字与状态栏一致', (tester) async {
    await atDashboardNow(() async {
      var pendingOpened = 0;
      // 前端（s_fe）手上有 T325（暫停）、T320（处理中）、T321（尚未送达）三項未結束任務；審批事件沒寫任務。
      final (_, controller) = await pumpDashboard(
        tester,
        size: const Size(1280, 2000),
        pending: 6,
        pendingParts: (approvals: const {}, members: const {'s_fe': 2}, leader: 0),
        onOpenPending: () => pendingOpened++,
      );
      expect(find.text('前端的审批 2 项'), findsOneWidget);
      expect(find.descendant(of: block('needs'), matching: find.text('6 项')), findsOneWidget);
      expect(find.descendant(of: block('running'), matching: find.text('进行中 2')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-open-other')), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-open-leader')), findsNothing);
      // 沒有任何任務被標成等你批准：T321 仍寫「尚未送达」。
      expect(find.byKey(const ValueKey('dashboard-open-line:T320:等待你批准')), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-open-line:T321:尚未送达')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('dashboard-open-member:s_fe')));
      expect(pendingOpened, 1);
      controller.setVisible(false);
    });
  });

  testWidgets('同一任务同时有审批与「等待批准」异常时只算一项', (tester) async {
    await atDashboardNow(() async {
      final json = sampleDashboardJson();
      final open = (json['progress'] as Map)['open'] as List;
      final t330 = open.cast<Map>().firstWhere((task) => task['code'] == 'T330');
      t330['incidents'] = <Object>[
        {'id': 'inc_wait', 'kind': 'awaitingApproval', 'since': null, 'reason': '成员正在等待批准'},
      ];
      // 狀態列：T311 兩件事故、T325 暫停、T330 的審批（同一件的事故不另算）= 4。
      final (_, controller) = await pumpDashboard(
        tester,
        size: const Size(1280, 2000),
        pending: 4,
        json: json,
        pendingParts: (approvals: const {'id_T330': 1}, members: const {}, leader: 0),
      );
      expect(find.descendant(of: block('needs'), matching: find.text('4 项')), findsOneWidget);
      expect(find.descendant(of: block('running'), matching: find.text('进行中 2')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-open-other')), findsNothing);
      // 等你的事故已寫了原因，不再另寫一條「等待你批准」。
      expect(find.byKey(const ValueKey('dashboard-open-line:T330:等待你批准')), findsNothing);
      expect(find.textContaining('成员正在等待批准'), findsOneWidget);
      controller.setVisible(false);
    });
  });

  testWidgets('需要处理：没有进行中的任务但统筹有待处理时只显示统筹一列，都没有时显示空态', (tester) async {
    await atDashboardNow(() async {
      var pendingOpened = 0;
      final (_, controller) = await pumpDashboard(
        tester,
        json: emptyDashboardJson(),
        omitTeam: true,
        usageJson: const <String, dynamic>{},
        pending: 1,
        pendingParts: (approvals: const {}, members: const {}, leader: 1),
        onOpenPending: () => pendingOpened++,
      );
      expect(block('needs'), findsOneWidget);
      expect(find.text('统筹的待处理 1 项'), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-open-other')), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-overview-empty')), findsNothing);
      await tester.tap(
        find.descendant(of: find.byKey(const ValueKey('dashboard-open-leader')), matching: find.text('去处理')),
      );
      expect(pendingOpened, 1);
      controller.setVisible(false);

      final (_, none) = await pumpDashboard(
        tester,
        json: emptyDashboardJson(),
        omitTeam: true,
        usageJson: const <String, dynamic>{},
        pending: 0,
      );
      expect(block('needs'), findsNothing);
      expect(block('running'), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-overview-empty')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-kpi:待处理')), findsNothing);
      none.setVisible(false);
    });
  });

  testWidgets('分页一排固定在顶部：往下卷之后仍在原位置，卷动中马上点分页也换得过去', (tester) async {
    await atDashboardNow(() async {
      final (_, controller) = await pumpDashboard(
        tester,
        size: const Size(390, 700),
        touch: true,
        json: sampleFullDashboardJson(),
        usageJson: sampleUsageJson(),
      );
      final tabs = find.byKey(const ValueKey('dashboard-tabs'));
      final before = tester.getTopLeft(tabs);
      await tester.fling(find.byKey(const ValueKey('dashboard-scroll')), const Offset(0, -500), 2000);
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.getTopLeft(tabs), before, reason: '分页一排不跟内容卷走');
      await showTab(tester, DashboardTab.quality);
      expect(controller.tab, DashboardTab.quality, reason: '卷动中的第一下点击不被吃掉');
      await tester.pumpAndSettle();
      controller.setVisible(false);
    });
  });

  testWidgets('手机：一排放不下时分页那一部分横向卷动，时间范围与刷新固定在右边', (tester) async {
    await atDashboardNow(() async {
      // 很窄的画面（260 宽）：四个分页加上时间范围与刷新放不下。
      final (_, controller) = await pumpDashboard(
        tester,
        size: const Size(260, 700),
        touch: true,
        json: emptyDashboardJson(),
        usageJson: const <String, dynamic>{},
        pending: 0,
      );
      final scroller = find.byKey(const ValueKey('dashboard-tabs-scroll'));
      expect(tester.widget<SingleChildScrollView>(scroller).scrollDirection, Axis.horizontal);
      final position = tester
          .state<ScrollableState>(find.descendant(of: scroller, matching: find.byType(Scrollable)))
          .position;
      expect(position.maxScrollExtent, greaterThan(0), reason: '一排放不下时可以横向卷动');
      final range = tester.getTopRight(find.byKey(const ValueKey('dashboard-range')));
      expect(range.dx, lessThanOrEqualTo(260));
      await tester.drag(scroller, const Offset(-300, 0));
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(0));
      expect(tester.getTopRight(find.byKey(const ValueKey('dashboard-range'))), range, reason: '时间范围不跟着卷');
      controller.setVisible(false);
    });
  });

  testWidgets('手机：分页每一格至少 36 宽高，格与格之间也点得到', (tester) async {
    await atDashboardNow(() async {
      final (_, controller) = await pumpDashboard(tester, size: const Size(390, 844), touch: true);
      final quality = find.descendant(of: find.byKey(const ValueKey('dashboard-tabs')), matching: find.text('质量'));
      final members = find.byKey(const ValueKey('dashboard-tab:members'));
      final cell = find.descendant(of: members, matching: find.byType(GestureDetector)).first;
      final size = tester.getSize(cell);
      expect(size.width, greaterThanOrEqualTo(36));
      expect(size.height, greaterThanOrEqualTo(36));
      // 點「质量」字的右邊 7 個像素（原本兩格之間的空隙）。
      final rect = tester.getRect(quality);
      await tester.tapAt(Offset(rect.right + 7, rect.center.dy));
      await tester.pump();
      expect(controller.tab, DashboardTab.quality);
      controller.setVisible(false);
    });
  });

  testWidgets('手机：第一屏可见需要处理与进行中的「当前」，内容高度大幅精简；指标卡缩成一行点往「质量」', (tester) async {
    await atDashboardNow(() async {
      final (_, controller) = await pumpDashboard(
        tester,
        size: const Size(390, 844),
        touch: true,
        json: sampleFullDashboardJson(),
        usageJson: sampleUsageJson(),
      );
      expect(find.text('7 天'), findsOneWidget);
      // 第一屏直接看得到需要处理與進行中的「当前：…」，不另畫頂部狀態卡。
      expect(block('status-card'), findsNothing);
      expect(tester.getTopLeft(block('needs')).dy, lessThan(220));
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('dashboard-running-step:T320'))).dy,
        lessThan(844),
        reason: '手机第一屏 390×844 无需卷动即可看到进行中任务的「当前」步骤',
      );
      // 手機概覽捲動內容高度顯著低於改版前的 1357px，且收緊列距後低於 820px
      final bodyHeight = tester.getSize(find.byKey(const ValueKey('dashboard-tab-body:overview'))).height;
      expect(bodyHeight, lessThan(820), reason: '收紧列距后手机概览内容高度应显著低于改版前的 1357px，实际 $bodyHeight');
      // 相鄰需求列緊貼分隔線（不含 UsageSection 雙邊 10px 空白）
      final r4Top = tester.getTopLeft(find.byKey(const ValueKey('dashboard-progress:R:R4'))).dy;
      final r3Top = tester.getTopLeft(find.byKey(const ValueKey('dashboard-progress:R:R3'))).dy;
      expect(r3Top - r4Top, lessThan(48), reason: '单行需求列距应收紧，实际 ${r3Top - r4Top}');
      // 觸控目標高度至少 40：需要处理、进行中、已完成、未归类
      expect(tester.getSize(find.byKey(const ValueKey('dashboard-needs-item:T311'))).height, greaterThanOrEqualTo(40));
      expect(
        tester.getSize(find.byKey(const ValueKey('dashboard-running-item:T320'))).height,
        greaterThanOrEqualTo(40),
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('dashboard-progress:completed'))).height,
        greaterThanOrEqualTo(40),
      );
      expect(tester.getSize(find.byKey(const ValueKey('dashboard-progress:U'))).height, greaterThanOrEqualTo(40));
      // 指標卡在最下方縮成一行，點了切換到「质量」分頁
      final compact = find.byKey(const ValueKey('dashboard-headline-compact'));
      expect(compact, findsOneWidget);
      expect(find.text('近 7 天：完成 46 · 首次通过 72% · 返工 25%'), findsOneWidget);
      await tester.ensureVisible(compact);
      await tester.pumpAndSettle();
      await tester.tap(compact);
      await tester.pumpAndSettle();
      expect(controller.tab, DashboardTab.quality);
      controller.setVisible(false);
    });
  });

  testWidgets('配色：Claude 深色下推进中与等待你批准不撞色、进度条统一用第 3 阶、暂停为灰色、验证已中断不用琥珀', (tester) async {
    await atDashboardNow(() async {
      final json = sampleDashboardJson();
      final progress = json['progress'] as Map<String, dynamic>;
      progress['requirements'] = [
        {
          'id': 'R1',
          'title': '推进中需求',
          'status': 'open',
          'tasks': {'total': 4, 'done': 1, 'cancelled': 0, 'open': 3, 'stuck': 0},
        },
        {
          'id': 'R2',
          'title': '等批准需求',
          'status': 'open',
          'tasks': {'total': 2, 'done': 0, 'cancelled': 0, 'open': 2, 'stuck': 0},
        },
        {
          'id': 'R3',
          'title': '仅暂停需求',
          'status': 'open',
          'tasks': {'total': 2, 'done': 0, 'cancelled': 0, 'open': 2, 'stuck': 0},
        },
      ];
      progress['batches'] = [
        {
          'id': 'B10',
          'requirementId': 'R1',
          'title': '整合批次',
          'status': 'integrating',
          'startedAt': ago(3600 * 1000),
          'tasks': {'total': 3, 'done': 1, 'cancelled': 0, 'open': 2, 'stuck': 0},
        },
      ];
      progress['open'] = [
        {
          'taskId': 'id_T320',
          'code': 'T320',
          'title': '推进任务',
          'assignee': 's_fe',
          'requirementId': 'R1',
          'batchId': 'B10',
          'status': 'running',
          'delivered': ago(10 * 60000),
          'incidents': <Object>[],
          'blockedSince': null,
          'waitingApproval': false,
        },
        {
          'taskId': 'id_T330',
          'code': 'T330',
          'title': '审批任务',
          'assignee': 's_be',
          'requirementId': 'R2',
          'batchId': 'B10',
          'status': 'waiting_approval',
          'delivered': ago(10 * 60000),
          'incidents': <Object>[],
          'blockedSince': null,
          'waitingApproval': true,
        },
        {
          'taskId': 'id_T325',
          'code': 'T325',
          'title': '暂停任务',
          'assignee': 's_fe',
          'requirementId': 'R3',
          'batchId': 'B10',
          'status': 'blocked',
          'delivered': ago(10 * 60000),
          'incidents': <Object>[],
          'blockedSince': ago(5 * 60000),
          'waitingApproval': false,
        },
      ];
      // 驗證已中斷（TeamBatchPhase.interrupted）
      final interruptedVerify = TeamVerifyReport.fromJson({
        'verify': [
          {'name': '后端测试'},
        ],
        'jobs': [
          {
            'id': 'j-int',
            'name': '后端测试',
            'status': 'interrupted',
            'contentHash': 'snap-1',
            'commit': 'abc1234',
            'queuedAt': ago(20 * 60000),
            'finishedAt': ago(10 * 60000),
            'requesters': ['s_lead'],
            'requests': {'s_lead': ago(20 * 60000)},
          },
        ],
      });
      final (_, controller) = await pumpDashboard(
        tester,
        size: const Size(1280, 1800),
        brightness: Brightness.dark,
        json: json,
        verify: interruptedVerify,
      );
      final ctx = tester.element(find.byType(TeamDashboardView));
      final colors = TapTheme.colorsOf(ctx);
      final palette = chartPalette(ctx);

      // 1) Claude 深色下「推进中」用 fg2（非品牌色），「等待你批准」用 warning（琥珀），兩者明確不同。
      final inProgText = tester.widget<Text>(
        find.descendant(of: find.byKey(const ValueKey('dashboard-progress:R:R1')), matching: find.text('推进中')),
      );
      final waitText = tester.widget<Text>(
        find.descendant(of: find.byKey(const ValueKey('dashboard-progress:R:R2')), matching: find.text('等待你批准')),
      );
      expect(inProgText.style?.color, colors.fg2);
      expect(inProgText.style?.color, isNot(colors.brand));
      expect(waitText.style?.color, colors.warning);
      expect(inProgText.style?.color, isNot(waitText.style?.color));

      // 2) 只有暫停任務的需求顯示灰色「已暂停」，不是紅色「卡住」。
      final pausedText = tester.widget<Text>(
        find.descendant(of: find.byKey(const ValueKey('dashboard-progress:R:R3')), matching: find.text('已暂停')),
      );
      expect(pausedText.style?.color, colors.fg2);
      expect(
        find.descendant(of: find.byKey(const ValueKey('dashboard-progress:R:R3')), matching: find.text('卡住')),
        findsNothing,
      );

      // 3) 需求与批次頂部當前批次摘要在「验证已中断」時使用 circleStop／fg2，不用琥珀色 warning。
      final (_, interruptedOnly) = await pumpDashboard(
        tester,
        size: const Size(1280, 1400),
        brightness: Brightness.dark,
        json: {
          ...json,
          'progress': {
            ...(json['progress'] as Map<String, dynamic>),
            'open': [
              (progress['open'] as List).first, // 僅留推進中 T320
            ],
          },
        },
        pending: 0,
        verify: interruptedVerify,
      );
      final batchSummary = find.byKey(const ValueKey('dashboard-batch-summary'));
      expect(batchSummary, findsOneWidget);
      final batchIcons = tester.widgetList<TapIconView>(
        find.descendant(of: batchSummary, matching: find.byType(TapIconView)),
      );
      expect(batchIcons.any((v) => v.icon == TapIcon.circleStop && v.color == colors.fg2), isTrue);
      expect(batchIcons.any((v) => v.color == colors.warning), isFalse);

      // 4) 進行中任務的「当前：…」圖示使用中性 mutedFg，不把品牌色當狀態色。
      final stepIcon = tester.widget<TapIconView>(
        find.descendant(
          of: find.byKey(const ValueKey('dashboard-running-step:T320')),
          matching: find.byType(TapIconView),
        ),
      );
      expect(stepIcon.color, colors.mutedFg);

      // 5) 當前批次摘要與所有需求進度條統一使用色階第 3 階（palette.ramp[2]）。
      final batchBars = tester.widgetList<BarFill>(find.descendant(of: batchSummary, matching: find.byType(BarFill)));
      expect(batchBars, isNotEmpty);
      for (final bar in batchBars) {
        expect(bar.color, palette.ramp[2]);
      }
      for (final id in ['R1', 'R2', 'R3']) {
        final bar = tester.widget<BarFill>(
          find.descendant(of: find.byKey(ValueKey('dashboard-progress:R:$id')), matching: find.byType(BarFill)),
        );
        expect(bar.color, palette.ramp[2]);
      }
      interruptedOnly.setVisible(false);
      controller.setVisible(false);
    });
  });

  testWidgets('同任务实时步骤推送按 800ms 尾缘节流，任务结构变化立即更新', (tester) async {
    var fakeMs = dashboardNow;
    await withClock(Clock(() => DateTime.fromMillisecondsSinceEpoch(fakeMs)), () async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final api = FakeApi()
        ..answer = (method, path) {
          if (path.contains('/dashboard/usage')) return sampleUsageJson();
          if (path.contains('/dashboard')) return sampleDashboardJson();
          return null;
        };
      final controller = TeamDashboardController(api: api, teamId: 'tm_1', tz: 480);
      addTearDown(controller.dispose);

      Widget buildWith(TeamSummary team) => dashboardHost(
        TeamDashboardView(controller: controller, team: team, pending: 4, memberName: (id) => _names[id]),
      );

      // 1) 首次掛載顯示 step-1
      await tester.pumpWidget(buildWith(sampleDashboardTeam(feActivity: 'step-1')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      fakeMs += 300;
      expect(find.text('当前：step-1'), findsWidgets);

      // 2) 100ms 後同任務推 step-2（落入 800ms 節流窗內，畫面維持 step-1）
      fakeMs += 100;
      await tester.pumpWidget(buildWith(sampleDashboardTeam(feActivity: 'step-2')));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('当前：step-1'), findsWidgets);
      expect(find.text('当前：step-2'), findsNothing);

      // 3) 再過 200ms 同任務推 step-3（仍在節流窗內，仍維持 step-1）
      fakeMs += 200;
      await tester.pumpWidget(buildWith(sampleDashboardTeam(feActivity: 'step-3')));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('当前：step-1'), findsWidgets);
      expect(find.text('当前：step-3'), findsNothing);

      // 4) 補滿剩餘時間（總經 850ms >= 800ms），尾緣計時器觸發直接呈現最新 step-3
      fakeMs += 550;
      await tester.pump(const Duration(milliseconds: 550));
      expect(find.text('当前：step-3'), findsWidgets);
      expect(find.text('当前：step-1'), findsNothing);

      // 5) 結構變化（成員切往其他任務 id_OTHER）不等待 800ms，立即移除原任務步驟
      fakeMs += 50;
      await tester.pumpWidget(buildWith(sampleDashboardTeam(feTaskId: 'id_OTHER', feActivity: 'other-step')));
      await tester.pump();
      expect(find.text('当前：step-3'), findsNothing);
      controller.setVisible(false);
    });
  });

  testWidgets('卡住配色与需要处理统一：非严重事故用灰色 triangleAlert，严重事故维持红色 circleAlert', (tester) async {
    await atDashboardNow(() async {
      final json = sampleDashboardJson();
      final progress = json['progress'] as Map<String, dynamic>;
      progress['requirements'] = [
        {
          'id': 'R-soft',
          'title': '非严重卡住需求',
          'status': 'open',
          'tasks': {'total': 2, 'done': 0, 'cancelled': 0, 'open': 2, 'stuck': 1},
        },
        {
          'id': 'R-crit',
          'title': '严重卡住需求',
          'status': 'open',
          'tasks': {'total': 2, 'done': 0, 'cancelled': 0, 'open': 2, 'stuck': 1},
        },
      ];
      progress['batches'] = const <Object>[];
      progress['open'] = [
        {
          'taskId': 'tk-soft',
          'code': 'T601',
          'title': '无进展任务',
          'assignee': 's_fe',
          'requirementId': 'R-soft',
          'status': 'running',
          'delivered': ago(30 * 60000),
          'incidents': [
            {'id': 'inc-soft', 'kind': 'silent', 'reason': '15 分钟无进展', 'since': ago(20 * 60000)},
          ],
          'blockedSince': null,
          'waitingApproval': false,
        },
        {
          'taskId': 'tk-crit',
          'code': 'T602',
          'title': '停止未汇报任务',
          'assignee': 's_be',
          'requirementId': 'R-crit',
          'status': 'running',
          'delivered': ago(40 * 60000),
          'incidents': [
            {'id': 'inc-crit', 'kind': 'exited', 'reason': '已停止，未汇报', 'since': ago(15 * 60000)},
          ],
          'blockedSince': null,
          'waitingApproval': false,
        },
      ];
      final (_, controller) = await pumpDashboard(
        tester,
        size: const Size(1280, 1600),
        brightness: Brightness.dark,
        json: json,
      );
      final ctx = tester.element(find.byType(TeamDashboardView));
      final colors = TapTheme.colorsOf(ctx);

      // 非嚴重事故需求：「卡住」文字與圖示皆為灰色 triangleAlert／fg2（與需要处理一致）。
      final softRow = find.byKey(const ValueKey('dashboard-progress:R:R-soft'));
      final softText = tester.widget<Text>(find.descendant(of: softRow, matching: find.text('卡住')));
      final softIcons = tester.widgetList<TapIconView>(
        find.descendant(of: softRow, matching: find.byType(TapIconView)),
      );
      expect(softText.style?.color, colors.fg2);
      expect(softIcons.any((v) => v.icon == TapIcon.triangleAlert && v.color == colors.fg2), isTrue);
      expect(softIcons.any((v) => v.color == colors.destructive), isFalse);

      // 嚴重事故需求：「卡住」維持紅色 circleAlert／destructive。
      final critRow = find.byKey(const ValueKey('dashboard-progress:R:R-crit'));
      final critText = tester.widget<Text>(find.descendant(of: critRow, matching: find.text('卡住')));
      final critIcons = tester.widgetList<TapIconView>(
        find.descendant(of: critRow, matching: find.byType(TapIconView)),
      );
      expect(critText.style?.color, colors.destructive);
      expect(critIcons.any((v) => v.icon == TapIcon.circleAlert && v.color == colors.destructive), isTrue);

      controller.setVisible(false);
    });
  });

  testWidgets('四种团队状态：空闲、工作中、整合验证中、成员分页计数与进行中数量上限', (tester) async {
    await atDashboardNow(() async {
      // 1) 团队空闲（仅有已合入批次 B6）：不画当前批次进度条、需要处理、进行中，已完成批次收合在需求与批次，分页列标明 0/2。
      final idleJson = emptyDashboardJson();
      (idleJson['progress'] as Map)['batches'] = [
        {
          'id': 'B6',
          'title': '引导页',
          'status': 'merged',
          'startedAt': ago(5 * 24 * 3600000),
          'endedAt': ago(3 * 24 * 3600000),
          'tasks': {'total': 6, 'done': 6, 'cancelled': 0, 'open': 0, 'stuck': 0},
        },
      ];
      final idleTeam = TeamSummary.fromJson({
        'id': 't1',
        'name': '开发组',
        'projectId': 'p1',
        'members': [
          {'sessionId': 's1', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'idle'},
          {'sessionId': 's2', 'displayName': '前端', 'role': 'member', 'agent': 'antigravity', 'liveState': 'idle'},
        ],
      });
      final (_, idleCtrl) = await pumpDashboard(
        tester,
        size: const Size(390, 844),
        touch: true,
        pending: 0,
        json: idleJson,
        team: idleTeam,
      );
      expect(block('status-card'), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-batch-summary')), findsNothing);
      expect(find.descendant(of: block('requirements'), matching: find.byType(BarFill)), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-progress:completed')), findsOneWidget);
      expect(find.text('已完成 1 项'), findsOneWidget);
      expect(block('needs'), findsNothing);
      expect(block('running'), findsNothing);
      expect(find.text('成员 0/2'), findsOneWidget);
      idleCtrl.setVisible(false);

      // 2) 整合验证中：需求与批次顶栏多一行「当前验证：…」，无进行中任务时不画进行中
      final verifyJson = emptyDashboardJson();
      (verifyJson['progress'] as Map)['batches'] = [
        {
          'id': 'B10',
          'title': '前后端',
          'status': 'integrating',
          'startedAt': ago(2 * 3600000),
          'tasks': {'total': 3, 'done': 3, 'cancelled': 0, 'open': 0, 'stuck': 0},
        },
      ];
      final verifyReport = TeamVerifyReport.fromJson({
        'verify': [
          {'name': '后端测试'},
        ],
        'jobs': [
          {
            'id': 'j1',
            'name': '后端测试',
            'status': 'running',
            'contentHash': 'snap-v',
            'queuedAt': ago(6 * 60000),
            'startedAt': ago(4 * 60000),
            'requesters': ['s1'],
            'requests': {'s1': ago(6 * 60000)},
          },
        ],
      });
      final (_, verifyCtrl) = await pumpDashboard(
        tester,
        size: const Size(390, 844),
        touch: true,
        pending: 0,
        json: verifyJson,
        team: idleTeam,
        verify: verifyReport,
      );
      expect(find.byKey(const ValueKey('dashboard-status-verify')), findsOneWidget);
      expect(find.text('当前验证：后端测试 · 已运行 4 分钟'), findsOneWidget);
      expect(block('running'), findsNothing);
      verifyCtrl.setVisible(false);

      // 3) 分页列体现活跃/总成员数并可点往成员分页；进行中在无需要处理时上限 5 项、有需要处理时上限 3 项
      final manyMembersTeam = TeamSummary.fromJson({
        'id': 't1',
        'name': '大团队',
        'projectId': 'p1',
        'members': [
          for (var i = 0; i < 8; i++)
            {
              'sessionId': 'm$i',
              'displayName': '成员$i',
              'role': i == 0 ? 'leader' : 'member',
              'agent': i.isEven ? 'claude' : 'codex',
              'liveState': i < 4 ? 'running' : 'idle',
              'sortOrder': i,
            },
        ],
      });
      final sixRunningJson = sampleDashboardJson();
      (sixRunningJson['progress'] as Map)['open'] = [
        for (var i = 1; i <= 6; i++)
          {
            'taskId': 'run-$i',
            'code': 'T70$i',
            'title': '运行任务 $i',
            'assignee': 'm1',
            'status': 'running',
            'delivered': ago(i * 10 * 60000),
            'incidents': <Object>[],
            'blockedSince': null,
            'waitingApproval': false,
          },
      ];
      final (_, workCtrl) = await pumpDashboard(
        tester,
        size: const Size(1280, 1600),
        pending: 0,
        json: sixRunningJson,
        team: manyMembersTeam,
      );
      expect(find.text('成员 4/8'), findsOneWidget);
      expect(find.text('还有 1 项'), findsOneWidget, reason: '无需要处理时进行中上限 5 项，6 项收起 1 项');
      await showTab(tester, DashboardTab.members);
      expect(workCtrl.tab, DashboardTab.members);
      workCtrl.setVisible(false);

      // 加入 1 项需要处理后，进行中上限收紧为 3 项（6 项收起 3 项）
      final withNeedsJson = sampleDashboardJson();
      (withNeedsJson['progress'] as Map)['open'] = [
        {
          'taskId': 'need-1',
          'code': 'T700',
          'title': '等待审批',
          'assignee': 'm2',
          'status': 'waiting_approval',
          'delivered': ago(60 * 60000),
          'incidents': <Object>[],
          'blockedSince': null,
          'waitingApproval': true,
        },
        ...(sixRunningJson['progress'] as Map)['open'] as List,
      ];
      final (_, tightCtrl) = await pumpDashboard(
        tester,
        size: const Size(1280, 1600),
        pending: 1,
        json: withNeedsJson,
        team: manyMembersTeam,
      );
      expect(find.text('还有 3 项'), findsOneWidget, reason: '有需要处理时进行中上限 3 项，6 项收起 3 项');
      tightCtrl.setVisible(false);

      // 4) 觸控下需求列高度至少 40；planned == 0 不畫進度條與 0/0
      final zeroReqJson = emptyDashboardJson();
      (zeroReqJson['progress'] as Map)['requirements'] = [
        {
          'id': 'R0',
          'title': '尚无任务需求',
          'status': 'open',
          'tasks': {'total': 0, 'done': 0, 'cancelled': 0, 'open': 0, 'stuck': 0},
        },
      ];
      final (_, zeroCtrl) = await pumpDashboard(
        tester,
        size: const Size(390, 844),
        touch: true,
        pending: 0,
        json: zeroReqJson,
        team: manyMembersTeam,
      );
      expect(tester.getSize(find.byKey(const ValueKey('dashboard-progress:R:R0'))).height, greaterThanOrEqualTo(40));
      expect(find.descendant(of: block('requirements'), matching: find.byType(BarFill)), findsNothing);
      expect(find.descendant(of: block('requirements'), matching: find.text('0/0')), findsNothing);
      zeroCtrl.setVisible(false);

      // 5) 僅統籌無法接收通知或其他待處理時，需要处理圖示與項數均不使用琥珀色 warning
      final unavailableTeam = TeamSummary.fromJson({
        'id': 't1',
        'name': '开发组',
        'projectId': 'p1',
        'members': [
          {'sessionId': 's1', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'idle'},
        ],
        'watchdog': {'leaderBlockReason': 'offline', 'pendingLeaderNotices': 1},
      });
      final (_, warnCtrl) = await pumpDashboard(
        tester,
        size: const Size(390, 844),
        touch: true,
        pending: 2,
        pendingParts: (approvals: const {}, members: const {}, leader: 1),
        json: emptyDashboardJson(),
        team: unavailableTeam,
      );
      final ctx = tester.element(find.byType(TeamDashboardView));
      final colors = TapTheme.colorsOf(ctx);
      final needsIcons = tester.widgetList<TapIconView>(
        find.descendant(of: block('needs'), matching: find.byType(TapIconView)),
      );
      expect(needsIcons.any((v) => v.color == colors.warning), isFalse);
      final needsCount = tester.widget<Text>(find.descendant(of: block('needs'), matching: find.text('2 项')));
      expect(needsCount.style?.color, isNot(colors.warning));
      warnCtrl.setVisible(false);
    });
  });

  testWidgets('性能优化：父层无实质数据变更重建或仅高度变化时复用已建面板内容树，避免整页重建与掉帧', (tester) async {
    await atDashboardNow(() async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final api = FakeApi()
        ..answer = (method, path) {
          if (path.contains('/dashboard/usage')) return sampleUsageJson();
          if (path.contains('/dashboard')) return sampleFullDashboardJson();
          return null;
        };
      final controller = TeamDashboardController(api: api, teamId: 'tm_1', tz: 480);
      addTearDown(controller.dispose);
      final team = sampleDashboardTeam(feActivity: 'step-1');

      Widget buildHost({required double height, required TeamSummary currentTeam}) => dashboardHost(
        SizedBox(
          width: 1280,
          height: height,
          child: TeamDashboardView(
            controller: controller,
            team: currentTeam,
            pending: 4,
            pendingParts: (approvals: const {'T330': 1}, members: const {}, leader: 0),
            onOpenTask: (_) {},
            onRetryTask: (_) {},
            memberCli: (_) => null,
            memberName: (id) => _names[id],
          ),
        ),
      );

      await tester.pumpWidget(buildHost(height: 900, currentTeam: team));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final scrollFinder = find.byKey(const ValueKey('dashboard-scroll'));
      final firstChild = tester.widget<SingleChildScrollView>(scrollFinder).child;
      expect(firstChild, isNotNull);

      // 1) 僅高度變化 + 父層傳入全新閉包與全新 TeamPendingParts 實例：內容子樹應直接沿用同一 Widget 實例。
      await tester.pumpWidget(buildHost(height: 820, currentTeam: team));
      await tester.pump();
      final afterHeightChild = tester.widget<SingleChildScrollView>(scrollFinder).child;
      expect(identical(afterHeightChild, firstChild), isTrue, reason: '高度变化与无关父层重建不应重建面板内容树');

      // 2) 節流窗內同任務活動推送（_liveTeam 未切換）：內容子樹同樣直接沿用。
      await tester.pumpWidget(buildHost(height: 820, currentTeam: sampleDashboardTeam(feActivity: 'step-2')));
      await tester.pump();
      final afterThrottledChild = tester.widget<SingleChildScrollView>(scrollFinder).child;
      expect(identical(afterThrottledChild, firstChild), isTrue, reason: '800ms 节流窗内推送不应触发整页重建');

      controller.setVisible(false);
    });
  });

  testWidgets('性能优化：TrendLineChart 以相同数据的新列表重建时不触发多余 Canvas 重绘', (tester) async {
    await atDashboardNow(() async {
      Widget chart() => dashboardHost(
        SizedBox(
          width: 480,
          height: 200,
          child: TrendLineChart(
            series: [
              (name: '测试', color: const Color(0xffb25435), values: const [0.5, 0.8, 1.0]),
            ],
            labels: const ['12/01', '12/02', '12/03'],
            format: dashboardPercent,
            maxValue: 1,
          ),
        ),
      );

      await tester.pumpWidget(chart());
      final firstPainter = tester
          .widget<CustomPaint>(find.descendant(of: find.byType(TrendLineChart), matching: find.byType(CustomPaint)))
          .painter!;

      await tester.pumpWidget(chart());
      final secondPainter = tester
          .widget<CustomPaint>(find.descendant(of: find.byType(TrendLineChart), matching: find.byType(CustomPaint)))
          .painter!;

      expect(identical(firstPainter, secondPainter), isFalse);
      expect(secondPainter.shouldRepaint(firstPainter), isFalse, reason: '相同数值的新 TrendSeries 列表不应触发 Canvas 重绘');
    });
  });
}
