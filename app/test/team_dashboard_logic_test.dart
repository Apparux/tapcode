// 團隊面板的純函式（logic/team_dashboard.dart）：回應的解析（缺欄位、舊後端）、時長與變化的寫法、需求與批次的
// 分組與每一列的時間文字、进行中的排序。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team_dashboard.dart';
import 'package:tap_code/logic/team_dashboard_blocks.dart'
    show batchTimeText, requirementStartedAt, requirementTimeText;

import 'team_dashboard_fixture.dart';

const _hour = 60 * 60 * 1000;

void main() {
  group('回应的解析', () {
    test('一般资料：各段都读得到', () {
      final d = sampleDashboard();
      expect(d.window.range, DashboardRange.week);
      expect(d.window.tz, 480);
      expect(d.coverageClassified, 18);
      expect(d.headline.tasksDone.value, 46);
      expect(d.headline.verifyFirstPassRate.series[2], isNull, reason: '没有资料的桶是 null，不补 0');
      expect(d.headline.taskWorkP50.p90, 23313536);
      expect(d.progress.requirements.map((r) => r.id), ['R3', 'R4', 'R2']);
      expect(d.progress.batches.firstWhere((b) => b.id == 'B6').shortCommit, 'a4e4f15');
      expect(d.progress.requirements.last.deliveredIn, 2 * 24 * _hour + 4 * _hour);
      expect(d.progress.unclassified.share, closeTo(270 / 272, 1e-9));
      final t311 = d.progress.open.firstWhere((t) => t.code == 'T311');
      expect(t311.incidents.map((i) => i.id), ['inc_1', 'inc_2']);
      expect(t311.incidents.last.critical, isTrue);
      expect(t311.incidents.first.critical, isFalse);
    });

    test('缺栏位与旧后端：照空的处理，不抛错', () {
      final d = TeamDashboard.fromJson({'generatedAt': 1000});
      expect(d.window.to, 1000);
      expect(d.window.range, DashboardRange.week);
      expect(d.progress.open, isEmpty);
      expect(d.headline.tasksDone.value, isNull);
      expect(d.members, isEmpty);
      final weird = TeamDashboard.fromJson({
        'generatedAt': 'x',
        'progress': {
          'gantt': 'nope',
          'requirements': [1, 'a', <String, dynamic>{}],
        },
      });
      expect(weird.progress.requirements.single.id, '');
      expect(weird.progress.batches, isEmpty);
    });

    test('进度：取消的不算分母，没有要做的任务时是 null', () {
      expect(const TaskCounts(total: 4, done: 1, cancelled: 1).share, closeTo(1 / 3, 1e-9));
      expect(const TaskCounts(total: 2, cancelled: 2).share, isNull);
      expect(const TaskCounts().share, isNull);
    });
  });

  group('写法', () {
    test('时长：秒、分钟、小时、天', () {
      expect(dashboardDuration(1698), '1.7 秒');
      expect(dashboardDuration(3000), '3 秒');
      expect(dashboardDuration(1725239), '29 分钟');
      expect(dashboardDuration(23313536), '6.5 小时');
      expect(dashboardDuration(2 * 24 * _hour + 4 * _hour), '2 天 4 小时');
      expect(dashboardDuration(3 * 24 * _hour), '3 天');
    });

    test('百分比', () {
      expect(dashboardPercent(0.72), '72%');
      expect(dashboardPercent(0.666), '67%');
    });

    test('变化：方向、好坏与读屏的说法', () {
      final done = metricChange(
        value: 46,
        previous: 39,
        kind: MetricKind.count,
        higherIsBetter: true,
        range: DashboardRange.week,
      )!;
      expect(done.arrow, '▲ 7');
      expect(done.spoken, '较上 7 天增加 7 项');
      expect(done.better, isTrue);
      final pass = metricChange(
        value: 0.72,
        previous: 0.70,
        kind: MetricKind.share,
        higherIsBetter: true,
        range: DashboardRange.week,
      )!;
      expect(pass.arrow, '▲ 2 个百分点');
      expect(pass.better, isTrue);
      final rework = metricChange(
        value: 0.25,
        previous: 0.22,
        kind: MetricKind.share,
        higherIsBetter: false,
        range: DashboardRange.day,
      )!;
      expect(rework.arrow, '▲ 3 个百分点');
      expect(rework.spoken, '较上 24 小时增加 3 个百分点');
      expect(rework.better, isFalse, reason: '返工率上升是变差');
      final work = metricChange(
        value: 1725239,
        previous: 1860000,
        kind: MetricKind.duration,
        higherIsBetter: false,
        range: DashboardRange.week,
      )!;
      expect(work.arrow, '▼ 2 分钟');
      expect(work.better, isTrue, reason: '处理时长下降是变好');
      final flat = metricChange(
        value: 0.701,
        previous: 0.70,
        kind: MetricKind.share,
        higherIsBetter: true,
        range: DashboardRange.week,
      )!;
      expect(flat.arrow, '持平');
      expect(flat.better, isNull);
      expect(
        metricChange(value: 3, previous: 1, kind: MetricKind.count, higherIsBetter: true, range: DashboardRange.all),
        isNull,
      );
      expect(
        metricChange(
          value: null,
          previous: 1,
          kind: MetricKind.count,
          higherIsBetter: true,
          range: DashboardRange.week,
        ),
        isNull,
      );
    });
  });

  group('需求与批次的分组', () {
    test('开放的在前、已完成的在后，跨需求在最后，指向清单外的需求也算跨需求', () {
      final progress = DashboardProgress(
        requirements: [
          const DashboardRequirement(id: 'R2', title: '旧', status: 'done'),
          const DashboardRequirement(id: 'R3', title: '新', status: 'open'),
        ],
        batches: [
          const DashboardBatch(id: 'B1', requirementId: 'R2', title: 'a', status: 'merged'),
          const DashboardBatch(id: 'B2', requirementId: 'R3', title: 'b', status: 'running'),
          const DashboardBatch(id: 'B3', title: 'c', status: 'running'),
          const DashboardBatch(id: 'B4', requirementId: 'R9', title: 'd', status: 'running'),
        ],
      );
      final groups = progressGroups(progress);
      expect(groups.map((g) => g.requirement?.id), ['R3', 'R2', null]);
      expect(groups.first.batches.map((b) => b.id), ['B2']);
      expect(groups.last.cross, isTrue);
      expect(groups.last.batches.map((b) => b.id), ['B3', 'B4']);
    });

    test('状态文字照后端', () {
      expect(batchStatusText('integrating'), '整合中');
      expect(batchStatusText('merged'), '已合入');
      expect(requirementStatusText('open'), '开放');
    });
  });

  group('需求与批次的时间', () {
    const tz = 480;
    final now = dashboardNow;
    DashboardBatch batch(String status, {int? started, int? ended, String? requirement}) => DashboardBatch(
      id: 'B1',
      requirementId: requirement,
      title: '',
      status: status,
      startedAt: started,
      endedAt: ended,
      tasks: const TaskCounts(),
    );

    test('批次：进行中写开始日期与已进行，已合入写用时；没有时间或已取消时不写', () {
      expect(
        batchTimeText(
          batch('running', started: now - 2 * 24 * _hour),
          now: now,
          tz: tz,
        ),
        matches(RegExp(r'^开始于 \d\d/\d\d · 已进行 2 天$')),
      );
      expect(
        batchTimeText(
          batch('integrating', started: now - 3 * _hour),
          now: now,
          tz: tz,
        ),
        endsWith('已进行 3 小时'),
      );
      expect(
        batchTimeText(
          batch('merged', started: now - 5 * _hour, ended: now - _hour),
          now: now,
          tz: tz,
        ),
        '已合入 · 用时 4 小时',
      );
      expect(
        batchTimeText(batch('running'), now: now, tz: tz),
        isNull,
        reason: '尚未开始',
      );
      expect(
        batchTimeText(
          batch('merged', started: now - _hour),
          now: now,
          tz: tz,
        ),
        isNull,
        reason: '缺结束时间不猜',
      );
      expect(
        batchTimeText(
          batch('cancelled', started: now - _hour, ended: now),
          now: now,
          tz: tz,
        ),
        isNull,
      );
    });

    test('开始日期照面板时区', () {
      // 2026/12/06 23:30 UTC 在 UTC+8 是 12/07。
      final at = DateTime.utc(2026, 12, 6, 23, 30).millisecondsSinceEpoch;
      expect(batchTimeText(batch('running', started: at), now: at + _hour, tz: 480), startsWith('开始于 12/07'));
      expect(batchTimeText(batch('running', started: at), now: at + _hour, tz: 0), startsWith('开始于 12/06'));
    });

    test('需求：开始于最早开始的批次；已完成从那时算用时，没有批次时写「自登记起用时」；尚未开始不写', () {
      const open = DashboardRequirement(id: 'R1', title: '', status: 'open', tasks: TaskCounts());
      expect(
        requirementTimeText(open, const [], now: now, tz: tz),
        isNull,
        reason: '没有批次开始，尚未开始',
      );
      final batches = [
        batch('running', started: now - 6 * _hour, requirement: 'R1'),
        batch('merged', started: now - 30 * _hour, ended: now - 20 * _hour, requirement: 'R1'),
        batch('running', started: now - 90 * _hour, requirement: 'R9'),
      ];
      expect(requirementStartedAt(open, batches), now - 30 * _hour);
      expect(requirementTimeText(open, batches, now: now, tz: tz), endsWith('已进行 1 天 6 小时'));
      final done = DashboardRequirement(
        id: 'R1',
        title: '',
        status: 'done',
        createdAt: now - 40 * _hour,
        finishedAt: now - 10 * _hour,
        tasks: const TaskCounts(),
      );
      expect(requirementTimeText(done, batches, now: now, tz: tz), '已完成 · 用时 20 小时');
      expect(requirementTimeText(done, const [], now: now, tz: tz), '已完成 · 自登记起用时 1 天 6 小时');
      const cancelled = DashboardRequirement(id: 'R1', title: '', status: 'cancelled', tasks: TaskCounts());
      expect(requirementTimeText(cancelled, batches, now: now, tz: tz), isNull);
    });
  });

  group('需要处理与进行中', () {
    test('卡住的在前（持续时间由长到短），再来等你批准，其他依送达时间', () {
      final sorted = sortOpenTasks(sampleDashboard().progress.open);
      expect(sorted.map((t) => t.code), ['T311', 'T325', 'T330', 'T320', 'T321']);
    });

    test('「需要处理」另外排序：严重卡住 → 等你批准 → 非严重卡住 → 已暂停，同一级没有起点的排在后面', () {
      final open = sampleDashboard().progress.open.where(openTaskNeedsAttention).toList();
      expect(sortNeedsTasks(open).map((t) => t.code), ['T311', 'T330', 'T325']);
      OpenTask task(String code, {String status = 'running', String? kind, int? since, bool waiting = false}) =>
          OpenTask.fromJson({
            'taskId': code,
            'code': code,
            'title': '',
            'status': status,
            'waitingApproval': waiting,
            'incidents': [
              if (kind != null) {'id': 'i_$code', 'kind': kind, 'since': ?since, 'reason': kind},
            ],
          });
      final sorted = sortNeedsTasks([
        task('P1', status: 'blocked'),
        task('S1', kind: 'noProgress', since: dashboardNow - 1000),
        task('W1', waiting: true),
        task('S2', kind: 'noProgress', since: dashboardNow - 9000),
        task('C1', kind: 'exited'),
        task('C2', kind: 'exited', since: dashboardNow - 5000),
      ]);
      // 沒有起點的 C1 排在有起點的 C2 後面（網頁版 `1 << 62` 是 0 時會排到最前）。
      expect(sorted.map((t) => t.code), ['C2', 'C1', 'W1', 'S2', 'S1', 'P1']);
    });

    test('没有时间的排在有时间的后面，不靠大数（网页版位移只有 32 位元）', () {
      expect(compareTimes(null, 5), 1);
      expect(compareTimes(5, null), -1);
      expect(compareTimes(null, null), 0);
      expect(compareTimes(3, 5), lessThan(0));
      final sorted = sortOpenTasks([
        OpenTask.fromJson({'taskId': 'a', 'code': 'A', 'title': '', 'status': 'running'}),
        OpenTask.fromJson({'taskId': 'b', 'code': 'B', 'title': '', 'status': 'running', 'delivered': dashboardNow}),
      ]);
      expect(sorted.map((t) => t.code), ['B', 'A']);
    });

    test('分两段：卡住、暂停、等你批准归「需要处理」；项数照事故去重，暂停与等你批准各算一项', () {
      final open = sampleDashboard().progress.open;
      final needs = [
        for (final t in open)
          if (openTaskNeedsAttention(t)) t.code,
      ];
      expect(needs, unorderedEquals(['T311', 'T325', 'T330']));
      expect(openTaskPendingUnits(open.where(openTaskNeedsAttention)), 4);
      // 同一件事故出現在兩個任務上只算一次。
      OpenTask task(String code, String incident) => OpenTask.fromJson({
        'taskId': code,
        'code': code,
        'title': '',
        'status': 'running',
        'incidents': [
          {'id': incident, 'kind': 'noProgress', 'since': dashboardNow, 'reason': '无进展'},
        ],
      });
      expect(openTaskPendingUnits([task('A', 'inc'), task('B', 'inc')]), 1);
    });

    test('原因：每件事故一条，暂停、等你与处理中各有文字', () {
      final open = {for (final t in sampleDashboard().progress.open) t.code: t};
      expect(openTaskReasons(open['T311']!), ['15 分钟无进展', '已停止，未汇报']);
      expect(openTaskReasons(open['T325']!), ['已暂停']);
      expect(open['T325']!.stuckSince, isNull, reason: '暂停没有事件时不写持续时间');
      expect(openTaskReasons(open['T330']!), ['等待你批准']);
      expect(openTaskReasons(open['T321']!), ['尚未送达']);
      expect(openTaskReasons(open['T320']!), ['处理中']);
    });

    test('等你批准或回答的事故归「等你」，不算卡住，也不写两次', () {
      final task = OpenTask.fromJson({
        'taskId': 't9',
        'code': 'T340',
        'title': '问答',
        'status': 'running',
        'delivered': dashboardNow - 60000,
        'waitingApproval': true,
        'incidents': [
          {'id': 'i9', 'kind': 'awaitingAnswer', 'since': dashboardNow - 30000, 'reason': '等待你回答'},
        ],
      });
      expect(task.stuck, isFalse);
      expect(task.stuckSince, isNull);
      expect(openTaskReasons(task), ['等待你回答']);
      final sorted = sortOpenTasks([...sampleDashboard().progress.open, task]);
      expect(sorted.map((t) => t.code).take(4), ['T311', 'T325', 'T330', 'T340']);
    });
  });

  group('分桶', () {
    const hour = 3600000;
    const day = 24 * hour;
    test('照回应的 bucket，没有时照跨度推：2 天以内每小时、超过 90 天每周、其余每天', () {
      expect(ChartBucket.parse('week', span: day), ChartBucket.week);
      expect(ChartBucket.parse(null, span: 2 * day), ChartBucket.hour);
      expect(ChartBucket.parse(null, span: 7 * day), ChartBucket.day);
      expect(ChartBucket.parse('', span: 91 * day), ChartBucket.week);
      final window = DashboardWindow.fromJson({'from': 0, 'to': 30 * day, 'bucket': 'hour'}, fallbackTo: 0);
      expect(window.bucketKind, ChartBucket.hour);
      expect(DashboardWindow.fromJson({'from': 0, 'to': 120 * day}, fallbackTo: 0).bucketKind, ChartBucket.week);
    });

    test('第一桶早于窗的起点时截到窗内，整桶在窗外的去掉', () {
      // 7 天窗从 12/01 15:25（UTC+8）起，第一桶从当地零点开始。
      final from = DateTime.utc(2026, 12, 1, 7, 25).millisecondsSinceEpoch;
      final midnight = DateTime.utc(2026, 11, 30, 16).millisecondsSinceEpoch;
      final points = [(at: midnight + day, value: 2.0), (at: midnight, value: 1.0), (at: midnight - day, value: 9.0)];
      final series = windowSeries(points, ChartBucket.day, windowFrom: from, windowTo: from + 7 * day);
      expect(series.map((p) => p.value), [1.0, 2.0]);
      expect(series.first.from, from);
      expect(series.first.to, midnight + day);
      expect(series.last.from, midnight + day);
      expect(bucketInWindow(from + 7 * day, ChartBucket.hour, windowFrom: from, windowTo: from + 7 * day), isNull);
    });

    test('分桶标签：小时桶「HH:00」、每天第一个写日期；天桶「MM/DD」、今天写「今天」；周桶「MM/DD 起」（统筹决定）', () {
      // 12/01 00:00（UTC+8）。
      final midnight = DateTime.utc(2026, 11, 30, 16).millisecondsSinceEpoch;
      expect(bucketLabel(midnight + 8 * hour, ChartBucket.hour, tz: 480), '12/01 08:00', reason: '第一桶写日期');
      expect(bucketLabel(midnight + 9 * hour, ChartBucket.hour, tz: 480, previous: midnight + 8 * hour), '09:00');
      expect(
        bucketLabel(midnight + day, ChartBucket.hour, tz: 480, previous: midnight + day - hour),
        '12/02 00:00',
        reason: '跨日后的第一桶写日期',
      );
      // 第一桶早于窗的起点（15:25）：照桶的起点写整点。
      expect(bucketLabel(midnight + 15 * hour, ChartBucket.hour, tz: 480, previous: midnight + 14 * hour), '15:00');
      expect(bucketLabel(midnight, ChartBucket.day, tz: 480, now: midnight + day + hour), '12/01');
      expect(bucketLabel(midnight + day, ChartBucket.day, tz: 480, now: midnight + day + hour), '今天');
      expect(bucketLabel(midnight, ChartBucket.week, tz: 480), '12/01 起');
      // 整列一次算：每天第一个小时桶带日期、小时桶取整点、天桶的今天。
      final hours = [for (var h = 22; h <= 25; h++) midnight + h * hour];
      expect(bucketLabels(hours, ChartBucket.hour, tz: 480, now: midnight + 26 * hour), [
        '12/01 22:00',
        '23:00',
        '12/02 00:00',
        '01:00',
      ]);
      expect(bucketLabels([midnight + 15 * hour + 25 * 60000], ChartBucket.hour, tz: 480, now: midnight), [
        '12/01 15:00',
      ]);
      expect(bucketLabels([midnight, midnight + day], ChartBucket.day, tz: 480, now: midnight + day + hour), [
        '12/01',
        '今天',
      ]);
    });
  });

  test('平均返工轮数照 quality.rework.avgRounds，缺这一栏时是 null', () {
    expect(sampleDashboard().reworkAvgRounds, 1.4);
    expect(TeamDashboard.fromJson(emptyDashboardJson()).reworkAvgRounds, isNull);
    expect(
      TeamDashboard.fromJson({
        ...sampleDashboardJson(),
        'quality': {
          'rework': {'avgRounds': null},
        },
      }).reworkAvgRounds,
      isNull,
    );
  });
}
