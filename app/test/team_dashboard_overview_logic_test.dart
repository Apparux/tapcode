// 團隊面板「概览」現況優先純函式單元測試（當前批次卡、進行中目前步驟、需求主題狀態規則、手機精簡指標）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart' show CliReconnecting, CliState;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_dashboard.dart';
import 'package:tap_code/logic/team_dashboard_blocks.dart' show DashboardMember, MemberLiveState, MemberQuota;
import 'package:tap_code/logic/team_dashboard_overview.dart';
import 'package:tap_code/logic/team_pill.dart' show TeamBatchPhase;
import 'package:tap_code/logic/team_session.dart' show teamActiveCount;

import 'team_dashboard_fixture.dart';

void main() {
  group('dashboardCurrentBatch 當前批次卡文字與階段', () {
    test('整合中批次優先於開發中批次，階段沿用 TeamBatchPhase 與驗證結果', () {
      final dashboard = sampleDashboard();
      final team = sampleDashboardTeam();
      final verify = TeamVerifyReport.fromJson({
        'verify': [
          {'name': '后端测试'},
          {'name': 'Flutter 整套测试'},
          {'name': 'Flutter 网页版'},
        ],
        'jobs': [
          {
            'id': 'j1',
            'name': '后端测试',
            'status': 'passed',
            'contentHash': 'snap-1',
            'commit': 'abc1234',
            'queuedAt': ago(30 * 60 * 1000),
            'finishedAt': ago(20 * 60 * 1000),
            'requesters': ['s_lead'],
            'requests': {'s_lead': ago(30 * 60 * 1000)},
          },
          {
            'id': 'j2',
            'name': 'Flutter 整套测试',
            'status': 'running',
            'contentHash': 'snap-1',
            'commit': 'abc1234',
            'queuedAt': ago(25 * 60 * 1000),
            'requesters': ['s_lead'],
            'requests': {'s_lead': ago(25 * 60 * 1000)},
          },
        ],
      });

      final current = dashboardCurrentBatch(dashboard.progress, team: team, verify: verify, now: dashboardNow, tz: 480);
      expect(current, isNotNull);
      expect(current!.batch.id, 'B10');
      expect(current.phase, TeamBatchPhase.verifying);
      expect(current.phaseText, '整合验证 1/3');
      expect(current.headerText, 'B10 前后端 · 整合验证 1/3 · 任务 1/3');
      expect(current.requirementsText, '涉及 R4');
      expect(current.timeText, matches(RegExp(r'^开始于 \d\d/\d\d · 已进行 1 天 4 小时$')));
      expect(current.moreBatches, 3);
    });

    test('無驗證清單或僅開發中批次時正確推導阶段並去重彙整涉及需求', () {
      const progress = DashboardProgress(
        batches: [
          DashboardBatch(
            id: 'B4',
            requirementId: 'R9',
            title: '侧栏与面板',
            status: 'running',
            startedAt: dashboardNow - 2 * 3600000,
            tasks: TaskCounts(total: 7, done: 6, open: 1),
          ),
        ],
        open: [
          OpenTask(taskId: 'tk1', code: 'T1', title: '一', status: 'running', requirementId: 'R9', batchId: 'B4'),
          OpenTask(taskId: 'tk2', code: 'T2', title: '二', status: 'running', requirementId: 'R11', batchId: 'B4'),
          OpenTask(taskId: 'tk3', code: 'T3', title: '三', status: 'running', requirementId: 'R12', batchId: 'B4'),
          OpenTask(taskId: 'tk4', code: 'T4', title: '四', status: 'running', requirementId: 'R13', batchId: 'B4'),
          OpenTask(taskId: 'tk5', code: 'T5', title: '五', status: 'running', requirementId: 'R14', batchId: 'B4'),
        ],
      );

      final current = dashboardCurrentBatch(progress, now: dashboardNow, tz: 480);
      expect(current, isNotNull);
      expect(current!.phase, TeamBatchPhase.developing);
      expect(current.headerText, 'B4 侧栏与面板 · 开发中 · 6/7');
      expect(current.requirementsText, '涉及 R9、R11、R12、R13 等 5 项');
      expect(current.timeText, matches(RegExp(r'^开始于 \d\d/\d\d · 已进行 2 小时$')));
      expect(current.moreBatches, 0);
    });

    test('沒有進行中或整合中批次時返回 null', () {
      const progress = DashboardProgress(
        batches: [
          DashboardBatch(
            id: 'B1',
            title: '已合入',
            status: 'merged',
            startedAt: dashboardNow - 5 * 3600000,
            endedAt: dashboardNow - 3600000,
          ),
        ],
      );
      expect(dashboardCurrentBatch(progress, now: dashboardNow, tz: 480), isNull);
    });
  });

  group('openTaskCurrentStep 進行中任務「当前」取法', () {
    test('優先取 activity 第一個非空行，其次取 progress 去 Markdown 第一行', () {
      const task = OpenTask(taskId: 'id_T320', code: 'T320', title: '面板骨架', assignee: 's_fe', status: 'running');
      final withAct = sampleDashboardTeam(
        feActivity: '\n  flutter test   test/team_dashboard_test.dart\nsecond line',
        feProgress: '正在修改样式',
      );
      expect(openTaskCurrentStep(task, withAct), 'flutter test test/team_dashboard_test.dart');

      final withProg = sampleDashboardTeam(feActivity: null, feProgress: '```dart\n### 完成 `CurrentBatchCard` 排版\n次行');
      expect(openTaskCurrentStep(task, withProg), '完成 CurrentBatchCard 排版');

      final cleanProg = sampleDashboardTeam(feActivity: null, feProgress: '```\n- 已更新 `team_dashboard.dart` 顺序\n次行');
      expect(openTaskCurrentStep(task, cleanProg), '已更新 team_dashboard.dart 顺序');

      // 改用 progressPreviewLine 清理 **粗体**、[链接](路径)、表格列、~~删除线~~ 與跳脫字元。
      final richMd = sampleDashboardTeam(
        feActivity: null,
        feProgress: '| --- | --- |\n| **核心改动** | 已同步 [面板文件](docs/overview.md) 與 ~~旧版~~ \\*注释\\* |',
      );
      expect(openTaskCurrentStep(task, richMd), '核心改动 已同步 面板文件 與 旧版 *注释*');
    });

    test('成員已切至其他任務或非活躍狀態時不串台返回 null', () {
      const task = OpenTask(taskId: 'id_T320', code: 'T320', title: '面板骨架', assignee: 's_fe', status: 'running');
      final otherTask = sampleDashboardTeam(feTaskId: 'id_OTHER', feActivity: 'git status');
      expect(openTaskCurrentStep(task, otherTask), isNull);

      final idleTeam = TeamSummary.fromJson({
        'id': 't1',
        'name': '开发组',
        'projectId': 'p1',
        'members': [
          {
            'sessionId': 's_fe',
            'displayName': '前端',
            'role': 'member',
            'agent': 'claude',
            'state': 'idle',
            'liveState': 'idle',
            'taskId': 'id_T320',
            'activity': {'kind': 'command', 'text': 'old cmd', 'at': dashboardNow},
          },
        ],
      });
      expect(openTaskCurrentStep(task, idleTeam), isNull);

      // 成員 taskId 為空時，僅接受已送達且執行中／等待批准的任務；pending（尚未送達）或 blocked 不串台。
      final chatTeam = TeamSummary.fromJson({
        'id': 'tm_1',
        'name': '开发组',
        'projectId': 'p1',
        'members': [
          {
            'sessionId': 's_fe',
            'displayName': '前端',
            'role': 'member',
            'agent': 'claude',
            'status': 'running',
            'liveState': 'running',
            'activity': {'kind': 'command', 'text': 'git status', 'at': dashboardNow},
          },
        ],
      });
      const pendingTask = OpenTask(
        taskId: 'id_pending',
        code: 'T321',
        title: '甘特图',
        assignee: 's_fe',
        status: 'pending',
        delivered: null,
      );
      const blockedTask = OpenTask(
        taskId: 'id_blocked',
        code: 'T322',
        title: '暂停任务',
        assignee: 's_fe',
        status: 'blocked',
        delivered: 50,
      );
      const deliveredRunning = OpenTask(
        taskId: 'id_run',
        code: 'T323',
        title: '已送达运行任务',
        assignee: 's_fe',
        status: 'running',
        delivered: 50,
      );
      expect(openTaskCurrentStep(pendingTask, chatTeam), isNull);
      expect(openTaskCurrentStep(blockedTask, chatTeam), isNull);
      expect(openTaskCurrentStep(deliveredRunning, chatTeam), 'git status');
    });
  });

  group('requirementTopicStatus 與 requirementCurrentStep', () {
    test('依固定優先順序推導需求主題狀態：已完成 > 已取消 > 等待你批准 > 卡住 > 已暂停 > 推进中 > 未开始', () {
      const doneReq = DashboardRequirement(id: 'R1', title: '已完成项', status: 'done');
      const cancelledReq = DashboardRequirement(id: 'R2', title: '已取消项', status: 'cancelled');
      const waitReq = DashboardRequirement(
        id: 'R3',
        title: '等待批准项',
        status: 'open',
        tasks: TaskCounts(total: 3, done: 1, open: 2, stuck: 1),
      );
      const stuckReq = DashboardRequirement(
        id: 'R4',
        title: '卡住项',
        status: 'open',
        tasks: TaskCounts(total: 3, done: 1, open: 2, stuck: 1),
      );
      const pausedReq = DashboardRequirement(
        id: 'R7',
        title: '暂停项',
        status: 'open',
        tasks: TaskCounts(total: 2, done: 0, open: 2, stuck: 0),
      );
      const runningReq = DashboardRequirement(
        id: 'R5',
        title: '推进中项',
        status: 'open',
        tasks: TaskCounts(total: 4, done: 1, open: 3, stuck: 0),
      );
      const idleReq = DashboardRequirement(
        id: 'R6',
        title: '未开始项',
        status: 'open',
        tasks: TaskCounts(total: 0, done: 0, open: 0, stuck: 0),
      );
      const batches = [DashboardBatch(id: 'B1', requirementId: 'R3', title: '批次', status: 'running')];
      const openTasks = [
        OpenTask(
          taskId: 't-wait',
          code: 'T1',
          title: '等批',
          status: 'waiting_approval',
          waitingApproval: true,
          batchId: 'B1',
        ),
        OpenTask(
          taskId: 't-stuck',
          code: 'T2',
          title: '卡住',
          status: 'running',
          requirementId: 'R4',
          incidents: [
            DashboardIncident(id: 'inc-1', kind: 'stalled_15m', reason: '15 分钟无进展', since: dashboardNow - 600000),
          ],
        ),
        OpenTask(taskId: 't-paused', code: 'T4', title: '暂停', status: 'blocked', requirementId: 'R7'),
        OpenTask(taskId: 't-run', code: 'T3', title: '进行中', status: 'running', requirementId: 'R5'),
      ];

      expect(requirementTopicStatus(doneReq, batches: batches, openTasks: openTasks), RequirementTopicStatus.done);
      expect(
        requirementTopicStatus(cancelledReq, batches: batches, openTasks: openTasks),
        RequirementTopicStatus.cancelled,
      );
      expect(
        requirementTopicStatus(waitReq, batches: batches, openTasks: openTasks),
        RequirementTopicStatus.waitingApproval,
      );
      expect(requirementTopicStatus(stuckReq, batches: batches, openTasks: openTasks), RequirementTopicStatus.stuck);
      expect(requirementTopicStatus(pausedReq, batches: batches, openTasks: openTasks), RequirementTopicStatus.paused);
      expect(
        requirementTopicStatus(runningReq, batches: batches, openTasks: openTasks),
        RequirementTopicStatus.inProgress,
      );
      expect(
        requirementTopicStatus(idleReq, batches: batches, openTasks: openTasks),
        RequirementTopicStatus.notStarted,
      );
    });

    test('requirementCurrentStep 取正在跑任務的即時步驟，舊後端缺 requirementId／batchId 時退回 null', () {
      const req = DashboardRequirement(id: 'R3', title: '团队面板', status: 'open');
      const taskWithIds = OpenTask(
        taskId: 'id_T320',
        code: 'T320',
        title: '面板骨架',
        assignee: 's_fe',
        requirementId: 'R3',
        batchId: 'B8',
        status: 'running',
      );
      const legacyTask = OpenTask(taskId: 'id_T320', code: 'T320', title: '面板骨架', assignee: 's_fe', status: 'running');
      final team = sampleDashboardTeam(feActivity: 'flutter analyze');
      expect(
        requirementCurrentStep(req, batches: const [], openTasks: const [taskWithIds], team: team),
        '当前：flutter analyze',
      );
      expect(requirementCurrentStep(req, batches: const [], openTasks: const [taskWithIds]), '当前：T320 面板骨架');
      expect(requirementCurrentStep(req, batches: const [], openTasks: const [legacyTask], team: team), isNull);

      // 僅剩尚未送達（pending）或已暫停（blocked）任務時，不寫成正在進行的「当前：…」。
      const onlyPending = OpenTask(
        taskId: 'id_p',
        code: 'T321',
        title: '甘特图',
        assignee: 's_fe',
        requirementId: 'R3',
        status: 'pending',
      );
      const onlyBlocked = OpenTask(
        taskId: 'id_b',
        code: 'T325',
        title: '暂停的任务',
        assignee: 's_fe',
        requirementId: 'R3',
        status: 'blocked',
        blockedSince: 100,
      );
      expect(
        requirementCurrentStep(req, batches: const [], openTasks: const [onlyPending, onlyBlocked], team: team),
        isNull,
      );
    });

    test('跨需求批次中已標註 requirementId 的任務不串入批次所屬的另一個需求', () {
      const r1 = DashboardRequirement(
        id: 'R1',
        title: '概览现况',
        status: 'open',
        tasks: TaskCounts(total: 4, done: 2, cancelled: 0, open: 2, stuck: 0),
      );
      const r2 = DashboardRequirement(
        id: 'R2',
        title: '审批优化',
        status: 'open',
        tasks: TaskCounts(total: 2, done: 0, cancelled: 0, open: 2, stuck: 0),
      );
      const batch = DashboardBatch(
        id: 'B4',
        requirementId: 'R1',
        title: '混合批次',
        status: 'running',
        tasks: TaskCounts(total: 4, done: 1, cancelled: 0, open: 3, stuck: 0),
      );
      const waitInR2 = OpenTask(
        taskId: 'tk-wait',
        code: 'T510',
        title: '审批弹窗',
        requirementId: 'R2',
        batchId: 'B4',
        status: 'waiting_approval',
        waitingApproval: true,
      );
      const fallbackByBatch = OpenTask(
        taskId: 'tk-b4',
        code: 'T511',
        title: '仅挂批次任务',
        batchId: 'B4',
        status: 'running',
      );
      expect(
        requirementTopicStatus(r1, batches: const [batch], openTasks: const [waitInR2, fallbackByBatch]),
        RequirementTopicStatus.inProgress,
      );
      expect(
        requirementTopicStatus(r2, batches: const [batch], openTasks: const [waitInR2, fallbackByBatch]),
        RequirementTopicStatus.waitingApproval,
      );
      expect(
        openTasksForRequirement(r1, const [batch], const [waitInR2, fallbackByBatch]).map((t) => t.taskId).toList(),
        ['tk-b4'],
      );
    });
  });

  test('mobileHeadlineSummaryText 格式化完整數值與缺資料佔位符', () {
    final full = sampleDashboard().headline;
    expect(mobileHeadlineSummaryText(full, DashboardRange.week), '近 7 天：完成 46 · 首次通过 72% · 返工 25%');
    expect(mobileHeadlineSummaryText(const DashboardHeadline(), DashboardRange.day), '近 24 小时：完成 — · 首次通过 — · 返工 —');
  });

  group('概覽頁：成員條排序與活躍數、四種團隊狀態、精簡清單與需求急迫度排序', () {
    test('overviewMemberStrip 照等你批准 > 卡住／額度用完 > 工作中 > 空閒 > 休假／休眠排序，上限 6 位並與 teamActiveCount 一致', () {
      final team = TeamSummary.fromJson({
        'id': 't1',
        'name': '开发组',
        'projectId': 'p1',
        'members': [
          {
            'sessionId': 's_sleep',
            'displayName': '运维',
            'role': 'member',
            'agent': 'claude',
            'liveState': 'sleeping',
            'sortOrder': 1,
          },
          {
            'sessionId': 's_idle',
            'displayName': '测试',
            'role': 'member',
            'agent': 'codex',
            'liveState': 'idle',
            'sortOrder': 2,
          },
          {
            'sessionId': 's_work1',
            'displayName': '前端',
            'role': 'member',
            'agent': 'antigravity',
            'liveState': 'running',
            'sortOrder': 3,
          },
          {
            'sessionId': 's_work2',
            'displayName': '统筹',
            'role': 'leader',
            'agent': 'claude',
            'liveState': 'running',
            'sortOrder': 0,
          },
          {
            'sessionId': 's_quota',
            'displayName': '全栈',
            'role': 'member',
            'agent': 'claude',
            'liveState': 'quota_exhausted',
            'quota': {'exhausted': true},
            'sortOrder': 4,
          },
          {
            'sessionId': 's_wait',
            'displayName': '后端',
            'role': 'member',
            'agent': 'codex',
            'liveState': 'waiting_approval',
            'sortOrder': 5,
          },
          {
            'sessionId': 's_vac',
            'displayName': '设计',
            'role': 'member',
            'agent': 'antigravity',
            'liveState': 'idle',
            'vacation': {'since': 1},
            'sortOrder': 6,
          },
          {
            'sessionId': 's_soft',
            'displayName': '架构',
            'role': 'member',
            'agent': 'claude',
            'liveState': 'running',
            'sortOrder': 7,
          },
        ],
      });
      const openTasks = [
        OpenTask(
          taskId: 'tk-soft',
          code: 'T901',
          title: '慢任务',
          assignee: 's_soft',
          status: 'running',
          incidents: [DashboardIncident(id: 'i1', kind: 'noProgress', reason: '15 分钟无进展', since: 100)],
        ),
      ];
      final strip = overviewMemberStrip(team: team, openTasks: openTasks);
      expect(strip.activeCount, teamActiveCount(team));
      expect(strip.totalCount, 8);
      expect(strip.activeText, '${teamActiveCount(team)}/8 活跃');
      expect(strip.tabCountText, '${teamActiveCount(team)}/8');
      expect(strip.visible.length, 6);
      expect(strip.overflow, 2);
      expect(strip.items.map((m) => m.sessionId).toList(), [
        's_wait', // 等你批准
        's_quota', // 嚴重／額度用完
        's_soft', // 非嚴重卡住
        's_work2', // 工作中（sortOrder 0）
        's_work1', // 工作中（sortOrder 3）
        's_idle', // 空閒
        's_sleep', // 休眠
        's_vac', // 休假
      ]);
      expect(strip.items[0].tone, OverviewMemberTone.waitingApproval);
      expect(strip.items[1].tone, OverviewMemberTone.stuckCritical);
      expect(strip.items[2].tone, OverviewMemberTone.stuckSoft);
      expect(strip.items[3].tone, OverviewMemberTone.working);
      expect(strip.items[5].tone, OverviewMemberTone.idle);
      expect(strip.items[6].tone, OverviewMemberTone.away);
      expect(strip.items[7].tone, OverviewMemberTone.away);
    });

    test('overviewMemberStrip 在沒有 team 時退回 dashboardMembers 並維持相同排序與口徑', () {
      const members = [
        DashboardMember(
          sessionId: 'm1',
          displayName: '闲人',
          agent: 'claude',
          state: MemberLiveState(liveState: 'idle'),
        ),
        DashboardMember(
          sessionId: 'm2',
          displayName: '爆额',
          agent: 'codex',
          state: MemberLiveState(liveState: 'quota_exhausted', quota: MemberQuota(exhausted: true)),
        ),
        DashboardMember(
          sessionId: 'm3',
          displayName: '干活',
          agent: 'antigravity',
          state: MemberLiveState(liveState: 'running'),
        ),
      ];
      final strip = overviewMemberStrip(dashboardMembers: members);
      expect(strip.activeCount, 1);
      expect(strip.totalCount, 3);
      expect(strip.items.map((m) => m.sessionId).toList(), ['m2', 'm3', 'm1']);
      // 工作中的成員正在重新連線模型服務：狀態寫第幾次（跟會話欄、成員表同一句）。
      final retrying = overviewMemberStrip(
        dashboardMembers: members,
        memberCli: (id) => id == 'm3'
            ? const CliState(state: 'busy', since: 1, reconnecting: CliReconnecting(attempt: 2, max: 5))
            : null,
      );
      expect(retrying.items.firstWhere((m) => m.sessionId == 'm3').statusLabel, '正在重新连接（第 2/5 次）');
      expect(strip.items.firstWhere((m) => m.sessionId == 'm3').statusLabel, '工作中');
    });

    test('overviewStatusSummary 正確辨識四種團隊狀態與文字', () {
      final idleProgress = DashboardProgress(
        batches: [
          DashboardBatch(
            id: 'B6',
            title: '引导页',
            status: 'merged',
            startedAt: ago(5 * 24 * 3600000),
            endedAt: ago(3 * 24 * 3600000),
            tasks: const TaskCounts(total: 6, done: 6),
          ),
        ],
      );
      final idleTeam = TeamSummary.fromJson({
        'id': 't1',
        'name': '开发组',
        'projectId': 'p1',
        'members': [
          {'sessionId': 's1', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'idle'},
          {'sessionId': 's2', 'displayName': '前端', 'role': 'member', 'agent': 'antigravity', 'liveState': 'idle'},
        ],
      });
      final idle = overviewStatusSummary(
        progress: idleProgress,
        openTasks: const [],
        needs: const [],
        pendingCount: 0,
        team: idleTeam,
        now: dashboardNow,
        tz: 480,
      );
      expect(idle.mode, OverviewTeamMode.idle);
      expect(idle.showProgressBar, isFalse);
      expect(idle.headlineText, '团队空闲 · 上次合入 B6 · 3 天前');
      expect(idle.memberStrip.activeText, '0/2 活跃');

      // 整合驗證中（無待處理）
      final verifyReport = TeamVerifyReport.fromJson({
        'verify': [
          {'name': '后端测试'},
        ],
        'jobs': [
          {
            'id': 'j1',
            'name': '后端测试',
            'status': 'running',
            'contentHash': 'snap',
            'queuedAt': ago(5 * 60000),
            'startedAt': ago(3 * 60000),
            'requesters': ['s1'],
            'requests': {'s1': ago(5 * 60000)},
          },
        ],
      });
      final verifyingProgress = DashboardProgress(
        batches: [
          DashboardBatch(
            id: 'B10',
            title: '前后端',
            status: 'integrating',
            startedAt: ago(2 * 3600000),
            tasks: const TaskCounts(total: 3, done: 3),
          ),
        ],
      );
      final verifying = overviewStatusSummary(
        progress: verifyingProgress,
        openTasks: const [],
        needs: const [],
        pendingCount: 0,
        team: idleTeam,
        verify: verifyReport,
        now: dashboardNow,
        tz: 480,
      );
      expect(verifying.mode, OverviewTeamMode.verifying);
      expect(verifying.showProgressBar, isTrue);
      expect(verifying.activeVerify?.lineText, '当前验证：后端测试 · 已运行 3 分钟');
      expect(verifying.elapsedText, '已进行 2 小时');
      expect(verifying.memberStrip.items.every((m) => m.tone == OverviewMemberTone.idle), isTrue);

      // 有人等你批准或卡住
      final full = sampleDashboard();
      final open = sortOpenTasks(full.progress.open);
      final needs = open.where(openTaskNeedsAttention).toList();
      final attention = overviewStatusSummary(
        progress: full.progress,
        openTasks: open,
        needs: needs,
        pendingCount: 4,
        team: sampleDashboardTeam(),
        now: dashboardNow,
        tz: 480,
      );
      expect(attention.mode, OverviewTeamMode.attention);
      expect(attention.hasWaitingApproval, isTrue);
      expect(attention.hasCriticalIssue, isTrue);
      expect(attention.elapsedText, '已进行 1 天 4 小时');
    });

    test('needsTaskPrimaryReason 選最嚴重原因並把其餘事故收成 +N', () {
      final t311 = sampleDashboard().progress.open.firstWhere((t) => t.code == 'T311');
      final reason = needsTaskPrimaryReason(t311, now: dashboardNow);
      expect(reason.kind, NeedsReasonKind.critical);
      expect(reason.text, '已停止，未汇报');
      expect(reason.extraCount, 1);
      expect(reason.displayText, '已停止，未汇报 +1');
      expect(reason.allReasons, ['已停止，未汇报', '15 分钟无进展']);

      final t330 = sampleDashboard().progress.open.firstWhere((t) => t.code == 'T330');
      final wait = needsTaskPrimaryReason(t330, now: dashboardNow);
      expect(wait.kind, NeedsReasonKind.waiting);
      expect(wait.displayText, '等待你批准');

      final t325 = sampleDashboard().progress.open.firstWhere((t) => t.code == 'T325');
      final paused = needsTaskPrimaryReason(t325, now: dashboardNow);
      expect(paused.kind, NeedsReasonKind.paused);
      expect(paused.displayText, '已暂停');
    });

    test('overviewRunningLimit 與 overviewRunningSecondaryLine', () {
      expect(overviewRunningLimit(hasNeeds: true), 3);
      expect(overviewRunningLimit(hasNeeds: false), 5);

      final t320 = sampleDashboard().progress.open.firstWhere((t) => t.code == 'T320');
      final t321 = sampleDashboard().progress.open.firstWhere((t) => t.code == 'T321');
      expect(overviewRunningSecondaryLine(t320, sampleDashboardTeam()), (
        text: '当前：flutter test test/team_dashboard_test.dart',
        isStep: true,
      ));
      expect(overviewRunningSecondaryLine(t320, null), (text: '处理中', isStep: false));
      expect(overviewRunningSecondaryLine(t321, sampleDashboardTeam()), (text: '尚未送达', isStep: false));
    });

    test('overviewRequirementsPlan 開放需求依急迫度排序，已完成合成一組、跨需求分出開放與已合入', () {
      const progress = DashboardProgress(
        requirements: [
          DashboardRequirement(id: 'R-idle', title: '未开始', status: 'open'),
          DashboardRequirement(
            id: 'R-prog',
            title: '推进中',
            status: 'open',
            tasks: TaskCounts(total: 3, done: 1, open: 2),
          ),
          DashboardRequirement(id: 'R-done', title: '已完成', status: 'done', tasks: TaskCounts(total: 2, done: 2)),
          DashboardRequirement(
            id: 'R-soft',
            title: '非严重卡住',
            status: 'open',
            tasks: TaskCounts(total: 2, done: 0, open: 2, stuck: 1),
          ),
          DashboardRequirement(
            id: 'R-crit',
            title: '严重卡住',
            status: 'open',
            tasks: TaskCounts(total: 2, done: 0, open: 2, stuck: 1),
          ),
          DashboardRequirement(
            id: 'R-wait',
            title: '等你批准',
            status: 'open',
            tasks: TaskCounts(total: 2, done: 0, open: 2),
          ),
          DashboardRequirement(
            id: 'R-pause',
            title: '已暂停',
            status: 'open',
            tasks: TaskCounts(total: 2, done: 0, open: 2),
          ),
        ],
        batches: [
          DashboardBatch(id: 'B-open', title: '跨需求进行中', status: 'integrating'),
          DashboardBatch(id: 'B-merged', title: '跨需求已合入', status: 'merged'),
        ],
      );
      const openTasks = [
        OpenTask(
          taskId: 't1',
          code: 'T1',
          title: 'a',
          requirementId: 'R-soft',
          status: 'running',
          incidents: [DashboardIncident(id: 'i1', kind: 'noProgress', reason: '15 分钟无进展')],
        ),
        OpenTask(
          taskId: 't2',
          code: 'T2',
          title: 'b',
          requirementId: 'R-crit',
          status: 'running',
          incidents: [DashboardIncident(id: 'i2', kind: 'exited', reason: '已停止，未汇报')],
        ),
        OpenTask(
          taskId: 't3',
          code: 'T3',
          title: 'c',
          requirementId: 'R-wait',
          status: 'waiting_approval',
          waitingApproval: true,
        ),
        OpenTask(taskId: 't4', code: 'T4', title: 'd', requirementId: 'R-pause', status: 'blocked'),
      ];
      final plan = overviewRequirementsPlan(progress, openTasks: openTasks);
      expect(plan.open.map((e) => e.requirement.id).toList(), [
        'R-wait',
        'R-crit',
        'R-soft',
        'R-pause',
        'R-prog',
        'R-idle',
      ]);
      expect(plan.crossOpenBatches.map((b) => b.id).toList(), ['B-open']);
      expect(plan.completed.map((e) => e.requirement.id).toList(), ['R-done']);
      expect(plan.crossCompletedBatches.map((b) => b.id).toList(), ['B-merged']);
      expect(plan.completedCount, 2);
    });

    test('planned == 0 時不寫 0/0 且不畫進度條；整合驗證兩個比例分開標示', () {
      final verifyReport = TeamVerifyReport.fromJson({
        'verify': [
          {'name': '后端测试'},
          {'name': 'Flutter 相关测试'},
        ],
        'jobs': [
          {
            'id': 'j1',
            'name': '后端测试',
            'status': 'running',
            'contentHash': 'snap-0',
            'queuedAt': ago(5 * 60000),
            'startedAt': ago(2 * 60000),
            'requesters': ['s1'],
            'requests': {'s1': ago(5 * 60000)},
          },
        ],
      });
      final team = TeamSummary.fromJson({
        'id': 't1',
        'name': '验证组',
        'projectId': 'p1',
        'members': [
          {'sessionId': 's1', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'idle'},
        ],
        'batches': [
          {
            'id': 'B1',
            'title': '前后端整合',
            'status': 'integrating',
            'startedAt': ago(2 * 3600000),
            'updatedAt': ago(5 * 60000),
            'integratingAt': ago(10 * 60000),
          },
        ],
      });
      final zeroProgress = DashboardProgress(
        batches: [
          DashboardBatch(
            id: 'B1',
            title: '前后端整合',
            status: 'integrating',
            startedAt: ago(2 * 3600000),
            tasks: const TaskCounts(),
          ),
        ],
      );
      final zeroStatus = overviewStatusSummary(
        progress: zeroProgress,
        openTasks: const [],
        needs: const [],
        pendingCount: 0,
        team: team,
        verify: verifyReport,
        now: dashboardNow,
        tz: 480,
      );
      expect(zeroStatus.showProgressBar, isFalse);
      expect(zeroStatus.headlineText, 'B1 前后端整合 · 整合验证 0/2');
      expect(zeroStatus.headlineText, isNot(contains('0/0')));
    });

    test('琥珀色只用於等你批准：統籌無法接收通知與其他待處理不算 waitingApproval', () {
      final unavailableTeam = TeamSummary.fromJson({
        'id': 't1',
        'name': '开发组',
        'projectId': 'p1',
        'members': [
          {'sessionId': 's1', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'idle'},
        ],
        'watchdog': {'leaderBlockReason': 'offline', 'pendingLeaderNotices': 2},
      });
      // 只有統籌無法接收通知（leader = 1）
      final leaderUnavailable = overviewStatusSummary(
        progress: const DashboardProgress(),
        openTasks: const [],
        needs: const [],
        pendingCount: 1,
        pendingParts: (approvals: const {}, members: const {}, leader: 1),
        team: unavailableTeam,
        now: dashboardNow,
        tz: 480,
      );
      expect(leaderUnavailable.hasWaitingApproval, isFalse);

      // 統籌無法接收通知之外另有一件統籌審批（leader = 2）→ 才算等你批准
      final leaderWithApproval = overviewStatusSummary(
        progress: const DashboardProgress(),
        openTasks: const [],
        needs: const [],
        pendingCount: 2,
        pendingParts: (approvals: const {}, members: const {}, leader: 2),
        team: unavailableTeam,
        now: dashboardNow,
        tz: 480,
      );
      expect(leaderWithApproval.hasWaitingApproval, isTrue);

      // 只有差額「其他待处理」（needs 為空、pendingParts 為空但 pendingCount = 1）
      final onlyOther = overviewStatusSummary(
        progress: const DashboardProgress(),
        openTasks: const [],
        needs: const [],
        pendingCount: 1,
        pendingParts: (approvals: const {}, members: const {}, leader: 0),
        now: dashboardNow,
        tz: 480,
      );
      expect(onlyOther.hasWaitingApproval, isFalse);
    });

    test('needsTaskPrimaryReason 比較時間不依賴 64 位元位移：有時間的同級項目排在無時間的前面', () {
      const task = OpenTask(
        taskId: 'tk-time',
        code: 'T99',
        title: '双审批',
        status: 'waiting_approval',
        waitingApproval: true,
        incidents: [
          DashboardIncident(id: 'i-null', kind: 'awaitingAnswer', reason: '等待你回答'),
          DashboardIncident(id: 'i-timed', kind: 'awaitingApproval', since: 1000, reason: '等待你批准'),
        ],
      );
      final reason = needsTaskPrimaryReason(task, now: 5000);
      expect(reason.text, '等待你批准');
      expect(reason.extraCount, 1);
    });
  });
}
