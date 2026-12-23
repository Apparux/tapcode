// 團隊面板其餘九個區塊的邏輯與狀態測試（logic/team_dashboard_blocks.dart、state/team_dashboard_usage.dart）。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart' show CliState;
import 'package:tap_code/logic/team_dashboard.dart';
import 'package:tap_code/logic/team_dashboard_blocks.dart';
import 'package:tap_code/state/team_dashboard_usage.dart';

import 'reconnect_test.dart' show FakeApi;
import 'team_dashboard_blocks_fixture.dart';
import 'team_dashboard_fixture.dart' show dashboardNow;

void main() {
  group('解析與純函式', () {
    test('缺欄位與空物件都能安全解析不丟錯', () {
      final quality = DashboardQuality.fromJson(null);
      expect(quality.verify.names, isEmpty);
      expect(quality.reviews.count, 0);
      expect(quality.flaky.failed, 0);
      expect(quality.flaky.headline, '窗内暂无失败记录');

      final efficiency = DashboardEfficiency.fromJson(const {
        'resources': [
          {'name': 'build-01', 'limit': 'bad'},
        ],
      });
      expect(efficiency.resources.single.limit, 1);
      expect(efficiency.resources.single.showParallel, isFalse);

      final usage = DashboardUsageReport.fromJson(null);
      expect(usage.hasData, isFalse);
      expect(usage.hasCost, isFalse);
    });

    test('驗證分桶通過率：分母為 0 回 null 不補 0', () {
      const empty = VerifyBucketItem(passed: 0, failed: 0, firstPassed: 0, firstTotal: 0);
      expect(empty.passRate, isNull);
      expect(empty.firstPassRate, isNull);
      expect(empty.hasAny, isFalse);

      const ok = VerifyBucketItem(passed: 2, failed: 1, firstPassed: 1, firstTotal: 2);
      expect(ok.passRate, closeTo(2 / 3, 1e-6));
      expect(ok.firstPassRate, closeTo(0.5, 1e-6));
    });

    test('審查批次依必修、應修、可選降序排列', () {
      final sorted = sortReviewBatches(sampleQuality().reviews.byBatch);
      expect([for (final b in sorted) b.batchId], ['B7', 'B6', 'B8', 'B5']);
    });

    test('偶發失敗依失敗次數降序排列，標題格式符合設計', () {
      final flaky = sampleQuality().flaky;
      expect(flaky.headline, '失败 53 次中 9 次在同一快照重跑后通过');
      final sorted = sortFlakyTests(flaky.tests);
      expect([for (final t in sorted) t.failed], [5, 3, 1]);
      expect([for (final t in sorted) t.passedOnRerun], [3, 2, 1]);
    });

    test('驗證排隊與執行依兩段總長降序排列', () {
      final sorted = sortVerifyDurations(sampleEfficiency().verify);
      expect([for (final v in sorted) v.name], ['后端测试', 'Flutter 整套测试', 'Flutter 网页版']);
    });

    test('資源占用：limit 字串可解析，僅 limit > 1 顯示並行指標，90% 以上為接近滿載', () {
      final single = DashboardResource.fromJson(const {'name': 'build-01', 'limit': '1', 'utilization': 0.92});
      expect(single.limit, 1);
      expect(single.showParallel, isFalse);
      expect(single.nearCapacity, isTrue);

      final multi = DashboardResource.fromJson(const {
        'name': 'build-01',
        'limit': '2',
        'utilization': 0.85,
        'parallel': 1.4,
        'saturation': 0.7,
      });
      expect(multi.limit, 2);
      expect(multi.showParallel, isTrue);
      expect(multi.nearCapacity, isFalse);
    });

    test('額度依 (agent, profile) 去重：跨 CLI 分開、同組取最新讀數、名稱沿用 limitLabel', () {
      final groups = deduplicateMemberQuotas(sampleMembers());
      expect([for (final g in groups) g.agent], ['claude', 'codex', 'agy']);
      expect(groups[0].members, ['统筹', '前端']);
      expect(groups[1].members, ['后端', '测试']);
      expect(groups[2].members, ['全栈']);
      expect(groups[2].exhausted, isTrue);

      // 统筹（較舊 resetsAt 18%）排在前端（較新 resetsAt 42%）前面，合併後應取最新讀數 42%。
      final claude5h = groups[0].limits.firstWhere((item) => item.kind == 'five_hour');
      expect(claude5h.usedPercent, 42.0);
      expect(claude5h.label, '5 小时');
      final claudeWeek = groups[0].limits.firstWhere((item) => item.kind == 'seven_day');
      expect(claudeWeek.label, '本周');

      // Claude 模型週窗與 agy 多模型群組應可區分。
      expect(const MemberLimit(kind: 'seven_day_opus', usedPercent: 10).label, '本周 Opus');
      expect(const MemberLimit(kind: 'gemini-5h', usedPercent: 20, windowMinutes: 300).label, 'Gemini · 5 小时');
      expect(const MemberLimit(kind: '3p-5h', usedPercent: 30, windowMinutes: 300).label, 'Claude and GPT · 5 小时');

      // 有讀數時間 at 時優先取 at 較新者，並正確判斷已過重設時間。
      final merged = deduplicateMemberQuotas([
        DashboardMember.fromJson(const {
          'sessionId': 'a',
          'displayName': '甲',
          'agent': 'claude',
          'profile': 'p1',
          'state': {
            'limits': [
              {'kind': 'five_hour', 'usedPercent': 80, 'resetsAt': 1000, 'at': 100},
            ],
          },
        }),
        DashboardMember.fromJson(const {
          'sessionId': 'b',
          'displayName': '乙',
          'agent': 'claude',
          'profile': 'p1',
          'state': {
            'limits': [
              {'kind': 'five_hour', 'usedPercent': 25, 'resetsAt': 1000, 'at': 200},
            ],
          },
        }),
      ]);
      expect(merged.single.limits.single.usedPercent, 25);
      expect(merged.single.limits.single.isExpiredAt(1000 * 1000), isTrue);
      expect(merged.single.limits.single.isExpiredAt(999 * 1000), isFalse);

      // 無 at 時，resetsAt 相差 120 秒以內視為同一個時間窗（容忍 resets_in_seconds 換算誤差），取 usedPercent 較大者。
      final jitter = deduplicateMemberQuotas([
        DashboardMember.fromJson(const {
          'sessionId': 'c',
          'displayName': '丙',
          'agent': 'codex',
          'profile': 'p2',
          'state': {
            'limits': [
              {'kind': 'primary', 'usedPercent': 68, 'resetsAt': 5000},
            ],
          },
        }),
        DashboardMember.fromJson(const {
          'sessionId': 'd',
          'displayName': '丁',
          'agent': 'codex',
          'profile': 'p2',
          'state': {
            'limits': [
              {'kind': 'primary', 'usedPercent': 40, 'resetsAt': 5005},
            ],
          },
        }),
      ]);
      expect(jitter.single.limits.single.usedPercent, 68);
    });

    test('成員狀態解析：等批准逾 5 分鐘仍為琥珀、補 standby/done、休假中工作或等批照實際狀態顯示', () {
      const tz = 480;
      final members = sampleMembers();
      expect(resolveMemberStatus(members[1], now: dashboardNow, tz: tz).tone, MemberVisualTone.success);
      // 工作中而成員的 CLI 正在重新連線模型服務：寫第幾次，說明灰；恢復後回到工作中。
      final retrying = resolveMemberStatus(
        members[1],
        now: dashboardNow,
        tz: tz,
        cli: CliState.fromJson(const {
          'state': 'busy',
          'since': 1,
          'reconnecting': {'attempt': 2, 'maxAttempts': 5},
        }),
      );
      expect(
        (retrying.text, retrying.tone, retrying.iconKind),
        ('正在重新连接（第 2/5 次）', MemberVisualTone.neutral, 'reconnecting'),
      );
      expect(
        resolveMemberStatus(
          members[1],
          now: dashboardNow,
          tz: tz,
          cli: const CliState(state: 'busy', since: 1),
        ).text,
        '工作中',
      );
      // 后端同時有 liveState=waiting_approval 與 awaitingApproval 事故，仍為琥珀色。
      final waiting = resolveMemberStatus(members[2], now: dashboardNow, tz: tz);
      expect(waiting.tone, MemberVisualTone.warning);
      expect(waiting.text, '成员正在等待批准');

      expect(resolveMemberStatus(members[3], now: dashboardNow, tz: tz).tone, MemberVisualTone.destructive);
      expect(resolveMemberStatus(members[3], now: dashboardNow, tz: tz).text, contains('额度已用完'));
      expect(resolveMemberStatus(members[4], now: dashboardNow, tz: tz).tone, MemberVisualTone.muted);
      expect(resolveMemberStatus(members[4], now: dashboardNow, tz: tz).text, contains('休假中'));

      final answerWait = DashboardMember.fromJson(const {
        'sessionId': 'sw',
        'displayName': '丙',
        'state': {
          'liveState': 'running',
          'attention': {'kind': 'awaitingAnswer', 'reason': '等待你的回答'},
        },
      });
      expect(resolveMemberStatus(answerWait, now: dashboardNow, tz: tz).tone, MemberVisualTone.warning);

      // standby 與 done 各自有對應文案。
      final standby = DashboardMember.fromJson(const {
        'sessionId': 'sb',
        'displayName': '丁',
        'state': {'liveState': 'standby'},
      });
      expect(resolveMemberStatus(standby, now: dashboardNow, tz: tz).text, '待启动');
      final done = DashboardMember.fromJson(const {
        'sessionId': 'dn',
        'displayName': '戊',
        'state': {'liveState': 'done'},
      });
      expect(resolveMemberStatus(done, now: dashboardNow, tz: tz).text, '任务已完成');

      // 休假中但仍在收尾或等批准：照實際狀態顯示（不蓋成灰色休假中），休假另外標示在 vacationNote。
      final vacWait = DashboardMember.fromJson({
        'sessionId': 'vw',
        'displayName': '己',
        'state': {
          'liveState': 'waiting_approval',
          'vacation': {'until': dashboardNow + 24 * 3600 * 1000},
        },
      });
      final vacWaitStatus = resolveMemberStatus(vacWait, now: dashboardNow, tz: tz);
      expect(vacWaitStatus.tone, MemberVisualTone.warning);
      expect(vacWaitStatus.text, '等待用户批准');
      expect(vacWaitStatus.vacationNote, contains('休假中'));

      final vacRun = DashboardMember.fromJson({
        'sessionId': 'vr',
        'displayName': '庚',
        'state': {
          'liveState': 'running',
          'vacation': {'until': dashboardNow},
        },
      });
      final vacRunStatus = resolveMemberStatus(vacRun, now: dashboardNow, tz: tz);
      expect(vacRunStatus.tone, MemberVisualTone.success);
      expect(vacRunStatus.text, '工作中');
      expect(vacRunStatus.vacationNote, '休假中 · 今天回归');

      final critical = DashboardMember.fromJson(const {
        'sessionId': 's1',
        'displayName': '甲',
        'state': {
          'liveState': 'running',
          'attention': {'kind': 'noConclusion', 'reason': '已停止，未汇报'},
        },
      });
      expect(resolveMemberStatus(critical, now: dashboardNow, tz: tz).tone, MemberVisualTone.destructive);

      final nonCritical = DashboardMember.fromJson(const {
        'sessionId': 's2',
        'displayName': '乙',
        'state': {
          'liveState': 'running',
          'attention': {'kind': 'noProgress', 'reason': '15 分钟无进展'},
        },
      });
      expect(resolveMemberStatus(nonCritical, now: dashboardNow, tz: tz).tone, MemberVisualTone.neutral);

      // R1：額度用完僅依 liveState == 'quota_exhausted' 判斷；running／vacation 即使帳號 quota.exhausted 也維持原狀態。
      final runningWithQuota = DashboardMember.fromJson({
        'sessionId': 'rq',
        'displayName': '辛',
        'state': {
          'liveState': 'running',
          'quota': {'exhausted': true, 'resetsAt': dashboardNow + 3600 * 1000},
        },
      });
      final rqStatus = resolveMemberStatus(runningWithQuota, now: dashboardNow, tz: tz);
      expect(rqStatus.tone, MemberVisualTone.success);
      expect(rqStatus.text, '工作中');

      final vacationWithQuota = DashboardMember.fromJson({
        'sessionId': 'vq',
        'displayName': '壬',
        'state': {
          'liveState': 'vacation',
          'vacation': {'until': dashboardNow + 24 * 3600 * 1000},
          'quota': {'exhausted': true, 'resetsAt': dashboardNow + 3600 * 1000},
        },
      });
      final vqStatus = resolveMemberStatus(vacationWithQuota, now: dashboardNow, tz: tz);
      expect(vqStatus.tone, MemberVisualTone.muted);
      expect(vqStatus.text, contains('休假中'));
      expect(vqStatus.vacationNote, isNull);

      final quotaWithVacation = DashboardMember.fromJson({
        'sessionId': 'qv',
        'displayName': '癸',
        'state': {
          'liveState': 'quota_exhausted',
          'vacation': {'until': dashboardNow},
          'quota': {'exhausted': true, 'resetsAt': dashboardNow + 3600 * 1000},
        },
      });
      final qvStatus = resolveMemberStatus(quotaWithVacation, now: dashboardNow, tz: tz);
      expect(qvStatus.tone, MemberVisualTone.destructive);
      expect(qvStatus.text, contains('额度已用完'));
      expect(qvStatus.vacationNote, '休假中 · 今天回归');
    });

    test('成員依完成、返工、評分排序，無評分一律排後', () {
      final members = sampleMembers();
      final byDone = sortDashboardMembers(members, by: MemberSortKey.done);
      expect([for (final m in byDone) m.displayName], ['前端', '后端', '统筹', '全栈', '测试']);

      final byReworks = sortDashboardMembers(members, by: MemberSortKey.reworks);
      expect(byReworks.first.displayName, '全栈');

      final byScore = sortDashboardMembers(members, by: MemberSortKey.score);
      expect([for (final m in byScore.take(3)) m.displayName], ['前端', '后端', '全栈']);
      expect(byScore.last.reviews.latest, isNull);
    });

    test('分桶標籤與截窗統一使用 chart_scale（windowSeries／bucketLabels／bucketKind 半開區間）', () {
      // 2026/12/08 00:00 UTC+8 = 2026/12/07 16:00 UTC
      final utcMs = DateTime.utc(2026, 12, 7, 16, 0).millisecondsSinceEpoch;
      final prevDay = utcMs - 24 * 3600000;
      expect(bucketLabels([prevDay, utcMs], ChartBucket.day, tz: 480, now: utcMs + 3600000), ['12/07', '今天']);
      expect(bucketLabels([utcMs - 3600000, utcMs, utcMs + 3600000], ChartBucket.hour, tz: 480, now: utcMs + 3600000), [
        '12/07 23:00',
        '12/08 00:00',
        '01:00',
      ]);
      expect(bucketLabels([utcMs], ChartBucket.week, tz: 480, now: utcMs), ['12/08 起']);

      // 第一桶起點早於 window.from 時截到 window.from；整桶早於窗與 at >= window.to 的桶（半開區間）被濾除。
      final from = DateTime.utc(2026, 12, 1, 6, 0).millisecondsSinceEpoch; // 12/01 14:00 UTC+8
      final to = DateTime.utc(2026, 12, 8, 6, 0).millisecondsSinceEpoch; // 12/08 14:00 UTC+8
      final win = DashboardWindow(from: from, to: to, range: DashboardRange.week, bucket: 'week', tz: 480);
      final tooOld = DateTime.utc(2026, 11, 20, 16, 0).millisecondsSinceEpoch;
      final firstBucketStart = DateTime.utc(2026, 11, 29, 16, 0).millisecondsSinceEpoch; // 11/30 00:00 UTC+8 < from
      final secondBucketStart = DateTime.utc(2026, 12, 6, 16, 0).millisecondsSinceEpoch; // 12/07 00:00 UTC+8
      final atTo = to;
      final kept = windowSeries<int>(
        [
          (at: tooOld, value: 0),
          (at: firstBucketStart, value: 1),
          (at: secondBucketStart, value: 2),
          (at: atTo, value: 3),
        ],
        win.bucketKind,
        windowFrom: win.from,
        windowTo: win.to,
      );
      expect([for (final p in kept) p.at], [firstBucketStart, secondBucketStart]);
      expect(kept.first.from, from);
      expect(bucketLabels([for (final p in kept) p.at], win.bucketKind, tz: 480, now: to), ['11/30 起', '12/07 起']);
    });

    test('偶發失敗欄位照實解析，缺的當 0 不互相補值，排序先比 failed 再比 passedOnRerun', () {
      final missingRerun = FlakyTestEntry.fromJson(const {'verifyName': '后端测试', 'test': 'a', 'failed': 4});
      expect(missingRerun.failed, 4);
      expect(missingRerun.passedOnRerun, 0);
      final missingFailed = FlakyTestEntry.fromJson(const {'verifyName': '后端测试', 'test': 'b', 'passedOnRerun': 2});
      expect(missingFailed.failed, 0);
      expect(missingFailed.passedOnRerun, 2);

      final ordered = sortFlakyTests([missingFailed, missingRerun]);
      expect([for (final e in ordered) e.test], ['a', 'b']);
    });

    test('評分走勢縱軸照資料範圍計算，時長刻度各量級與中間刻度皆為整數', () {
      final bounds = memberScoreBounds(sampleMembers());
      expect(bounds.min, 67.0);
      expect(bounds.max, 91.0);

      // 秒級：2.2 秒 → 4 秒（中位 2 秒）；50–60 秒 → 1 分钟（中位 30 秒）。
      expect(niceDurationCeiling(2200), 4000);
      expect(dashboardDuration(niceDurationCeiling(2200) / 2), '2 秒');
      expect(niceDurationCeiling(55 * 1000), 60 * 1000);
      expect(dashboardDuration(niceDurationCeiling(55 * 1000)), '1 分钟');
      expect(dashboardDuration(niceDurationCeiling(55 * 1000) / 2), '30 秒');

      // 分鐘級：4.2 分鐘／5 分鐘 → 6 分钟（中位 3 分钟）；35 分鐘 → 40 分钟（中位 20 分钟）；50–60 分鐘 → 1 小时（中位 30 分钟）。
      expect(niceDurationCeiling(4.2 * 60000), 6 * 60000);
      expect(dashboardDuration(niceDurationCeiling(4.2 * 60000) / 2), '3 分钟');
      expect(niceDurationCeiling(5 * 60000), 6 * 60000);
      expect(dashboardDuration(niceDurationCeiling(5 * 60000) / 2), '3 分钟');
      expect(niceDurationCeiling(35 * 60000), 40 * 60000);
      expect(dashboardDuration(niceDurationCeiling(35 * 60000) / 2), '20 分钟');
      expect(niceDurationCeiling(55 * 60000), 60 * 60000);
      expect(dashboardDuration(niceDurationCeiling(55 * 60000)), '1 小时');
      expect(dashboardDuration(niceDurationCeiling(55 * 60000) / 2), '30 分钟');

      // 小時級：2.2 小時 → 4 小时（中位 2 小时）；22 小時 → 1 天（中位 12 小时）。
      expect(niceDurationCeiling(2.2 * 3600000), 4 * 3600000);
      expect(dashboardDuration(niceDurationCeiling(2.2 * 3600000) / 2), '2 小时');
      expect(niceDurationCeiling(22 * 3600000), 24 * 3600000);
      expect(dashboardDuration(niceDurationCeiling(22 * 3600000)), '1 天');
      expect(dashboardDuration(niceDurationCeiling(22 * 3600000) / 2), '12 小时');
    });
  });

  group('TeamDashboardUsageController', () {
    testWidgets('5 分鐘內沿用快取，強制重新統計與切換時間窗時重讀，失敗保留錯誤並可重試', (tester) async {
      final api = FakeApi()..answer = (method, path) => sampleUsageJson();
      final controller = TeamDashboardUsageController(
        api: api,
        teamId: 't1',
        tz: 480,
        initialRange: DashboardRange.week,
      );
      addTearDown(controller.dispose);

      await controller.load();
      expect(api.requests, hasLength(1));
      expect(api.requests.last.$2, '/teams/t1/dashboard/usage?range=7d&tz=480');
      expect(controller.data!.byAgent, hasLength(3));

      // 5 分鐘內不重複請求。
      await controller.load();
      expect(api.requests, hasLength(1));

      // 強制重新統計（點「重新统计」）會發請求並帶 refresh=1 繞過後端 5 分鐘快取。
      await controller.load(force: true);
      expect(api.requests, hasLength(2));
      expect(api.requests.last.$2, '/teams/t1/dashboard/usage?range=7d&tz=480&refresh=1');

      // 換時間窗會讀新窗。
      controller.setRange(DashboardRange.month);
      await tester.pump();
      expect(api.requests, hasLength(3));
      expect(api.requests.last.$2, '/teams/t1/dashboard/usage?range=30d&tz=480');

      // 切回 7 天在 5 分鐘內直接命中快取，不重發請求。
      controller.setRange(DashboardRange.week);
      await tester.pump();
      expect(api.requests, hasLength(3));

      // 強制重讀失敗時記下錯誤並保留舊資料。
      api.hold = Completer<void>();
      unawaited(controller.load(force: true));
      await tester.pump();
      expect(controller.loading, isTrue);
      api.answer = (method, path) => const ApiError('统计超时', 504, {'error': '统计超时'});
      api.hold!.complete();
      await tester.pump();
      expect(controller.loading, isFalse);
      expect(controller.error, '统计超时');
      expect(controller.data!.byAgent, hasLength(3));
    });

    testWidgets('超過 5 分鐘快取過期後重新請求', (tester) async {
      var now = DateTime.fromMillisecondsSinceEpoch(dashboardNow);
      await withClock(Clock(() => now), () async {
        final api = FakeApi()..answer = (method, path) => sampleUsageJson();
        final controller = TeamDashboardUsageController(
          api: api,
          teamId: 't1',
          tz: 480,
          initialRange: DashboardRange.week,
        );
        addTearDown(controller.dispose);

        await controller.load();
        expect(api.requests, hasLength(1));

        now = now.add(const Duration(minutes: 6));
        await controller.load();
        expect(api.requests, hasLength(2));
      });
    });

    testWidgets('競態防護：7 天 → 24 小时（延遲中）→ 切回 7 天命中快取後，舊 24 小时回應不覆蓋目前資料', (tester) async {
      final api = FakeApi()
        ..answer = (method, path) {
          final isDay = path.contains('range=24h');
          return {
            ...sampleUsageJson(),
            'window': {
              'from': dashboardNow - (isDay ? 24 * 3600 * 1000 : 7 * 24 * 3600 * 1000),
              'to': dashboardNow,
              'range': isDay ? '24h' : '7d',
              'bucket': isDay ? 'hour' : 'day',
              'tz': 480,
            },
          };
        };
      final controller = TeamDashboardUsageController(
        api: api,
        teamId: 't1',
        tz: 480,
        initialRange: DashboardRange.week,
      );
      addTearDown(controller.dispose);

      // 1. 先讀完 7 天並寫入快取。
      await controller.load();
      expect(controller.data!.window!.range, DashboardRange.week);

      // 2. 切到 24 小时（尚未回應）。
      api.hold = Completer<void>();
      controller.setRange(DashboardRange.day);
      await tester.pump();
      expect(controller.loading, isTrue);

      // 3. 回應前切回 7 天，立即命中快取並使 24 小时請求失效。
      controller.setRange(DashboardRange.week);
      await tester.pump();
      expect(controller.loading, isFalse);
      expect(controller.data!.window!.range, DashboardRange.week);

      // 4. 延遲的 24 小时回應到達：不得覆寫目前 7 天資料，但會寫入 24 小时快取。
      api.hold!.complete();
      await tester.pump();
      expect(controller.range, DashboardRange.week);
      expect(controller.data!.window!.range, DashboardRange.week);

      // 5. 再切去 24 小时應直接命中快取，不重發新請求。
      final countBefore = api.requests.length;
      controller.setRange(DashboardRange.day);
      await tester.pump();
      expect(api.requests.length, countBefore);
      expect(controller.data!.window!.range, DashboardRange.day);

      // 6. fetch: false 在舊請求進行中時只記下目標時間窗、使舊請求失效並復位 loading，不發新請求。
      api.hold = Completer<void>();
      controller.setRange(DashboardRange.month);
      await tester.pump();
      expect(controller.loading, isTrue);
      final beforeQuiet = api.requests.length;
      controller.setRange(DashboardRange.all, fetch: false);
      expect(controller.range, DashboardRange.all);
      expect(controller.loading, isFalse);
      expect(api.requests.length, beforeQuiet);
      api.hold!.complete();
      await tester.pump();
      expect(controller.loading, isFalse);
      expect(controller.range, DashboardRange.all);
    });
  });
}
