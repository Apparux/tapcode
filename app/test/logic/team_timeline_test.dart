// 團隊時間線純函式單元測試：
// 涵蓋能力判斷、依（成員、任務）彙總全部段落（穿插其他任務不拆筆、用時加總實際段落）、
// 進行中兩輪間停下與 paused 皆留在「正在进行」並計算時長且不計入已結束、cancelled 維持在完成區、
// 中途轉派歸各自成員、派工／續派／回報步驟擷取、分時段與團隊空檔偵測、跨日標題，以及忙碌時段收合保留失敗項可見。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team_timeline.dart';

void main() {
  const min = 60 * 1000;
  const hour = 60 * min;

  test('teamTimelineSupported 僅在 teamTimeline >= 1 或 true 時啟用', () {
    expect(teamTimelineSupported(const {}), isFalse);
    expect(teamTimelineSupported(const {'teamTimeline': 0}), isFalse);
    expect(teamTimelineSupported(const {'teamTimeline': false}), isFalse);
    expect(teamTimelineSupported(const {'teamTimeline': 1}), isTrue);
    expect(teamTimelineSupported(const {'teamTimeline': true}), isTrue);
  });

  test('mergeTimelineTaskRuns：同一成員同一任務（含穿插別的任務）彙總為一筆，輪數與用時算全部段落；中途轉派歸各自成員', () {
    const base = 1700000000000;
    const nowMs = base + 120 * min;
    final segments = [
      // m-be 先做 T20（20 分鐘），中間插做 T21（15 分鐘），再回頭做完 T20（15 分鐘）：
      // T20 必須彙總為單一筆（2 輪，最後結束於 base+65m，總用時 20+15=35 分鐘，不含中間做 T21 的時間）。
      const TimelineSegment(
        id: 's1',
        sessionId: 'm-be',
        taskId: 't20',
        taskCode: 'T20',
        title: '补齐快照分页索引查询',
        start: base,
        end: base + 20 * min,
        open: false,
        taskStatus: 'done',
      ),
      const TimelineSegment(
        id: 's2',
        sessionId: 'm-be',
        taskId: 't21',
        taskCode: 'T21',
        title: '修复连接池超时释放',
        start: base + 25 * min,
        end: base + 40 * min,
        open: false,
        taskStatus: 'done',
      ),
      const TimelineSegment(
        id: 's3',
        sessionId: 'm-be',
        taskId: 't20',
        taskCode: 'T20',
        title: '补齐快照分页索引查询',
        start: base + 50 * min,
        end: base + 65 * min,
        open: false,
        taskStatus: 'done',
      ),
      // T30 先由 m-fe 做一段，中途轉派給 m-fs 接手（仍在 running）：m-fe 那筆算已結束，只有最新接手的 m-fs 在進行中。
      const TimelineSegment(
        id: 's4',
        sessionId: 'm-fe',
        taskId: 't30',
        taskCode: 'T30',
        title: '重构通知订阅重连',
        start: base + 10 * min,
        end: base + 28 * min,
        open: false,
        taskStatus: 'running',
      ),
      const TimelineSegment(
        id: 's5',
        sessionId: 'm-fs',
        taskId: 't30',
        taskCode: 'T30',
        title: '重构通知订阅重连',
        start: base + 35 * min,
        open: true,
        taskStatus: 'running',
      ),
    ];

    final runs = mergeTimelineTaskRuns(segments);
    final beRuns = runs.where((r) => r.sessionId == 'm-be').toList();
    expect(beRuns, hasLength(2));
    final beT20 = beRuns.singleWhere((r) => r.taskCode == 'T20');
    expect(beT20.roundCount, 2);
    expect(beT20.inProgress, isFalse);
    expect(beT20.completedAt, base + 65 * min);
    expect(beT20.totalDurationMs(nowMs), 35 * min);

    final feT30 = runs.singleWhere((r) => r.sessionId == 'm-fe' && r.taskCode == 'T30');
    final fsT30 = runs.singleWhere((r) => r.sessionId == 'm-fs' && r.taskCode == 'T30');
    expect(feT30.inProgress, isFalse);
    expect(fsT30.inProgress, isTrue);
    expect(fsT30.hasOpenSegment, isTrue);
  });

  test('任務仍在進行但兩輪之間停下（無 open 段落）時，留在「正在进行」並計算已停下時長，絕不掉入完成區', () {
    const base = 1700000000000;
    const nowMs = base + 60 * min;
    final snap = TimelineSnapshot(
      schema: 1,
      teamId: 'team-between-rounds',
      asOf: nowMs,
      revision: 1,
      lastSeq: 1,
      digest: 'd',
      from: base - hour,
      to: nowMs,
      earliest: base,
      truncated: false,
      members: const [
        TimelineMember(sessionId: 'lead', name: '统筹', role: 'leader', agent: 'claude'),
        TimelineMember(sessionId: 'm0', name: '前端主力', role: 'member', agent: 'agy', colorIndex: 0),
      ],
      segments: const [
        TimelineSegment(
          id: 'r1',
          sessionId: 'm0',
          taskId: 't-active',
          taskCode: 'T88',
          title: '多轮打磨的进行中任务',
          start: base,
          end: base + 20 * min,
          open: false,
          taskStatus: 'running',
        ),
        TimelineSegment(
          id: 'r2',
          sessionId: 'm0',
          taskId: 't-active',
          taskCode: 'T88',
          title: '多轮打磨的进行中任务',
          start: base + 28 * min,
          end: base + 48 * min, // 距 nowMs 已停下 12 分鐘，無 open 段落，但 taskStatus 仍為 running
          open: false,
          taskStatus: 'running',
        ),
      ],
      links: const [],
      waits: const [],
      verifies: const [],
      marks: const [],
    );

    final model = buildTimelineViewModel(snap, nowMs: nowMs, tzOffsetMinutes: 0);
    expect(model.runningTasks, hasLength(1));
    final active = model.runningTasks.single;
    expect(active.taskCode, 'T88');
    expect(active.roundCount, 2);
    expect(active.inProgress, isTrue);
    expect(active.hasOpenSegment, isFalse);
    expect(active.isStoppedBetweenRounds, isTrue);
    expect(active.stoppedDurationMs(nowMs), 12 * min);
    expect(active.totalDurationMs(nowMs), 40 * min);

    // 完成流必須為空，絕不把進行中暫停等待下一輪的任務誤列為已完成。
    expect(model.endedTaskCount, 0);
    expect(model.blocks, isEmpty);
  });

  test('paused 任務尚未結束，歸入「正在进行」並計算暫停時長、不計入已結束；cancelled 維持在完成區且可參與收合，failed 與失敗驗證永不收合', () {
    final day1Noon = DateTime.utc(2026, 12, 24, 14, 0).millisecondsSinceEpoch;
    final day2Morning = DateTime.utc(2026, 12, 25, 9, 0).millisecondsSinceEpoch;
    final nowMs = day2Morning + 120 * min;

    final segments = <TimelineSegment>[
      TimelineSegment(
        id: 'old-1',
        sessionId: 'm0',
        taskId: 't-old',
        taskCode: 'T10',
        title: '昨天的历史收尾工作',
        start: day1Noon,
        end: day1Noon + 30 * min,
        open: false,
        taskStatus: 'done',
      ),
      TimelineSegment(
        id: 'paused-1',
        sessionId: 'm1',
        taskId: 't-paused',
        taskCode: 'T19',
        title: '等待外部接口确认而暂停的任务',
        start: nowMs - 45 * min,
        end: nowMs - 18 * min,
        open: false,
        taskStatus: 'paused',
      ),
      for (var i = 0; i < 8; i++)
        TimelineSegment(
          id: 'cur-$i',
          sessionId: i.isEven ? 'm0' : 'm1',
          taskId: 'tc-$i',
          taskCode: 'T${20 + i}',
          title: '今日批次任务 $i',
          start: day2Morning + i * 10 * min,
          end: day2Morning + i * 10 * min + 8 * min,
          open: false,
          taskStatus: i == 1
              ? 'failed'
              : i == 2
              ? 'cancelled'
              : 'done',
        ),
    ];

    final snap = TimelineSnapshot(
      schema: 1,
      teamId: 'team-p1',
      asOf: nowMs,
      revision: 1,
      lastSeq: 1,
      digest: 'd',
      from: day1Noon - hour,
      to: nowMs,
      earliest: day1Noon,
      truncated: false,
      members: const [
        TimelineMember(sessionId: 'lead', name: '统筹', role: 'leader', agent: 'claude'),
        TimelineMember(sessionId: 'm0', name: '前端主力', role: 'member', agent: 'agy', colorIndex: 0),
        TimelineMember(sessionId: 'm1', name: '后端主力', role: 'member', agent: 'codex', colorIndex: 1),
        TimelineMember(sessionId: 'm2', name: '空闲成员', role: 'member', agent: 'claude', colorIndex: 2),
      ],
      segments: segments,
      links: const [],
      waits: const [],
      verifies: [
        TimelineVerify(
          id: 'vf-1',
          name: '客户端回归测试',
          status: 'failed',
          start: day2Morning + 2 * min,
          end: day2Morning + 6 * min,
        ),
      ],
      marks: [TimelineMark(kind: 'batchMerged', ref: 'B12', title: '批次 B12 已合入', at: day2Morning + 95 * min)],
    );

    final model = buildTimelineViewModel(snap, nowMs: nowMs, tzOffsetMinutes: 0, defaultBucketVisible: 4);

    // paused 任務歸入「正在进行」，計算暫停 18 分鐘，不進入完成流，也不計入 endedTaskCount（1 筆昨日 + 8 筆今日 = 9 筆已結束）。
    expect(model.runningTasks.map((r) => r.taskCode), ['T19']);
    final pausedRun = model.runningTasks.single;
    expect(pausedRun.inProgress, isTrue);
    expect(pausedRun.isPaused, isTrue);
    expect(pausedRun.isStoppedBetweenRounds, isFalse);
    expect(pausedRun.isFailed, isFalse);
    expect(pausedRun.stoppedDurationMs(nowMs), 18 * min);
    expect(model.endedTaskCount, 9);

    final cancelledRun = model.allRuns.singleWhere((r) => r.taskCode == 'T22');
    expect(cancelledRun.inProgress, isFalse);
    expect(cancelledRun.isCancelled, isTrue);
    expect(cancelledRun.statusBadgeLabel, '已取消');

    final failedRun = model.allRuns.singleWhere((r) => r.taskCode == 'T21');
    expect(failedRun.isFailed, isTrue);
    expect(failedRun.statusBadgeLabel, '失败');

    expect(model.blocks.whereType<TimelineIdleGapBlock>(), isNotEmpty);
    final buckets = model.blocks.whereType<TimelineBucketBlock>().toList();
    for (final b in buckets) {
      expect(b.allEntries.any((e) => e is TimelineStreamTask && e.run.taskCode == 'T19'), isFalse);
    }
    final topBucket = buckets.first;
    expect(topBucket.foldedEntries, isNotEmpty);
    expect(topBucket.foldedEntries.any((e) => e.isCritical), isFalse);
    // cancelled 狀態落在後段時屬於非失敗項，可被收合；failed 任務與失敗驗證必須留在 visibleEntries。
    expect(topBucket.foldedEntries.any((e) => e is TimelineStreamTask && e.run.taskCode == 'T22'), isTrue);
    expect(topBucket.visibleEntries.any((e) => e is TimelineStreamTask && e.run.taskCode == 'T21'), isTrue);
    expect(topBucket.visibleEntries.any((e) => e is TimelineStreamVerify && e.verify.id == 'vf-1'), isTrue);
  });

  test('buildTaskProcessSteps 僅擷取對應成員與任務的派工、續派與回報，無紀錄時回傳空清單', () {
    const base = 1700000000000;
    final run = mergeTimelineTaskRuns(const [
      TimelineSegment(
        id: 's1',
        sessionId: 'm-be',
        taskId: 't1',
        taskCode: 'T1',
        title: '实现时间线汇总接口',
        start: base,
        end: base + 40 * min,
        open: false,
        taskStatus: 'done',
      ),
    ]).single;

    expect(buildTaskProcessSteps(run, const []), isEmpty);

    final steps = buildTaskProcessSteps(run, const [
      TimelineLink(seq: 1, kind: 'dispatch', from: 'lead', to: 'm-be', at: base, taskCode: 'T1', text: '请按只读事务实现投影'),
      TimelineLink(
        seq: 2,
        kind: 'dispatch',
        from: 'lead',
        to: 'm-fe',
        at: base + 5 * min,
        taskCode: 'T1',
        text: '其他成员的派工不应混入',
      ),
      TimelineLink(
        seq: 3,
        kind: 'dispatch',
        from: 'lead',
        to: 'm-be',
        at: base + 15 * min,
        taskCode: 'T1',
        text: '补充截断标记字段说明',
      ),
      TimelineLink(
        seq: 4,
        kind: 'report',
        from: 'm-be',
        to: 'lead',
        at: base + 40 * min,
        taskCode: 'T1',
        text: '接口与测试已完成',
      ),
    ]);

    expect(steps.map((s) => s.kind).toList(), [
      TimelineProcessKind.dispatch,
      TimelineProcessKind.followup,
      TimelineProcessKind.report,
    ]);
    expect(steps.map((s) => s.text).toList(), ['请按只读事务实现投影', '补充截断标记字段说明', '接口与测试已完成']);
  });
}
