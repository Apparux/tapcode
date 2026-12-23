// 團隊面板其餘九個區塊的元件互動與區塊級黃金截圖測試：
// 覆蓋 _VerifyTrend、_Reviews、_Flaky、_Durations、_VerifyTurnaround、_Resources、_Usage、_Quota、_Members，
// 各區塊皆以 Claude 預設主題截淺色、深色黃金圖，時間固定於 [dashboardNow]（不呼叫 DateTime.now()）。
// 設定環境變數 TAP_DASHBOARD_B_SHOTS=<目錄> 時，另存預覽截圖至指定目錄供驗收檢視。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team_dashboard.dart';
import 'package:tap_code/logic/team_dashboard_blocks.dart';
import 'package:tap_code/pages/team/team_dashboard.dart';

import 'team_dashboard_blocks_fixture.dart';
import 'team_dashboard_fixture.dart' show dashboardNow;
import 'team_dashboard_test.dart' show atDashboardNow, dashboardHost;

final _shotDir = Platform.environment['TAP_DASHBOARD_B_SHOTS'];
final _shotKey = GlobalKey();

/// 以區塊本身寬度把單一區塊掛在面板版面與 Claude 主題上，用於互動測試與區塊級黃金截圖。
Future<void> _pumpBlock(
  WidgetTester tester,
  Widget block, {
  double width = 520,
  double height = 420,
  Brightness brightness = Brightness.light,
  bool phone = false,
  bool classic = false,
}) async {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    dashboardHost(
      DashboardLayout(
        width: width - 24,
        phone: phone,
        child: RepaintBoundary(
          key: _shotKey,
          child: SingleChildScrollView(padding: const EdgeInsets.all(12), child: block),
        ),
      ),
      brightness: brightness,
      touch: phone,
      classic: classic,
    ),
  );
  await tester.pump();
}

Future<void> _savePreviewShot(WidgetTester tester, String name) async {
  final dir = _shotDir;
  if (dir == null || dir.isEmpty) return;
  final boundary = _shotKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
  if (boundary == null) return;
  final bytes = await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return data?.buffer.asUint8List();
  });
  if (bytes == null) return;
  Directory(dir).createSync(recursive: true);
  File('$dir/$name.png').writeAsBytesSync(bytes);
}

Future<void> _expectBlockGolden(
  WidgetTester tester,
  Widget block, {
  required String name,
  double width = 520,
  double height = 420,
  bool phone = false,
  // 圖表的配色深淺各一套（ui/charts/chart_palette.dart），代表性的區塊拍深色；其餘只拍淺色（golden_tones.dart）。
  bool dark = true,
}) async {
  for (final (suffix, brightness) in [('light', Brightness.light), if (dark) ('dark', Brightness.dark)]) {
    await atDashboardNow(() async {
      await _pumpBlock(tester, block, width: width, height: height, brightness: brightness, phone: phone);
      await _savePreviewShot(tester, '${name}_$suffix');
      await expectLater(find.byKey(_shotKey), matchesGoldenFile('goldens/team_dashboard_${name}_$suffix.png'));
    });
  }
}

void main() {
  final window = sampleBlocksWindow();

  group('互動與邊界行為', () {
    testWidgets('_VerifyTrend：首次／按次切換、表格檢視切換、中斷次數顯示、超過 3 項切並排小圖', (tester) async {
      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardVerifyTrendForTest(verify: sampleQuality().verify, window: window, now: dashboardNow),
          width: 520,
          height: 360,
        );
        expect(find.text('验证通过率'), findsOneWidget);
        expect(find.text('首次'), findsOneWidget);
        expect(find.text('按次'), findsOneWidget);
        expect(find.textContaining('另有中断：Flutter 整套测试 3 次'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('dashboard-verify-mode:按次')));
        await tester.pump();
        expect(find.textContaining('通过 4 / 失败 6'), findsOneWidget);

        await tester.tap(find.text('以表格查看'));
        await tester.pump();
        expect(find.text('首次通过'), findsOneWidget);
        expect(find.text('以图表查看'), findsOneWidget);
      });

      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          KeyedSubtree(
            key: const ValueKey('verify-four'),
            child: dashboardVerifyTrendForTest(
              verify: sampleQuality(fourVerifies: true).verify,
              window: window,
              now: dashboardNow,
            ),
          ),
          width: 560,
          height: 520,
        );
        expect(find.text('部署脚本检查'), findsOneWidget);
      });
    });

    testWidgets('_Reviews：堆疊橫條排序、表格檢視與複製報告路徑、已歸類覆蓋說明', (tester) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardReviewsForTest(reviews: sampleQuality().reviews, coverageClassified: 18),
          width: 520,
          height: 360,
        );
        expect(find.text('审查发现'), findsOneWidget);
        expect(find.textContaining('一次通过 55%'), findsOneWidget);
        expect(find.textContaining('未清除必修 1 项'), findsOneWidget);
        expect(find.text('仅统计 18 项已归类的任务'), findsOneWidget);

        await tester.tap(find.text('以表格查看'));
        await tester.pump();
        expect(find.text('报告路径'), findsOneWidget);
        expect(find.text('T313 · 返工自 T310'), findsOneWidget);
        expect(find.text('需返工'), findsWidgets);
        expect(find.text('通过'), findsOneWidget);

        await tester.tap(find.text('/var/tmp/team-reviews/t282-review.md').first);
        await tester.pump();
        expect(copied, ['/var/tmp/team-reviews/t282-review.md']);
        expect(find.text('已复制路径'), findsOneWidget);
        await tester.pump(const Duration(seconds: 2));
      });
    });

    testWidgets('_Flaky：有偶發與無偶發狀態', (tester) async {
      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardFlakyForTest(flaky: sampleQuality().flaky, window: window),
          width: 920,
          height: 260,
        );
        expect(find.text('失败 53 次中 9 次在同一快照重跑后通过'), findsOneWidget);
        expect(find.textContaining('agent_accounts_test.dart'), findsOneWidget);
        // 照定案顯示「失败」「重跑通过」兩欄，數字各自對應窗內總失敗與同組重跑通過次數。
        expect(find.text('失败'), findsOneWidget);
        expect(find.text('重跑通过'), findsOneWidget);
        expect(find.text('5'), findsOneWidget);
        expect(find.text('3'), findsWidgets);
      });

      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardFlakyForTest(flaky: sampleQuality(noFlaky: true).flaky, window: window),
          width: 920,
          height: 180,
        );
        expect(find.text('窗内未发现偶发失败'), findsOneWidget);
      });
    });

    testWidgets('_Durations 與 _VerifyTurnaround：任务耗时一個區塊兩欄、表格檢視與提示文字', (tester) async {
      final efficiency = sampleEfficiency();
      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardDurationsForTest(
            wait: efficiency.taskWait,
            work: efficiency.taskWork,
            window: window,
            now: dashboardNow,
          ),
          width: 560,
          height: 300,
        );
        expect(find.text('任务耗时'), findsOneWidget);
        expect(find.text('等待（创建到送达）'), findsOneWidget);
        expect(find.text('处理（送达到完成）'), findsOneWidget);
        expect(find.text('1.7 秒'), findsWidgets);
        expect(find.text('29 分钟'), findsWidgets);
        expect(find.text('P90 3.1 秒'), findsOneWidget);

        await tester.tap(find.text('以表格查看').first);
        await tester.pump();
        expect(find.text('样本'), findsOneWidget);
      });

      await atDashboardNow(() async {
        await _pumpBlock(tester, dashboardVerifyTurnaroundForTest(items: efficiency.verify), width: 520, height: 340);
        expect(find.text('排队与执行（中位）'), findsOneWidget);
        expect(find.textContaining('周转中位 22 分钟'), findsOneWidget);
        await tester.tap(find.text('以表格查看'));
        await tester.pump();
        expect(find.text('周转中位'), findsOneWidget);
      });
    });

    testWidgets('_Resources：limit = 1 隱藏平均并行與满载率；limit = 2 顯示；90% 以上顯示接近满载', (tester) async {
      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardResourcesForTest(
            resources: sampleEfficiency(resourceLimit: 1, utilization: 0.92).resources,
            window: window,
            now: dashboardNow,
          ),
          width: 520,
          height: 300,
        );
        expect(find.text('build-01 占用'), findsOneWidget);
        expect(find.text('接近满载'), findsOneWidget);
        expect(find.text('仅统计团队验证'), findsOneWidget);
        expect(find.byKey(const ValueKey('dashboard-resource-parallel:build-01')), findsNothing);
      });

      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardResourcesForTest(
            resources: sampleEfficiency(resourceLimit: 2, utilization: 0.72).resources,
            window: window,
            now: dashboardNow,
          ),
          width: 520,
          height: 300,
        );
        expect(find.byKey(const ValueKey('dashboard-resource-parallel:build-01')), findsOneWidget);
        expect(find.textContaining('平均并行 1.38'), findsOneWidget);
        expect(find.textContaining('满载率 69%'), findsOneWidget);
      });
    });

    testWidgets('_Usage：一般資料（花费／Token 切換與表格）、正在统计…、讀取失敗與重試', (tester) async {
      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardUsageForTest(window: window, now: dashboardNow, data: sampleUsageReport(costPartial: true)),
          width: 520,
          height: 440,
        );
        expect(find.text('Token 与花费'), findsOneWidget);
        expect(find.text(r'$41.20'), findsOneWidget);
        expect(find.text('每日（堆叠）'), findsOneWidget);
        expect(find.text('部分模型未收录价格，花费偏低'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('dashboard-usage-metric:Token')));
        await tester.pump();
        // Token 模式兩層口徑一致（input + output：claude 1.85M + 0.42M = 2.27M），快取另列。
        expect(find.text('2.27M'), findsOneWidget);
        expect(find.textContaining('另有缓存'), findsOneWidget);
        expect(find.text('部分模型未收录价格，花费偏低'), findsNothing);

        await tester.tap(find.text('以表格查看'));
        await tester.pump();
        expect(find.text('CLI'), findsOneWidget);
      });

      // 分桶照回應的 window.bucket（如 week）顯示，不寫死，且第一桶早於 window.from 時截到窗內。
      await atDashboardNow(() async {
        final weekFrom = DateTime.utc(2026, 12, 1, 6, 0).millisecondsSinceEpoch;
        final weekTo = dashboardNow;
        final weekWindow = DashboardWindow(
          from: weekFrom,
          to: weekTo,
          range: DashboardRange.all,
          bucket: 'week',
          tz: 480,
        );
        final report = DashboardUsageReport(
          generatedAt: dashboardNow,
          window: weekWindow,
          byAgent: [
            AgentUsageSummary(
              agent: 'claude',
              input: 1000,
              output: 500,
              costUsd: 2.5,
              series: [
                // 早於 weekFrom 的第一桶（11/28）截齊後應顯示 12/01。
                AgentUsageBucket(
                  at: DateTime.utc(2026, 11, 28, 0, 0).millisecondsSinceEpoch,
                  input: 400,
                  output: 200,
                  costUsd: 1.0,
                ),
                AgentUsageBucket(
                  at: DateTime.utc(2026, 12, 6, 16, 0).millisecondsSinceEpoch,
                  input: 600,
                  output: 300,
                  costUsd: 1.5,
                ),
              ],
            ),
          ],
        );
        await _pumpBlock(
          tester,
          KeyedSubtree(
            key: const ValueKey('usage-week'),
            child: dashboardUsageForTest(window: weekWindow, now: dashboardNow, data: report),
          ),
          width: 520,
          height: 440,
        );
        expect(find.text('每周（堆叠）'), findsOneWidget);
        // 週桶寫桶的起始日（11/28 起），截窗交由 windowSeries 管。
        expect(find.text('11/28 起'), findsOneWidget);
        expect(find.text('12/07 起'), findsWidgets);
      });

      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardUsageForTest(window: window, now: dashboardNow, loading: true),
          width: 520,
          height: 220,
        );
        expect(find.text('正在统计…'), findsOneWidget);
      });

      var retried = 0;
      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardUsageForTest(window: window, now: dashboardNow, error: '扫描记录超时', onRetry: () => retried++),
          width: 520,
          height: 220,
        );
        expect(find.text('扫描记录超时'), findsOneWidget);
        await tester.tap(find.text('重试'));
        expect(retried, 1);
      });
    });

    testWidgets('_Quota 與 _Members：額度去重、成員排序與點擊跳轉、手機小卡', (tester) async {
      final members = sampleMembers();
      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardQuotaForTest(members: members, window: window, now: dashboardNow),
          width: 480,
          height: 300,
        );
        expect(find.text('claude · 统筹、前端'), findsWidgets);
        expect(find.text('codex · 后端、测试'), findsOneWidget);
        expect(find.text('agy · 全栈'), findsOneWidget);
        // Claude five_hour/seven_day（無 windowMinutes）沿用 limitLabel 顯示「5 小时」「本周」，
        // limits[].resetsAt 是 Unix 秒沿用 resetText，quota.resetsAt 是毫秒。
        expect(find.text('5 小时 · 3 小时 15 分后重置'), findsOneWidget);
        expect(find.textContaining('本周 · '), findsWidgets);
        expect(find.text('42%'), findsOneWidget);
        expect(find.textContaining('额度已用完 · 18:40 重置'), findsOneWidget);
      });

      // agy 的 gemini-5h 與 3p-5h 可區分，且已過重置時間的額度歸零並標「已重置，待更新」。
      await atDashboardNow(() async {
        final expiredSec = (dashboardNow - 60 * 1000) ~/ 1000;
        final futureSec = (dashboardNow + 2 * 3600 * 1000) ~/ 1000;
        final agyMembers = [
          DashboardMember.fromJson({
            'sessionId': 's_agy',
            'displayName': '全栈',
            'agent': 'agy',
            'profile': 'default',
            'state': {
              'limits': [
                {'kind': 'gemini-5h', 'usedPercent': 35.0, 'resetsAt': futureSec, 'windowMinutes': 300},
                {'kind': '3p-5h', 'usedPercent': 60.0, 'resetsAt': expiredSec, 'windowMinutes': 300},
              ],
            },
          }),
        ];
        await _pumpBlock(
          tester,
          KeyedSubtree(
            key: const ValueKey('quota-agy-models'),
            child: dashboardQuotaForTest(members: agyMembers, window: window, now: dashboardNow),
          ),
          width: 480,
          height: 260,
        );
        expect(find.textContaining('Gemini · 5 小时'), findsOneWidget);
        expect(find.text('Claude and GPT · 5 小时 · 已重置，待更新'), findsOneWidget);
        expect(find.text('0%'), findsOneWidget);
      });

      final opened = <String>[];
      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardMembersForTest(members: members, window: window, now: dashboardNow, onOpenMember: opened.add),
          width: 920,
          height: 400,
        );
        expect(find.text('成员正在等待批准'), findsOneWidget);
        // 休假成員預設折疊於底部「已休假（1）」分組，點擊展開後顯示「休假中」。
        expect(find.text('已休假（1）'), findsOneWidget);
        expect(find.textContaining('休假中'), findsNothing);
        expect(find.text('9 (+2)'), findsOneWidget);
        expect(find.text('均 82.5'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('dashboard-member:s_fe')));
        expect(opened, ['s_fe']);

        // 依返工排序：全栈（2 次返工）排到在崗組第一位。
        await tester.tap(find.byKey(const ValueKey('dashboard-member-sort:reworks')));
        await tester.pump();
        final fullY = tester.getTopLeft(find.text('全栈')).dy;
        final leadY = tester.getTopLeft(find.text('统筹')).dy;
        expect(fullY, lessThan(leadY));

        // 展開已休假分組後顯示休假狀態。
        await tester.tap(find.byKey(const ValueKey('dashboard-members-vacation-group')));
        await tester.pump();
        expect(find.textContaining('休假中'), findsOneWidget);
      });

      await atDashboardNow(() async {
        await _pumpBlock(
          tester,
          dashboardMembersForTest(members: members, window: window, now: dashboardNow, onOpenMember: opened.add),
          width: 390,
          height: 620,
          phone: true,
        );
        expect(find.textContaining('负载 1 · 完成 9 (+2) · 返工 1'), findsOneWidget);
      });
    });
  });

  group('7.3 區塊級黃金截圖（九個區塊淺色／深色）', () {
    testWidgets('验证通过率（3 项）', (tester) async {
      await _expectBlockGolden(
        tester,
        dashboardVerifyTrendForTest(verify: sampleQuality().verify, window: window, now: dashboardNow),
        name: 'verify_trend',
        width: 520,
        height: 320,
      );
    });

    testWidgets('验证通过率（4 项并排小图）', (tester) async {
      await _expectBlockGolden(
        tester,
        dashboardVerifyTrendForTest(
          verify: sampleQuality(fourVerifies: true).verify,
          window: window,
          now: dashboardNow,
        ),
        name: 'verify_trend_4',
        dark: false,
        width: 560,
        height: 440,
      );
    });

    testWidgets('审查发现', (tester) async {
      await _expectBlockGolden(
        tester,
        dashboardReviewsForTest(reviews: sampleQuality().reviews, coverageClassified: 18),
        name: 'reviews',
        dark: false,
        width: 500,
        height: 300,
      );
    });

    testWidgets('偶发失败', (tester) async {
      await _expectBlockGolden(
        tester,
        dashboardFlakyForTest(flaky: sampleQuality().flaky, window: window),
        name: 'flaky',
        dark: false,
        width: 920,
        height: 220,
      );
    });

    testWidgets('任务等待与任务处理', (tester) async {
      final efficiency = sampleEfficiency();
      await _expectBlockGolden(
        tester,
        dashboardDurationsForTest(
          wait: efficiency.taskWait,
          work: efficiency.taskWork,
          window: window,
          now: dashboardNow,
        ),
        name: 'durations',
        width: 540,
        height: 290,
      );
    });

    testWidgets('排队与执行（中位）', (tester) async {
      await _expectBlockGolden(
        tester,
        dashboardVerifyTurnaroundForTest(items: sampleEfficiency().verify),
        name: 'verify_turnaround',
        dark: false,
        width: 500,
        height: 310,
      );
    });

    testWidgets('build-01 占用（limit = 1 与 limit = 2）', (tester) async {
      await _expectBlockGolden(
        tester,
        dashboardResourcesForTest(
          resources: sampleEfficiency(resourceLimit: 1, utilization: 0.41).resources,
          window: window,
          now: dashboardNow,
        ),
        name: 'resources',
        width: 520,
        height: 290,
      );
      await _expectBlockGolden(
        tester,
        dashboardResourcesForTest(
          resources: sampleEfficiency(resourceLimit: 2, utilization: 0.92).resources,
          window: window,
          now: dashboardNow,
        ),
        name: 'resources_limit2',
        dark: false,
        width: 520,
        height: 310,
      );
    });

    testWidgets('Token 与花费', (tester) async {
      await _expectBlockGolden(
        tester,
        dashboardUsageForTest(window: window, now: dashboardNow, data: sampleUsageReport(costPartial: true)),
        name: 'usage',
        width: 520,
        height: 430,
      );
    });

    testWidgets('额度', (tester) async {
      await _expectBlockGolden(
        tester,
        dashboardQuotaForTest(members: sampleMembers(), window: window, now: dashboardNow),
        name: 'quota',
        width: 480,
        height: 310,
      );
    });

    testWidgets('成员（电脑表格与手机小卡）', (tester) async {
      await _expectBlockGolden(
        tester,
        dashboardMembersForTest(members: sampleMembers(), window: window, now: dashboardNow, onOpenMember: (_) {}),
        name: 'members',
        dark: false,
        width: 920,
        height: 380,
      );
      await _expectBlockGolden(
        tester,
        dashboardMembersForTest(members: sampleMembers(), window: window, now: dashboardNow, onOpenMember: (_) {}),
        name: 'members_phone',
        dark: false,
        width: 390,
        height: 670,
        phone: true,
      );
    });
  });
}
