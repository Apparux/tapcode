import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart' show Api, ApiError;
import 'package:tap_code/api/models.dart' show CliReconnecting, CliState, Session;
import 'package:tap_code/cli/index.dart' show StartOptions, startDefaults;
import 'package:tap_code/logic/dispatch.dart' show canUpgradeToTeam;
import 'package:tap_code/logic/limits.dart'
    show Limit, Pace, agentLimits, currentLimits, limitsOf, mergeLimits, pacesOf;
import 'package:tap_code/pages/session/status_row.dart' show OverviewInfo;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_session.dart' show teamActiveCount;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/teams.dart' show TeamController;
import 'package:tap_code/state/workspace.dart' show ServerSpace;

void main() {
  test('成员额度与会话状态列一致：原生优先，没有时才使用启用的账号池', () {
    final member = TeamMember.fromJson({'agent': 'codex', 'liveState': 'running'});
    const pool = [Limit(kind: 'cpa_pool', usedPercent: 63)];
    final native = pacesOf([
      {'agent': 'codex', 'kind': 'primary', 'usedPercent': 28, 'windowMinutes': 300},
    ]);
    for (final enabled in [false, true]) {
      for (final windows in [native, native.take(0).toList()]) {
        final extra = enabled ? pool : const <Limit>[];
        final metrics = resolveMemberMetrics(member, quota: windows, extraLimits: extra, now: 1000);
        final overview = OverviewInfo.session(agent: 'codex', windows: windows, extraLimits: extra, now: 1000);
        expect(metrics.ring.main, overview.main);
        expect(
          overview.main?.usedPercent,
          windows.isNotEmpty
              ? 28
              : enabled
              ? 63
              : null,
        );
      }
    }
  });
  final sampleTeam = TeamSummary.fromJson({
    'id': 'team-1',
    'name': '核心开发组',
    'projectId': 'p1',
    'autoWorktree': true,
    'status': 'active',
    'createdAt': 1000,
    'updatedAt': 2000,
    'lastSeq': 3,
    'stats': {'totalTasks': 3, 'doneTasks': 1, 'runningMembers': 2, 'waitingApprovals': 1, 'blockedTasks': 0},
    'members': [
      {
        'sessionId': 's-leader',
        'displayName': 'Leader',
        'role': 'leader',
        'useWorktree': false,
        'sortOrder': 0,
        'agent': 'claude',
        'status': 'running',
        'liveState': 'running',
      },
      {
        'sessionId': 's-fe',
        'displayName': '前端主力',
        'role': 'member',
        'useWorktree': true,
        'sortOrder': 1,
        'agent': 'agy',
        'status': 'running',
        'liveState': 'waiting_approval',
        'pendingApprovals': 1,
        'taskId': 't1',
        'taskCode': 'T01',
        'taskTitle': '优化长对话滚动',
      },
    ],
  });

  test('TeamSummary 解析成員與統計並產生簡明摘要', () {
    expect(sampleTeam.members, hasLength(2));
    expect(sampleTeam.members.first.isLeader, isTrue);
    expect(memberStateLabel(sampleTeam.members.first), '统筹中');
    expect(memberStateLabel(sampleTeam.members[1]), '等你批准');
    // 工作中的成員正在重新連線模型服務：照成員會話的 CLI 狀態寫第幾次；等你批准照舊。
    const retrying = CliState(state: 'busy', since: 1, reconnecting: CliReconnecting(attempt: 1, max: 5));
    expect(memberStateLabel(sampleTeam.members.first, cli: retrying), '正在重新连接（第 1/5 次）');
    expect(memberStateLabel(sampleTeam.members[1], cli: retrying), '等你批准');
    expect(teamSummaryText(sampleTeam), '1 项待批 · 2/2 活跃');
  });

  test('filterTeamEvents 依全部、待处理、结论与成员精準篩選', () {
    final events = [
      TeamEvent.fromJson({
        'seq': 1,
        'teamId': 'team-1',
        'kind': 'system',
        'payload': {'text': '已创建'},
        'createdAt': 1,
      }),
      TeamEvent.fromJson({
        'seq': 2,
        'teamId': 'team-1',
        'kind': 'user_msg',
        'sessionId': 's-fe',
        'payload': {'text': '@前端主力 检查一下', 'targetSessionId': 's-fe'},
        'createdAt': 2,
      }),
      TeamEvent.fromJson({
        'seq': 3,
        'teamId': 'team-1',
        'kind': 'approval',
        'sessionId': 's-fe',
        'payload': {'text': '请求执行命令'},
        'createdAt': 3,
      }),
    ];

    expect(filterTeamEvents(events, TeamFeedFilter.all, sampleTeam), hasLength(3));
    expect(filterTeamEvents(events, TeamFeedFilter.action, sampleTeam).map((e) => e.seq), [2, 3]);
    expect(filterTeamEvents(events, TeamFeedFilter.summary, sampleTeam).map((e) => e.seq), [2, 3]);
    expect(filterTeamEvents(events, TeamFeedFilter.member('s-fe'), sampleTeam).map((e) => e.seq), [2, 3]);
    expect(filterTeamEvents(events, TeamFeedFilter.member('s-leader'), sampleTeam), isEmpty);
  });

  test('activeMentionQuery 與 matchMentionMembers 支援 @ 補全', () {
    expect(activeMentionQuery('你好 @前端', 6), '前端');
    expect(activeMentionQuery('@', 1), '');
    expect(activeMentionQuery('test@example.com', 16), isNull);
    expect(matchMentionMembers(sampleTeam.members, '前').map((m) => m.sessionId), ['s-fe']);
    expect(matchMentionMembers(sampleTeam.members, ''), hasLength(2));
  });

  test('待启动与休眠成员标签及团队摘要正确呈现', () {
    final lazyTeam = TeamSummary.fromJson({
      'id': 'team-lazy',
      'name': '懒启动组',
      'projectId': 'p1',
      'autoWorktree': true,
      'idleSleepMinutes': 15,
      'status': 'active',
      'createdAt': 1000,
      'updatedAt': 1000,
      'stats': const <String, Object?>{},
      'members': [
        {
          'sessionId': 'pending:abc',
          'displayName': 'Leader',
          'role': 'leader',
          'useWorktree': false,
          'sortOrder': 0,
          'agent': 'claude',
          'status': 'standby',
          'liveState': 'standby',
        },
        {
          'sessionId': 'pending:def',
          'displayName': '前端',
          'role': 'member',
          'useWorktree': true,
          'sortOrder': 1,
          'agent': 'codex',
          'status': 'standby',
          'liveState': 'standby',
        },
      ],
    });
    expect(lazyTeam.idleSleepMinutes, 15);
    expect(lazyTeam.members.first.isStandby, isTrue);
    expect(lazyTeam.members.first.needsWake, isTrue);
    expect(memberStateLabel(lazyTeam.members.first), '待启动');
    expect(teamSummaryText(lazyTeam), '2 名成员 · 待启动');

    final sleepingMember = TeamMember.fromJson({
      'sessionId': 's-old',
      'displayName': '后端',
      'role': 'member',
      'useWorktree': true,
      'sortOrder': 1,
      'agent': 'codex',
      'status': 'ended',
      'liveState': 'sleeping',
    });
    expect(sleepingMember.isSleeping, isTrue);
    expect(sleepingMember.needsWake, isTrue);
    expect(memberStateLabel(sleepingMember), '休眠中');
  });

  TeamEvent event(int seq, String kind, {String? session, String? task, Map<String, dynamic> payload = const {}}) =>
      TeamEvent.fromJson({
        'seq': seq,
        'teamId': 'team-1',
        'kind': kind,
        'sessionId': ?session,
        'taskId': ?task,
        'payload': payload,
        'createdAt': seq,
      });

  test('teamSummaryNewer 照修订号比新旧，旧的后端照序号、更新时间与内容比', () {
    TeamSummary summary({int revision = 0, int lastSeq = 3, int updatedAt = 2000, String liveState = 'running'}) =>
        TeamSummary.fromJson({
          'id': 'team-1',
          'name': '核心开发组',
          'projectId': 'p1',
          'status': 'active',
          'createdAt': 1000,
          'updatedAt': updatedAt,
          'lastSeq': lastSeq,
          'revision': revision,
          'members': [
            {'sessionId': 's1', 'displayName': 'Leader', 'role': 'leader', 'liveState': liveState},
          ],
        });

    expect(summary(revision: 9).revision, 9);
    expect(teamSummaryNewer(summary(), null), isTrue);
    // 都帶修訂號：照它比較，相同的不算新（不必寫回），晚到的舊摘要不算新。
    expect(teamSummaryNewer(summary(revision: 10), summary(revision: 9)), isTrue);
    expect(teamSummaryNewer(summary(revision: 9, lastSeq: 8), summary(revision: 10)), isFalse);
    expect(teamSummaryNewer(summary(revision: 10, liveState: 'idle'), summary(revision: 10)), isFalse);
    // 舊的後端：序號、更新時間較大的算新；兩者相同時內容不同（成員狀態變動）算新，完全相同的不算。
    expect(teamSummaryNewer(summary(lastSeq: 4), summary()), isTrue);
    expect(teamSummaryNewer(summary(lastSeq: 2), summary()), isFalse);
    expect(teamSummaryNewer(summary(updatedAt: 1500), summary()), isFalse);
    expect(teamSummaryNewer(summary(liveState: 'idle'), summary()), isTrue);
    expect(teamSummaryNewer(summary(), summary()), isFalse);
    // 內容相同的新物件相等（推送每次都是新的物件，未變動時不重建）。
    expect(summary(), summary());
    expect(summary().hashCode, summary().hashCode);
    expect(summary(liveState: 'idle') == summary(), isFalse);
  });

  test('审批的结果事件把原本的卡片标为已处理，增量合并照序号去重', () {
    final card = event(
      5,
      'approval',
      session: 's-fe',
      payload: {'approvalId': 'ap-1', 'tool': 'Bash', 'resolved': false},
    );
    final other = event(6, 'approval', session: 's-fe', payload: {'approvalId': 'ap-2', 'resolved': false});
    final resolution = event(
      8,
      'system',
      session: 's-fe',
      payload: {
        'text': '已拒绝权限请求并附上说明，成员将按说明继续处理',
        'approvalId': 'ap-1',
        'decision': 'deny',
        'decisionMessage': '先只跑单测',
      },
    );
    expect(resolution.resolvesApproval, isTrue);
    expect(card.resolvesApproval, isFalse);

    final merged = mergeTeamEvents([card, other], [event(7, 'member_update'), resolution]);
    expect(merged.map((e) => e.seq), [5, 6, 7, 8]);
    expect(merged[0].approvalResolved, isTrue);
    expect(merged[0].approvalDecision, 'deny');
    expect(merged[0].approvalDecisionMessage, '先只跑单测');
    expect(merged[1].approvalResolved, isFalse);

    // 同一筆再次讀到只留一份；手上已標成已處理（這台剛按下）而讀到的尚未標記時，保留手上的。
    final local = merged[1].withPayload({...merged[1].payload, 'resolved': true, 'decision': 'allow'});
    final again = mergeTeamEvents([merged[0], local, merged[2], merged[3]], [other, event(9, 'system')]);
    expect(again.map((e) => e.seq), [5, 6, 7, 8, 9]);
    expect(again[1].approvalDecision, 'allow');
    // 往前翻：更早的一頁併在前面，後面的結果也能套用。
    final older = mergeTeamEvents([resolution], [card]);
    expect(older.map((e) => e.seq), [5, 8]);
    expect(older.first.approvalResolved, isTrue);
  });

  test('任务的按钮只放在它最后一张卡片上，卡头写任务自己的状态', () {
    final events = [
      event(1, 'user_msg'),
      event(2, 'member_update', session: 's-fe', task: 't1'),
      event(3, 'approval', session: 's-fe', task: 't1', payload: {'approvalId': 'ap'}),
      event(4, 'member_update', session: 's-fe', task: 't2'),
      event(5, 'system', session: 's-fe', task: 't2', payload: {'text': '已重新启动任务'}),
      event(6, 'recovery', session: 's-be', task: 't3'),
    ];
    // 審批卡、系統提示不放任務的按鈕，不算在內。
    expect(latestTaskCards(events), {'t1': 2, 't2': 4, 't3': 6});
    expect(taskStatusLabel('running'), '进行中');
    expect(taskStatusLabel('waiting_approval'), '等你批准');
    expect(taskStatusLabel('blocked'), '已暂停');
    expect(taskStatusLabel('done'), '已完成');
    expect(taskStatusLabel('pending'), '待开始');
  });

  test('TeamDetail 解析分页信息', () {
    final detail = TeamDetail.fromJson({
      'id': 'team-1',
      'name': '核心开发组',
      'projectId': 'p1',
      'events': [
        {
          'seq': 31,
          'kind': 'system',
          'payload': {'text': '第 31 条'},
        },
      ],
      'hasOlder': true,
      'hasMore': false,
    });
    expect(detail.hasOlder, isTrue);
    expect(detail.hasMore, isFalse);
    expect(TeamDetail.fromJson({'id': 'x'}).hasOlder, isFalse);
    expect(teamEventPage, 200);
  });

  test('审批卡带上提问、在终端里选与 detail 的写法', () {
    final event = TeamEvent.fromJson({
      'seq': 9,
      'kind': 'approval',
      'sessionId': 's1',
      'payload': {
        'approvalId': 'ap_9',
        'tool': 'AskUserQuestion',
        'summary': '选哪个方案',
        'detailKind': 'markdown',
        'drive': true,
        'questions': [
          {
            'question': '选哪个方案',
            'header': '方案',
            'multiSelect': false,
            'options': [
              {'label': 'A', 'description': '先改后端'},
              {'label': 'B'},
            ],
          },
        ],
      },
    });
    expect(event.approvalDrive, isTrue);
    expect(event.approvalDetailKind, 'markdown');
    expect(event.approvalQuestions.single.options.map((option) => option.label), ['A', 'B']);
    final approval = event.approval!;
    expect(approval.id, 'ap_9');
    expect(approval.drive, isTrue);
    expect(approval.questions.single.question, '选哪个方案');
    // 舊的事件沒有這幾項：不是提問、不在終端裡選。
    final old = TeamEvent.fromJson({
      'seq': 1,
      'kind': 'approval',
      'payload': {'approvalId': 'ap_1', 'tool': 'Bash', 'summary': 'ls'},
    });
    expect(old.approvalQuestions, isEmpty);
    expect(old.approval!.drive, isFalse);
    expect(
      TeamEvent.fromJson({
        'seq': 2,
        'kind': 'system',
        'payload': {'approvalId': 'ap_1'},
      }).approval,
      isNull,
    );
  });

  test('转派可以选的成员：统筹与现在的负责人以外的成员', () {
    final team = TeamSummary.fromJson({
      'id': 't',
      'members': [
        {'sessionId': 'lead', 'displayName': '统筹', 'role': 'leader', 'liveState': 'idle'},
        {'sessionId': 'a', 'displayName': '前端', 'liveState': 'blocked'},
        {'sessionId': 'b', 'displayName': '后端', 'liveState': 'waiting_approval'},
        {'sessionId': 'pending:c', 'displayName': '审查', 'liveState': 'standby'},
      ],
    });
    const task = TeamTask(
      id: 'x',
      teamId: 't',
      code: 'T01',
      title: '登录',
      status: 'blocked',
      createdAt: 0,
      updatedAt: 0,
      assigneeSessionId: 'a',
    );
    expect(reassignTargets(team, task).map((member) => member.sessionId), ['b', 'pending:c']);
    expect(reassignTargets(team, null).map((member) => member.sessionId), ['a', 'b', 'pending:c']);
  });

  test('操作失败的原因：后端的错误照它的话，其他的不印出例外原文', () {
    expect(teamFailure(const ApiError('成员不在团队中', 404), '转派'), '成员不在团队中');
    expect(teamFailure(const ApiError.unreachable(), '发送'), '无法连接执行内核');
    expect(teamFailure(StateError('Bad state: boom'), '发送'), '发送失败，请稍后重试');
    expect(teamFailure(const ApiError('', 500), '保存'), '保存失败，请稍后重试');
  });

  test('统一写「统筹」：模板的第一位、空闲时的摘要', () {
    for (final template in teamTemplates) {
      expect(template.members.first.displayName, '统筹');
      expect(template.members.first.role, 'leader');
    }
    final idle = TeamSummary.fromJson({
      'id': 't',
      'members': [
        {'sessionId': 'a', 'displayName': '前端', 'liveState': 'idle'},
      ],
    });
    expect(teamSummaryText(idle), '1 名成员 · 待命');
  });

  test('成员结论卡的修改文件数：照分支或这一轮写，没有或是 0 时不写', () {
    TeamEvent update(Map<String, dynamic> payload) =>
        TeamEvent.fromJson({'seq': 1, 'teamId': 't', 'kind': 'member_update', 'payload': payload, 'createdAt': 1});
    expect(teamFilesLabel(update({'filesChanged': 3, 'filesScope': 'branch'})), '分支共改动 3 个文件');
    expect(teamFilesLabel(update({'filesChanged': 1, 'filesScope': 'turn'})), '本轮改动 1 个文件');
    expect(teamFilesLabel(update({'filesChanged': 2})), '本轮改动 2 个文件');
    expect(teamFilesLabel(update({'filesChanged': 0, 'filesScope': 'turn'})), isNull);
    expect(teamFilesLabel(update({'text': '旧的后端'})), isNull);
  });

  // ---------------------------------------------------------------------------------------------------------------
  // 歸檔與合併的安全

  test('转派之后「停止」只放在新负责人的卡片上', () {
    TeamTask task(String assignee) => TeamTask.fromJson({
      'id': 't1',
      'teamId': 'team-1',
      'code': 'T01',
      'title': '改首页',
      'assigneeSessionId': assignee,
      'status': 'running',
      'createdAt': 1,
      'updatedAt': 1,
    });
    final events = [
      event(1, 'member_update', session: 's-fe', task: 't1'),
      // 轉派寫的是系統提示（記在新負責人名下），不算卡片。
      event(2, 'system', session: 's-be', task: 't1', payload: {'text': '已将任务 T01 转派给「后端」'}),
    ];
    // 沒給任務（舊的寫法）：照舊是最後一張卡片。
    expect(latestTaskCards(events), {'t1': 1});
    // 還是原負責人：照舊。
    expect(latestTaskCards(events, {'t1': task('s-fe')}), {'t1': 1});
    // 轉派給「后端」：原負責人的卡片不再放按鈕；新負責人有了卡片才放在那一張上。
    expect(latestTaskCards(events, {'t1': task('s-be')}), isEmpty);
    final later = [...events, event(3, 'member_update', session: 's-be', task: 't1')];
    expect(latestTaskCards(later, {'t1': task('s-be')}), {'t1': 3});
  });

  test('团队统计带上未合并分支数，分支改动标出未提交的改动与正在工作的成员', () {
    final stats = TeamStats.fromJson({'totalTasks': 1, 'unmergedBranches': 2});
    expect(stats.unmergedBranches, 2);
    expect(stats == TeamStats.fromJson({'totalTasks': 1, 'unmergedBranches': 1}), isFalse);
    TeamBranchChange branch(Map<String, dynamic> json) =>
        TeamBranchChange.fromJson({'sessionId': 's', 'displayName': '前端', 'branch': 'tap/x', 'base': 'main', ...json});
    final dirty = branch({'merged': true, 'dirtyCount': 2, 'working': true});
    expect(dirty.working, isTrue);
    // 已合併、還有沒提交的改動：仍算還有東西沒進 base（選了「先提交」才合併得進去）。
    expect(dirty.hasPendingWork, isTrue);
    expect(branch({'merged': true}).hasPendingWork, isFalse);
    expect(branch({'ahead': 1}).hasPendingWork, isTrue);
  });

  test('合并的提示：没合并的原因、留在 worktree 里的改动，worktree 保留到归档时清理', () {
    BranchMergeOutcome outcome(Map<String, dynamic> json) =>
        BranchMergeOutcome.fromJson({'sessionId': 's', 'branch': 'tap/x', ...json});
    expect(mergeResultText(const []).title, '当前没有可合并的分支改动');
    final text = mergeResultText([
      outcome({'displayName': '前端', 'ok': true, 'commits': 1, 'uncommitted': 2}),
      outcome({'displayName': '后端', 'ok': true, 'commits': 1, 'autoCommitted': true}),
      outcome({'displayName': '测试', 'ok': false, 'skipped': true, 'error': '「测试」正在工作或等待处理，未自动提交，已跳过'}),
    ]);
    expect(text.title, '已合并 2 个分支，1 个未合并');
    expect(
      text.note,
      '「测试」：「测试」正在工作或等待处理，未自动提交，已跳过\n'
      '「前端」另有 2 个未提交的改动未合并\n'
      'worktree 已保留，归档团队时可清理已合并的 worktree',
    );
    final skipped = BranchMergeOutcome.fromJson({'ok': false, 'skipped': true, 'autoCommitted': false});
    expect(skipped.skipped && !skipped.autoCommitted && skipped.uncommitted == null, isTrue);
    expect(
      mergeResultText([
        outcome({'displayName': '前端', 'ok': false, 'error': '有冲突'}),
      ]).title,
      '1 个分支未合并',
    );
  });

  test('「结束全部会话并归档」的确认照实写出结束哪些会话、删除哪些分支；归档后写出没清理的原因', () {
    final summary = TeamSummary.fromJson({
      'id': 't',
      'name': '组',
      'projectId': 'p',
      'members': [
        {'sessionId': 'pending:a', 'displayName': '统筹', 'liveState': 'standby', 'status': 'standby'},
        {'sessionId': 'b', 'displayName': '前端', 'status': 'running', 'liveState': 'running'},
        {'sessionId': 'c', 'displayName': '后端', 'status': 'exited', 'liveState': 'ended'},
        {'sessionId': 'd', 'displayName': '测试', 'status': 'running', 'liveState': 'idle'},
      ],
    });
    final changes = TeamChangesReport.fromJson({
      'teamId': 't',
      'branches': [
        {'sessionId': 'b', 'displayName': '前端', 'branch': 'tap/fe', 'merged': true},
        {'sessionId': 'c', 'displayName': '后端', 'branch': 'tap/be', 'merged': true, 'dirtyCount': 1},
        {'sessionId': 'd', 'displayName': '测试', 'branch': 'tap/qa', 'ahead': 2},
      ],
    });
    expect(
      archiveConfirmText(summary, changes, cleanup: true),
      '将结束 2 名成员的会话：前端、测试。\n'
      '将删除已合并的 worktree 及其分支：tap/fe（前端）。\n'
      '尚未合并或有未提交改动的分支会保留。\n'
      '团队归档后不再显示，成员会话保留在侧栏中，可随时恢复。',
    );
    expect(archiveConfirmText(summary, null, cleanup: true), contains('正在读取分支状态…'));
    expect(archiveConfirmText(summary, null, cleanup: true, changesError: '无法连接'), contains('未能读取分支状态：无法连接'));
    expect(archiveConfirmText(summary, changes, cleanup: false), isNot(contains('tap/fe')));

    final report = TeamArchiveReport.fromJson({
      'terminated': ['前端', '测试'],
      'stillRunning': <String>[],
      'cleaned': [
        {'displayName': '前端', 'branch': 'tap/fe'},
      ],
      'skipped': [
        {'displayName': '后端', 'branch': 'tap/be', 'reason': 'dirty'},
        {'displayName': '测试', 'branch': 'tap/qa', 'reason': 'unmerged'},
      ],
    });
    final text = archiveResultText(report);
    expect(text.title, '已归档团队，已结束 2 个会话，已清理 1 个已合并的 worktree');
    expect(text.note, '「后端」、「测试」的分支尚未合并或有未提交的改动，已保留');
    expect(archiveResultText(const TeamArchiveReport()).title, '已归档团队');
    expect(archiveResultText(null).note, isNull);
  });

  test('「升级为团队协作…」只给派出过子会话的会话（恢复过的也算），顺便问与终端不算', () {
    Session session(String id, {String agent = 'claude', String? origin, String? replaces, bool aside = false}) =>
        Session.fromJson({
          'id': id,
          'projectId': 'p',
          'title': id,
          'agent': agent,
          'createdAt': 1,
          'status': 'running',
          'origin': ?origin,
          'replaces': ?replaces,
          'aside': aside,
        });
    final lead = session('lead');
    final lone = session('lone');
    final asked = session('asked');
    final shell = session('shell', agent: 'shell');
    final sessions = [
      lead,
      lone,
      asked,
      shell,
      session('child', origin: 'lead'),
      session('aside', origin: 'asked', aside: true),
      session('shell-child', origin: 'shell'),
    ];
    expect(canUpgradeToTeam(sessions, lead), isTrue);
    expect(canUpgradeToTeam(sessions, lone), isFalse);
    // 只派出過「顺便问」：不算。
    expect(canUpgradeToTeam(sessions, asked), isFalse);
    expect(canUpgradeToTeam(sessions, shell), isFalse);
    // 派出子會話之後原會話恢復成新的執行：新的那一個算。
    final resumed = session('lead-2', replaces: 'lead');
    final later = [...sessions, resumed];
    expect(canUpgradeToTeam(later, resumed), isTrue);
  });

  test('成员完成后通知统筹：默认打开，旧的后端没有也当作打开；通知记录不算「待处理」', () {
    expect(sampleTeam.notifyLeader, isTrue);
    final quiet = TeamSummary.fromJson({
      'id': 'team-1',
      'name': '核心开发组',
      'projectId': 'p1',
      'status': 'active',
      'notifyLeader': false,
    });
    expect(quiet.notifyLeader, isFalse);
    expect(quiet.withServer('hk').notifyLeader, isFalse);
    expect(
      quiet == TeamSummary.fromJson({'id': 'team-1', 'name': '核心开发组', 'projectId': 'p1', 'status': 'active'}),
      isFalse,
    );

    // 統籌正在等你批准時，寫在它名下的通知記錄也不算「待处理」：只是記錄，不用你處理。
    final waitingLeader = TeamSummary.fromJson({
      'id': 'team-1',
      'name': '核心开发组',
      'projectId': 'p1',
      'status': 'active',
      'members': [
        {'sessionId': 's-leader', 'displayName': '统筹', 'role': 'leader', 'liveState': 'waiting_approval'},
        {'sessionId': 's-fe', 'displayName': '前端', 'role': 'member', 'liveState': 'idle'},
      ],
    });
    TeamEvent event(int seq, String kind, Map<String, dynamic> payload, {String? sessionId}) => TeamEvent.fromJson({
      'seq': seq,
      'teamId': 'team-1',
      'kind': kind,
      'sessionId': ?sessionId,
      'payload': payload,
      'createdAt': seq,
    });
    final events = [
      event(1, 'member_update', {'text': '已完成'}, sessionId: 's-fe'),
      event(2, 'system', {'text': '已通知统筹：「前端」完成了 T01 的一轮工作', 'notice': true}, sessionId: 's-leader'),
      event(3, 'system', {'text': '已连续 10 次自动通知统筹，期间未收到你的操作，已暂停自动通知', 'notice': true}),
      event(4, 'system', {'text': '统筹正在处理'}, sessionId: 's-leader'),
    ];
    expect(events.map((e) => e.isLeaderNotice), [false, true, true, false]);
    expect(filterTeamEvents(events, TeamFeedFilter.action, waitingLeader).map((e) => e.seq), [4]);
    // 全部动态與統籌的篩選照樣看得到。
    expect(filterTeamEvents(events, TeamFeedFilter.all, waitingLeader), hasLength(4));
    expect(filterTeamEvents(events, TeamFeedFilter.member('s-leader'), waitingLeader).map((e) => e.seq), [2, 4]);
  });

  test('parseTeamMention 与 resolveTeamTarget 对齐后端规则：最长名称优先、检查边界、默认统筹', () {
    final team = TeamSummary.fromJson({
      'id': 't',
      'members': [
        {'sessionId': 's-lead', 'displayName': '架构统筹', 'role': 'leader', 'agent': 'claude'},
        {'sessionId': 's-fe-short', 'displayName': '前端', 'role': 'member', 'agent': 'claude'},
        {'sessionId': 's-fe-long', 'displayName': '前端主力', 'role': 'member', 'agent': 'codex'},
      ],
    });
    // 名稱較長的優先，避免前綴搶先命中。
    expect(parseTeamMention('@前端主力 请补充测试', team.members)?.sessionId, 's-fe-long');
    // 支援中英文逗號、冒號、空白與字串結尾作為邊界。
    expect(parseTeamMention('请 @前端，看下样式', team.members)?.sessionId, 's-fe-short');
    expect(parseTeamMention('请 @前端: 看下样式', team.members)?.sessionId, 's-fe-short');
    expect(parseTeamMention('请 @前端：看下样式', team.members)?.sessionId, 's-fe-short');
    expect(parseTeamMention('只叫 @前端', team.members)?.sessionId, 's-fe-short');
    // 後方緊接一般字元不算合法邊界。
    expect(parseTeamMention('@前端工程师 看看', team.members), isNull);
    expect(parseTeamMention('发给统筹拆解', team.members), isNull);

    // 未 @ 任何成員時預設交給統籌；@ 了某位成員時收件人與 CLI 照那位成員。
    final toLeader = resolveTeamTarget('先拆任务', team.members);
    expect(toLeader.mentioned, isFalse);
    expect(toLeader.target?.sessionId, 's-lead');
    expect(toLeader.target?.agent, 'claude');
    expect(teamComposerPlaceholder(toLeader.target, mentioned: toLeader.mentioned), '发给统筹…');
    expect(teamTargetBadgeText(toLeader.target!, mentioned: toLeader.mentioned), '发给统筹');

    final toMember = resolveTeamTarget('@前端主力 请看下', team.members);
    expect(toMember.mentioned, isTrue);
    expect(toMember.target?.sessionId, 's-fe-long');
    expect(toMember.target?.agent, 'codex');
    expect(teamComposerPlaceholder(toMember.target, mentioned: toMember.mentioned), '发给 前端主力…');
    expect(teamTargetBadgeText(toMember.target!, mentioned: toMember.mentioned), '发给 前端主力');
  });

  test('TeamEvent.taskPrompt 读取 payload 中的任务要求', () {
    final withPrompt = event(1, 'dispatch', payload: {'text': '已分派', 'prompt': '## 目标\n- 补测试'});
    final withoutPrompt = event(2, 'dispatch', payload: {'text': '已分派'});
    expect(withPrompt.taskPrompt, '## 目标\n- 补测试');
    expect(withoutPrompt.taskPrompt, isNull);
  });

  test('TeamMember.fromJson 兼容旧摘要并解析 args、profile 与 cliStatus', () {
    // 沒有新欄位的舊摘要。
    final legacy = TeamMember.fromJson({
      'sessionId': 's1',
      'displayName': '统筹',
      'role': 'leader',
      'agent': 'claude',
      'liveState': 'idle',
    });
    expect(legacy.args, isEmpty);
    expect(legacy.profile, isNull);
    expect(legacy.cliStatus, isNull);

    // 帶完整 T01 約定欄位的新摘要。
    final full = TeamMember.fromJson({
      'sessionId': 's2',
      'displayName': '后端',
      'role': 'member',
      'agent': 'codex',
      'liveState': 'running',
      'args': ['-m', 'gpt-5.4', '-c', 'model_reasoning_effort="high"'],
      'profile': 'work',
      'cliStatus': {
        'model': 'gpt-5.4',
        'modelName': 'GPT-5.4',
        'effort': 'high',
        'permissionMode': 'auto-review',
        'contextTokens': 168000,
        'contextWindow': 200000,
        'limits': [
          {'kind': 'five_hour', 'usedPercent': 84, 'resetsAt': 1700007200, 'windowMinutes': 300},
        ],
      },
    });
    expect(full.args, ['-m', 'gpt-5.4', '-c', 'model_reasoning_effort="high"']);
    expect(full.profile, 'work');
    expect(full.cliStatus?.model, 'gpt-5.4');
    expect(full.cliStatus?.contextTokens, 168000);
    expect(full.cliStatus?.contextWindow, 200000);
    expect(full.cliStatus?.limits?.single.usedPercent, 84);

    // cliStatus 變化時 TeamMember 應視為不同物件以觸發更新。
    final changed = TeamMember.fromJson({
      'sessionId': 's2',
      'displayName': '后端',
      'role': 'member',
      'agent': 'codex',
      'liveState': 'running',
      'args': ['-m', 'gpt-5.4', '-c', 'model_reasoning_effort="high"'],
      'profile': 'work',
      'cliStatus': {'model': 'gpt-5.4', 'contextTokens': 180000, 'contextWindow': 200000},
    });
    expect(full == changed, isFalse);
  });

  test('TeamDraftMember 转换启动参数与 profile，切换 CLI 时回到默认', () {
    const draft = TeamDraftMember(
      displayName: '统筹',
      agent: 'claude',
      role: 'leader',
      useWorktree: false,
      start: StartOptions(mode: 'plan', model: 'opus', effort: 'high', speed: 'fast'),
      profile: 'relay-cn',
    );
    expect(draft.toJson(), {
      'displayName': '统筹',
      'agent': 'claude',
      'role': 'leader',
      'useWorktree': false,
      'args': ['--permission-mode', 'plan', '--model', 'opus', '--effort', 'high', '--fast-mode', 'on'],
      'profile': 'relay-cn',
    });

    // 換 CLI 時審批模式、模型、強度、速度與配置回到預設。
    final switched = draft.copyWith(agent: 'codex');
    expect(switched.agent, 'codex');
    expect(switched.start, startDefaults);
    expect(switched.profile, isNull);
    expect(switched.toJson().containsKey('args'), isFalse);
    expect(switched.toJson().containsKey('profile'), isFalse);
  });

  test('CLI 回报了模型时，成员卡的模型与强度以它为准，不拿启动参数的强度补', () {
    // agy 拒绝了「含强度的标签 --effort high」，实际跑的是共用设置的 Carbon。
    final member = TeamMember.fromJson({
      'sessionId': 's_fe',
      'displayName': '前端主力',
      'agent': 'agy',
      'liveState': 'running',
      'args': ['--model', 'Gemini 4 Neon (High)', '--effort', 'high'],
      'cliStatus': {'model': 'gemini-4-carbon-high', 'modelName': 'Gemini 4 Carbon (High)'},
    });
    final metrics = resolveMemberMetrics(member, now: 1700000000000);
    expect(metrics.model, contains('Carbon'));
    expect(metrics.model, isNot(contains('Neon')));
    expect(metrics.effort, isNull);
    // 尚未回报时照启动参数写。
    final standby = TeamMember.fromJson({
      'sessionId': 'pending:fe',
      'displayName': '前端主力',
      'agent': 'agy',
      'liveState': 'standby',
      'args': ['--model', 'Gemini 4 Neon (High)', '--effort', 'high'],
    });
    final pending = resolveMemberMetrics(standby, now: 1700000000000);
    expect(pending.model, contains('Neon'));
    expect(pending.effort, isNotNull);
  });

  test('parseMemberLaunchArgs 与 resolveMemberMetrics 处理已启动、待启动与额度回落', () {
    const now = 1700000000000;
    final resets = (now ~/ 1000) + 5400;

    // 1. 解析啟動參數（Claude 與 Codex）。
    final claudeLaunch = parseMemberLaunchArgs('claude', [
      '--permission-mode',
      'acceptEdits',
      '--model',
      'opus',
      '--effort',
      'xhigh',
      '--fast-mode',
      'on',
    ]);
    expect(claudeLaunch.model, 'opus');
    expect(claudeLaunch.effort, 'xhigh');
    expect(claudeLaunch.mode, 'acceptEdits');
    expect(claudeLaunch.fast, isTrue);

    final codexLaunch = parseMemberLaunchArgs('codex', [
      '--sandbox',
      'read-only',
      '--ask-for-approval',
      'on-request',
      '-m',
      'gpt-5.4',
      '-c',
      'model_reasoning_effort="high"',
    ]);
    expect(codexLaunch.model, 'gpt-5.4');
    expect(codexLaunch.effort, 'high');
    expect(codexLaunch.mode, 'read-only');

    // 2. 尚未啟動的成員：不畫上下文圈，只顯示選的模型。
    final standby = TeamMember.fromJson({
      'sessionId': 'pending:qa',
      'displayName': '审查员',
      'agent': 'claude',
      'liveState': 'standby',
      'args': ['--model', 'opus', '--effort', 'high', '--permission-mode', 'plan'],
      'cliStatus': {'contextTokens': 50000, 'contextWindow': 200000},
    });
    final standbyMetrics = resolveMemberMetrics(standby, now: now);
    expect(standbyMetrics.standby, isTrue);
    expect(standbyMetrics.context, isNull);
    expect(standbyMetrics.model, 'Opus');
    expect(standbyMetrics.effort, 'High');
    expect(standbyMetrics.mode, 'Plan mode');
    expect(standbyMetrics.hasInlineBadge, isTrue);

    // 3. 已啟動成員：優先用 space.quota 依 agent 篩，沒有時用 cliStatus.limits，八成以上標記提醒。
    final running = TeamMember.fromJson({
      'sessionId': 's_be',
      'displayName': '后端',
      'agent': 'codex',
      'liveState': 'running',
      'cliStatus': {
        'model': 'gpt-5.4',
        'effort': 'high',
        'permissionMode': 'auto-review',
        'contextTokens': 170000,
        'contextWindow': 200000,
        'limits': [
          {'kind': 'five_hour', 'usedPercent': 40, 'resetsAt': resets, 'windowMinutes': 300},
        ],
      },
    });
    final fromStatusOnly = resolveMemberMetrics(running, now: now);
    expect(fromStatusOnly.context?.percent, 85);
    expect(fromStatusOnly.contextHigh, isTrue);
    expect(fromStatusOnly.limits.single.usedPercent, 40);
    expect(fromStatusOnly.quotaHigh, isFalse);

    // 加上帳號額度（claude 與 codex 並存），只篩 codex 且取較新數值。
    final withAccountQuota = resolveMemberMetrics(
      running,
      quota: pacesOf([
        {
          'agent': 'claude',
          'kind': 'five_hour',
          'usedPercent': 12,
          'resetsAt': resets,
          'windowMinutes': 300,
          'at': now,
        },
        {'agent': 'codex', 'kind': 'five_hour', 'usedPercent': 86, 'resetsAt': resets, 'windowMinutes': 300, 'at': now},
        {
          'agent': 'codex',
          'kind': 'seven_day',
          'usedPercent': 52,
          'resetsAt': resets + 86400,
          'windowMinutes': 10080,
          'at': now,
        },
      ]),
      now: now,
    );
    expect(withAccountQuota.limits.map((l) => l.kind).toList(), ['five_hour', 'seven_day']);
    expect(withAccountQuota.ring.short?.usedPercent, 86);
    expect(withAccountQuota.ring.week?.usedPercent, 52);
    expect(withAccountQuota.quotaHigh, isTrue);
  });

  test('同一個會話的額度：狀態列、小框與成員資料都照執行內核的數字', () {
    const now = 1700000000000;
    const resets = now ~/ 1000 + 7200;
    // 會話剛重畫過（時間較新），帶的是重置前的 100%。
    final line = <String, dynamic>{
      'at': now - 1000,
      'rate_limits': {
        'five_hour': {'used_percentage': 100, 'resets_at': resets},
      },
    };
    final windows = [
      const Pace(agent: 'claude', kind: 'five_hour', usedPercent: 3, resetsAt: resets, lasts: true, at: now - 60000),
    ];
    final info = OverviewInfo.session(agent: 'claude', windows: windows, line: line, now: now);
    expect(info.main?.usedPercent, 3);
    final panel = currentLimits(mergeLimits(limitsOf(line), agentLimits(windows, 'claude')), now);
    expect(panel.single.usedPercent, 3);
    final member = TeamMember.fromJson({
      'sessionId': 's1',
      'displayName': '成员甲',
      'agent': 'claude',
      'status': 'running',
      'cliStatus': {
        'limits': [
          {'kind': 'five_hour', 'usedPercent': 100, 'resetsAt': resets},
        ],
      },
    });
    expect(resolveMemberMetrics(member, quota: windows, now: now).ring.short?.usedPercent, 3);
  });

  test('统筹不参与自动休眠：即使旧摘要带 sleeping 也不显示为休眠中，其余成员照旧', () {
    final leader = TeamMember.fromJson({
      'sessionId': 's_lead',
      'displayName': '统筹',
      'role': 'leader',
      'agent': 'claude',
      'liveState': 'sleeping',
    });
    final member = TeamMember.fromJson({
      'sessionId': 's_be',
      'displayName': '后端',
      'role': 'member',
      'agent': 'codex',
      'liveState': 'sleeping',
    });
    expect(leader.isSleeping, isFalse);
    expect(leader.needsWake, isFalse);
    expect(memberStateLabel(leader), '待命');
    expect(member.isSleeping, isTrue);
    expect(member.needsWake, isTrue);
    expect(memberStateLabel(member), '休眠中');
  });

  test('TeamMember.fromJson 兼容旧摘要并解析 progress，变化时触发相等性更新', () {
    final legacy = TeamMember.fromJson({
      'sessionId': 's1',
      'displayName': '后端',
      'agent': 'codex',
      'liveState': 'running',
    });
    expect(legacy.progress, isNull);
    expect(legacy.isWorking, isTrue);

    final withProgress = TeamMember.fromJson({
      'sessionId': 's1',
      'displayName': '后端',
      'agent': 'codex',
      'liveState': 'running',
      'progress': {'text': '## 正在排查死锁\n- 检查 `teams.rs`', 'at': 1700000000000},
    });
    expect(withProgress.progress?.text, '## 正在排查死锁\n- 检查 `teams.rs`');
    expect(withProgress.progress?.at, 1700000000000);
    expect(withProgress == legacy, isFalse);

    final updated = TeamMember.fromJson({
      'sessionId': 's1',
      'displayName': '后端',
      'agent': 'codex',
      'liveState': 'running',
      'progress': {'text': '已定位根因，准备补单测', 'at': 1700000060000},
    });
    expect(withProgress == updated, isFalse);
  });

  test('progressPreviewLine、stripMarkdownInline 与 progressRelativeTime 正确提取进度摘要与时间', () {
    // 跳過前導空行、水平線與程式碼圍欄，並去掉常見 Markdown 標記且保留識別碼底線。
    expect(
      progressPreviewLine('\n---\n```dart\nfinal team_member_progress = true;\n```'),
      'final team_member_progress = true;',
    );
    expect(
      progressPreviewLine('## **正在验证** `team_member_progress` 与 [接口文档](https://example.com)\n第二行内容'),
      '正在验证 team_member_progress 与 接口文档',
    );
    expect(stripMarkdownInline('> - [x] ~~旧方案~~ *已切换* ![图示](a.png) \\*注意\\*'), '旧方案 已切换 图示 *注意*');
    expect(progressPreviewLine('| 模块 | 状态 |\n| --- | --- |\n| 后端 | 通过 |'), '模块 状态');
    expect(progressPreviewLine('   \n```\n```  '), '');

    // 相對時間
    const now = 1700000000000;
    expect(progressRelativeTime(0, now), '');
    expect(progressRelativeTime(now - 20 * 1000, now), '刚刚');
    expect(progressRelativeTime(now - 60 * 1000, now), '1 分钟前');
    expect(progressRelativeTime(now - 12 * 60 * 1000, now), '12 分钟前');
    expect(progressRelativeTime(now - 3 * 3600 * 1000, now), '3 小时前');
    expect(progressRelativeTime(now - 2 * 86400 * 1000, now), '2 天前');
    final tenDaysAgo = DateTime.fromMillisecondsSinceEpoch(now - 10 * 86400 * 1000);
    expect(progressRelativeTime(tenDaysAgo.millisecondsSinceEpoch, now), '${tenDaysAgo.month}-${tenDaysAgo.day}');
  });

  test('visibleMemberProgress 仅在 running 与 waiting_approval 显示，空闲与休眠不显示', () {
    const now = 1700000120000;
    TeamMember make(String liveState, {String? text}) => TeamMember.fromJson({
      'sessionId': 's1',
      'displayName': '后端',
      'agent': 'codex',
      'liveState': liveState,
      if (text != null) 'progress': {'text': text, 'at': now - 60000},
    });

    final running = visibleMemberProgress(make('running', text: '### 正在运行回归测试\n详情见下文'), now: now);
    expect(running?.summary, '正在运行回归测试');
    expect(running?.fullText, '### 正在运行回归测试\n详情见下文');
    expect(running?.timeText, '1 分钟前');

    final waiting = visibleMemberProgress(make('waiting_approval', text: '准备执行 `cargo test`，等待确认'), now: now);
    expect(waiting?.summary, '准备执行 cargo test，等待确认');
    expect(waiting?.timeText, '1 分钟前');

    for (final state in ['idle', 'sleeping', 'standby', 'done', 'blocked', 'ended']) {
      expect(visibleMemberProgress(make(state, text: '上一轮的进度'), now: now), isNull);
    }
    expect(visibleMemberProgress(make('running', text: '   \n  '), now: now), isNull);
    expect(visibleMemberProgress(make('running'), now: now), isNull);
  });

  // ── 任務可以「不再处理」，待处理只列現在要處理的 ──

  TeamTask task(String id, String status, {String code = 'T01'}) => TeamTask.fromJson({
    'id': id,
    'teamId': 'team-1',
    'code': code,
    'title': '任务 $code',
    'status': status,
    'assigneeSessionId': 's-be',
  });

  TeamEvent card(int seq, String kind, {String? taskId, String? sessionId, Map<String, dynamic>? payload}) =>
      TeamEvent.fromJson({
        'seq': seq,
        'teamId': 'team-1',
        'kind': kind,
        'sessionId': ?sessionId,
        'taskId': ?taskId,
        'payload': payload ?? {'text': kind},
        'createdAt': seq,
      });

  test('teamActionCards：审批未决定的；每个任务只算最后一张恢复或暂停卡，且任务此刻仍已暂停', () {
    final calm = TeamSummary.fromJson({
      'id': 'team-1',
      'name': '核心开发组',
      'projectId': 'p1',
      'status': 'active',
      'members': [
        {'sessionId': 's-be', 'displayName': '后端', 'role': 'member', 'liveState': 'running'},
        {'sessionId': 's-qa', 'displayName': '测试', 'role': 'member', 'liveState': 'idle'},
      ],
    });
    final tasks = {
      't1': task('t1', 'blocked', code: 'T01'),
      't2': task('t2', 'running', code: 'T02'),
      't3': task('t3', 'cancelled', code: 'T03'),
      't4': task('t4', 'done', code: 'T04'),
    };
    final events = [
      // T01 暫停過兩次：只算最後一張。
      card(1, 'task_blocked', taskId: 't1', sessionId: 's-be'),
      card(2, 'recovery', taskId: 't1', sessionId: 's-be'),
      // T02 暫停後已重試，T03 已取消，T04 已完成：都不列。
      card(3, 'recovery', taskId: 't2', sessionId: 's-be'),
      card(4, 'recovery', taskId: 't3', sessionId: 's-qa'),
      card(5, 'task_cancelled', taskId: 't3', sessionId: 's-qa'),
      card(6, 'task_blocked', taskId: 't4', sessionId: 's-qa'),
      // 已決定與未決定的審批。
      card(7, 'approval', sessionId: 's-be', payload: {'approvalId': 'a1', 'resolved': true}),
      card(8, 'approval', sessionId: 's-be', payload: {'approvalId': 'a2'}),
      // 不在手上的任務照舊列出；沒有任務的恢復卡也列出。
      card(9, 'recovery', taskId: 't-old', sessionId: 's-be'),
      card(10, 'recovery', sessionId: 's-be'),
      card(11, 'member_update', taskId: 't2', sessionId: 's-be'),
    ];
    expect(teamActionCards(events, tasks), {2, 8, 9, 10});
    expect(teamActionCount(events, tasks), 4);
    expect(filterTeamEvents(events, TeamFeedFilter.action, calm, tasks: tasks).map((e) => e.seq), [2, 8, 9, 10]);

    // 取消 T01 之後：它的卡片不再列出，數目跟著少。
    final cancelled = {...tasks, 't1': task('t1', 'cancelled')};
    expect(teamActionCount(events, cancelled), 3);
    expect(filterTeamEvents(events, TeamFeedFilter.action, calm, tasks: cancelled).map((e) => e.seq), [8, 9, 10]);
    // 取消的記錄放在「仅看结论与分派」，「全部动态」照樣看得到。
    expect(filterTeamEvents(events, TeamFeedFilter.summary, calm, tasks: cancelled).map((e) => e.seq), contains(5));
    expect(filterTeamEvents(events, TeamFeedFilter.all, calm, tasks: cancelled), hasLength(events.length));
  });

  test('成员需要注意时名下的动态照旧列出，已取消、已完成任务的卡片不列', () {
    final waiting = TeamSummary.fromJson({
      'id': 'team-1',
      'name': '核心开发组',
      'projectId': 'p1',
      'status': 'active',
      'members': [
        {'sessionId': 's-be', 'displayName': '后端', 'role': 'member', 'liveState': 'waiting_approval'},
      ],
    });
    final tasks = {'t1': task('t1', 'running'), 't2': task('t2', 'cancelled'), 't3': task('t3', 'done')};
    final events = [
      card(1, 'member_update', taskId: 't1', sessionId: 's-be'),
      card(2, 'member_update', taskId: 't2', sessionId: 's-be'),
      card(3, 'member_update', taskId: 't3', sessionId: 's-be'),
      card(4, 'member_update', sessionId: 's-be'),
      card(5, 'approval', sessionId: 's-be', payload: {'approvalId': 'a1'}),
    ];
    expect(filterTeamEvents(events, TeamFeedFilter.action, waiting, tasks: tasks).map((e) => e.seq), [1, 4, 5]);
    // 數目只算要你決定的卡片（這裡是一張審批卡），不算成員名下的其他動態。
    expect(teamActionCount(events, tasks), 1);
  });

  test('已取消的任务：标签、可取消的状态、检查器分组、任务数与后端是否支持', () {
    expect(taskStatusLabel('cancelled'), '已取消');
    expect(['blocked', 'pending', 'running', 'waiting_approval', 'done', 'cancelled'].map(taskCancellable), [
      true,
      true,
      true,
      true,
      false,
      false,
    ]);
    final tasks = [
      task('t1', 'cancelled', code: 'T01'),
      task('t2', 'done', code: 'T02'),
      task('t3', 'running', code: 'T03'),
      task('t4', 'cancelled', code: 'T04'),
      task('t5', 'blocked', code: 'T05'),
    ];
    final groups = splitCancelledTasks(tasks);
    expect(groups.open.map((t) => t.code), ['T02', 'T03', 'T05']);
    expect(groups.cancelled.map((t) => t.code), ['T01', 'T04']);
    // 完成數與總數一律取後端的統計：手上的任務不含尚未讀到的歷史任務。
    expect(teamTaskProgress(TeamStats.fromJson(const {'doneTasks': 1036, 'totalTasks': 1039})), (
      done: 1036,
      total: 1039,
    ));
    expect(teamTaskProgress(TeamStats.fromJson(const {})), (done: 0, total: 0));
    expect(taskCancelledToast(tasks.last), '已取消任务 T05');
    expect(taskCancelledToast(null), '已取消该任务');

    // 舊的後端沒有取消接口：capabilities 沒寫、也還沒有已取消的資料時不放按鈕。
    final open = [task('t1', 'blocked')];
    expect(teamCancelSupported(const {}, open, const []), isFalse);
    expect(teamCancelSupported(const {'teamTaskCancel': true}, open, const []), isTrue);
    expect(teamCancelSupported(const {}, tasks, const []), isTrue);
    expect(teamCancelSupported(const {}, open, [card(1, 'task_cancelled', taskId: 't1')]), isTrue);
  });

  // ── 一則訊息一組，下面列出所有角色的氣泡 ──

  // ── 角色說明與驗證 ──

  test('rolePromptPreview 取第一个非空行，rolePromptError 照 Unicode 字数检查 4000 字', () {
    expect(rolePromptPreview('  \n  负责拆分需求  \n第二行'), '负责拆分需求');
    expect(rolePromptPreview(null), isNull);
    expect(rolePromptPreview(' \n \n'), isNull);
    expect(rolePromptError('中' * 4000), isNull);
    expect(rolePromptError('中' * 4001), '角色说明最多 4000 字');
    // 照字元算，不照 UTF-16：表情符號算一個字；頭尾空白不算。
    expect(rolePromptError('😀' * 4000), isNull);
    expect(rolePromptError('  ${'中' * 4000}  \n'), isNull);
  });

  test('成员的 rolePrompt：旧的后端没有这一栏；草稿与模板带上角色说明，换 CLI 时保留', () {
    final member = TeamMember.fromJson({'sessionId': 's1', 'rolePrompt': null});
    expect(member.hasRolePrompt, isTrue);
    expect(member.rolePrompt, isNull);
    final old = TeamMember.fromJson({'sessionId': 's1'});
    expect(old.hasRolePrompt, isFalse);
    expect(TeamMember.fromJson({'sessionId': 's1', 'rolePrompt': '负责前端'}) == member, isFalse);

    const draft = TeamDraftMember(displayName: '前端', agent: 'claude', rolePrompt: '  负责前端  ');
    expect(draft.toJson()['rolePrompt'], '负责前端');
    expect(draft.copyWith(agent: 'codex').rolePrompt, '  负责前端  ');
    expect(const TeamDraftMember(displayName: '后端', agent: 'codex').toJson().containsKey('rolePrompt'), isFalse);
    for (final tpl in teamTemplates) {
      expect(tpl.members.first.rolePrompt, teamLeaderRolePrompt);
      expect(tpl.members.every((m) => m.rolePrompt.isNotEmpty), isTrue);
    }
  });

  test('验证：分组、排队第几位、状态与用时文字、要求者、页顶摘要', () {
    final report = TeamVerifyReport.fromJson({
      'verify': [
        {'name': '后端测试', 'command': 'cargo test', 'group': 'build'},
      ],
      'jobs': [
        {'jobId': 'a', 'name': '后端测试', 'group': 'build', 'status': 'running', 'startedAt': 10},
        {'jobId': 'b', 'name': '后端测试', 'group': 'build', 'status': 'queued', 'queuedAt': 30},
        {'jobId': 'c', 'name': '格式检查', 'group': 'light', 'status': 'queued', 'queuedAt': 20},
        {'jobId': 'd', 'name': '后端测试', 'group': 'build', 'status': 'queued', 'queuedAt': 25},
        {
          'jobId': 'e',
          'name': '后端测试',
          'status': 'passed',
          'finishedAt': 100,
          'requesters': ['s-fe'],
        },
        {
          'jobId': 'f',
          'name': '后端测试',
          'status': 'failed',
          'finishedAt': 200,
          'requesters': ['s-gone'],
        },
      ],
    });
    expect(report.definitions.single.command, 'cargo test');
    final groups = report.groups;
    expect(groups.running.map((j) => j.jobId), ['a']);
    expect(groups.queued.map((j) => j.jobId), ['c', 'd', 'b']);
    expect(groups.recent.map((j) => j.jobId), ['f', 'e']);
    // 同一個資源組裡照排隊先後算第幾位。
    expect(report.queuePosition(report.jobs[1]), 2);
    expect(report.queuePosition(report.jobs[3]), 1);
    expect(report.queuePosition(report.jobs[2]), 1);
    expect(report.queuePosition(report.jobs[0]), isNull);

    expect(['queued', 'running', 'passed', 'failed', 'interrupted'].map(verifyStatusLabel), [
      '排队中',
      '正在执行',
      '通过',
      '失败',
      '已中断',
    ]);
    expect(verifyDurationText(8400), '8 秒');
    expect(verifyDurationText(185000), '3 分 5 秒');
    expect(verifyDurationText(120000), '2 分');
    expect(verifyDurationText(3720000), '1 小时 2 分');
    final now = DateTime(2026, 12, 2, 18);
    expect(verifyTimeText(DateTime(2026, 12, 2, 9, 5).millisecondsSinceEpoch, now: now), '09:05');
    expect(verifyTimeText(DateTime(2026, 11, 30, 23, 1).millisecondsSinceEpoch, now: now), '11月30日 23:01');
    expect(verifyRequestersText(report.jobs[4], sampleTeam), '前端主力');
    expect(verifyRequestersText(report.jobs[5], sampleTeam), '已移出的成员');
    expect(verifyRequestersText(report.jobs[0], sampleTeam), '你');
    expect(verifySummaryText(const TeamStats()), isNull);
    expect(verifySummaryText(TeamStats.fromJson({'verifyRunning': 1, 'verifyQueued': 2})), '验证 3 项进行中');
  });

  test('verifyTimeText、quotaExhaustedText、formatVacationReturnTime 未傳 now 時跟隨 clock.now()', () {
    final fixed = DateTime(2026, 12, 16, 10, 0);
    final sameDayMs = DateTime(2026, 12, 16, 8, 11).millisecondsSinceEpoch;
    final prevDayMs = DateTime(2026, 12, 15, 23, 5).millisecondsSinceEpoch;
    withClock(Clock.fixed(fixed), () {
      expect(verifyTimeText(sameDayMs), '08:11');
      expect(verifyTimeText(prevDayMs), '12月15日 23:05');

      expect(
        quotaExhaustedText(TeamMemberQuota(exhausted: true, label: '5小时', resetsAt: sameDayMs)),
        '额度已用完 · 08:11 重置',
      );
      expect(
        quotaExhaustedText(TeamMemberQuota(exhausted: true, label: '5小时', resetsAt: prevDayMs)),
        '额度已用完 · 12月15日 23:05 重置',
      );

      expect(formatVacationReturnTime(sameDayMs), '今天 08:11');
      expect(formatVacationReturnTime(prevDayMs), '12-15 23:05');
    });

    final fixedUtc = DateTime.utc(2026, 12, 16, 2, 0);
    final utcSameDayMs = DateTime.utc(2026, 12, 16, 0, 11).millisecondsSinceEpoch;
    withClock(Clock.fixed(fixedUtc), () {
      expect(formatVacationReturnTime(utcSameDayMs, utcOffset: const Duration(hours: 8)), '今天 08:11');
    });
  });

  test('时间线上同一个验证工作只留最新的一则', () {
    TeamEvent ev(int seq, String kind, [Map<String, dynamic>? payload]) => TeamEvent.fromJson({
      'seq': seq,
      'teamId': 'team-1',
      'kind': kind,
      'payload': payload ?? {'text': kind},
      'createdAt': seq,
    });
    final events = [
      ev(1, 'user_msg'),
      ev(2, 'verify', {'jobId': 'j1', 'name': '后端测试', 'status': 'queued'}),
      ev(3, 'verify', {'jobId': 'j2', 'name': '格式检查', 'status': 'queued'}),
      ev(4, 'verify', {'jobId': 'j1', 'name': '后端测试', 'status': 'running'}),
      ev(5, 'user_msg'),
      ev(6, 'verify', {'jobId': 'j1', 'name': '后端测试', 'status': 'passed', 'durationMs': 9000}),
    ];
    expect(latestVerifyOnly(events).map((e) => e.seq), [1, 3, 5, 6]);
    expect(events[5].verifyJob.status, 'passed');
  });

  // ── 氣泡內的內容完整顯示 ──

  test('命令超过后端上限与旧的截短结论卡带着标记', () {
    final member = TeamMember.fromJson({
      'sessionId': 's-be',
      'liveState': 'running',
      'taskCode': 'T01',
      'activity': {'kind': 'command', 'text': 'cargo test \\\n  --lib\n', 'at': 1, 'truncated': true},
    });
    expect(member.activity!.truncated, isTrue);
    expect(
      TeamMember.fromJson({
            'sessionId': 's-be',
            'activity': {'kind': 'command', 'text': 'ls', 'at': 1},
          }) ==
          TeamMember.fromJson({
            'sessionId': 's-be',
            'activity': {'kind': 'command', 'text': 'ls', 'at': 1, 'truncated': true},
          }),
      isFalse,
    );
    TeamEvent card(Map<String, dynamic> payload) =>
        TeamEvent.fromJson({'seq': 1, 'teamId': 't', 'kind': 'member_update', 'payload': payload, 'createdAt': 1});
    expect(card({'text': '旧的结论…', 'clipped': true}).clipped, isTrue);
    expect(card({'text': '完整的结论'}).clipped, isFalse);
  });

  test('任务照从新到旧排：创建时间新的在前，时间相同时编号大的在前；已取消的一组照同样的顺序', () {
    TeamTask task(String id, String code, int created, {String status = 'running'}) => TeamTask.fromJson({
      'id': id,
      'teamId': 't',
      'code': code,
      'title': code,
      'status': status,
      'createdAt': created,
      'updatedAt': created,
    });
    final tasks = [
      task('a', 'T01', 1000),
      task('b', 'T02', 2000, status: 'cancelled'),
      task('c', 'T10', 3000),
      task('d', 'T09', 3000),
      task('e', 'T11', 4000, status: 'cancelled'),
      task('f', 'T03', 2500),
    ];
    expect([for (final t in teamTasksNewestFirst(tasks)) t.code], ['T11', 'T10', 'T09', 'T03', 'T02', 'T01']);
    final groups = splitCancelledTasks(teamTasksNewestFirst(tasks));
    expect([for (final t in groups.open) t.code], ['T10', 'T09', 'T03', 'T01']);
    expect([for (final t in groups.cancelled) t.code], ['T11', 'T02']);
    // 編號沒有數字時照字串倒排；不改原本的清單。
    expect(
      [
        for (final t in teamTasksNewestFirst([task('x', 'alpha', 1), task('y', 'beta', 1)])) t.code,
      ],
      ['beta', 'alpha'],
    );
    expect(tasks.first.code, 'T01');
  });

  test('成员评价：解析摘要、判断等待统筹评价与组织反馈文案', () {
    final legacy = TeamMember.fromJson({'sessionId': 's-be', 'displayName': '后端开发', 'role': 'member'});
    expect(legacy.latestReview, isNull);
    expect(legacy.averageScore, isNull);
    expect(legacy.reviewCount, 0);

    final reviewed = TeamMember.fromJson({
      'sessionId': 's-be',
      'displayName': '后端开发',
      'role': 'member',
      'latestReview': {'score': 88, 'comment': '接口实现稳妥，测试覆盖全面。', 'createdAt': 2000},
      'averageScore': 84.5,
      'reviewCount': 2,
    });
    expect(reviewed.latestReview?.score, 88);
    expect(reviewed.averageScore, 84.5);
    expect(reviewed.reviewCount, 2);
    expect(reviewed == legacy, isFalse);

    final leader = TeamMember.fromJson({'sessionId': 's-lead', 'displayName': '统筹', 'role': 'leader'});
    final qa = TeamMember.fromJson({'sessionId': 's-qa', 'displayName': '审查验证', 'role': 'member'});
    final events = [
      TeamEvent.fromJson({
        'seq': 1,
        'teamId': 't',
        'kind': 'system',
        'payload': {
          'text': '已请求统筹评价成员',
          'reviewRequestId': 'req-1',
          'members': ['s-be', 's-qa', 's-lead'],
        },
        'createdAt': 1000,
      }),
      TeamEvent.fromJson({
        'seq': 2,
        'teamId': 't',
        'kind': 'system',
        'payload': {'text': '统筹评价了「后端开发」：88 分', 'reviewId': 'rev-1', 'memberSessionId': 's-be', 'score': 88},
        'createdAt': 2000,
      }),
    ];
    // s-be 已完成評價、s-lead 為統籌不計，只剩 s-qa 在等待。
    expect(pendingReviewMembers(events, [leader, reviewed, qa]), {'s-qa'});
    // 本頁剛送出針對 s-be 的新請求（基準 reviewCount = 2），尚未有新評價時 s-be 回到等待集合；
    // 當 reviewCount 增至 3 後自動解除。
    expect(pendingReviewMembers(events, [leader, reviewed, qa], localPendingBaseCount: {'s-be': 2}), {'s-be', 's-qa'});
    final reviewedAgain = TeamMember.fromJson({
      'sessionId': 's-be',
      'displayName': '后端开发',
      'role': 'member',
      'latestReview': {'score': 92, 'comment': '进度高效。', 'createdAt': 3000},
      'averageScore': 87.0,
      'reviewCount': 3,
    });
    expect(pendingReviewMembers(events, [leader, reviewedAgain, qa], localPendingBaseCount: {'s-be': 2}), {'s-qa'});

    final summary = TeamSummary.fromJson({
      'id': 't',
      'name': '演示组',
      'projectId': 'p1',
      'status': 'active',
      'members': [
        {'sessionId': 's-lead', 'displayName': '统筹', 'role': 'leader'},
        {'sessionId': 's-be', 'displayName': '后端开发', 'role': 'member'},
        {'sessionId': 's-qa', 'displayName': '审查验证', 'role': 'member'},
      ],
    });
    expect(
      reviewRequestFeedback(
        const TeamReviewRequestResult(requestId: 'r1', requestedMembers: ['s-be', 's-qa']),
        summary,
      ),
      '已请求统筹评价全部成员（2 位）',
    );
    expect(
      reviewRequestFeedback(
        const TeamReviewRequestResult(requestId: 'r2', requestedMembers: ['s-be'], pendingMembers: ['s-qa']),
        summary,
      ),
      '已请求统筹评价 1 位成员（「审查验证」已在等待评价，未重复发送）',
    );
    expect(
      reviewRequestFeedback(const TeamReviewRequestResult(pendingMembers: ['s-be', 's-qa']), summary),
      '全部成员均在等待统筹评价，无需重复请求',
    );
    expect(
      reviewRequestFeedback(const TeamReviewRequestResult(pendingMembers: ['s-be']), summary, target: reviewed),
      '「后端开发」已在等待统筹评价，无需重复请求',
    );
    expect(formatReviewScore(85), '85 分');
    expect(formatReviewAverage(85.0), '85');
    expect(formatReviewAverage(84.5), '84.5');
    expect(
      formatReviewTime(
        DateTime.utc(2026, 12, 3, 9, 5).millisecondsSinceEpoch,
        now: DateTime(2026, 12, 3),
        toLocal: (ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true),
      ),
      '12-03 09:05',
    );
    expect(
      formatReviewTime(
        DateTime.utc(2025, 11, 2, 8, 30).millisecondsSinceEpoch,
        now: DateTime(2026, 12, 3),
        toLocal: (ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true),
      ),
      '2025-11-02 08:30',
    );
  });

  test('成员休假：解析状态、活跃人数排除休假、固定时区跨日换算与自动带入额度重置时间', () {
    const plus8 = Duration(hours: 8);
    const minus5 = Duration(hours: -5);
    final utcReturn = DateTime.utc(2026, 12, 3, 18, 30).millisecondsSinceEpoch;
    // UTC 12-03 18:30 在 UTC+8 跨日變成 12-04 02:30；支援半形與中文輸入法打出的全形「：」。
    expect(formatVacationInputs(utcReturn, utcOffset: plus8), (date: '2026-12-04', time: '02:30'));
    expect(parseVacationLocalInput('2026-12-04', '02:30', utcOffset: plus8), utcReturn);
    expect(parseVacationLocalInput('2026-12-04', '02：30', utcOffset: plus8), utcReturn);
    expect(vacationLocalPartsToUtcMs(year: 2026, month: 12, day: 4, hour: 2, minute: 30, utcOffset: plus8), utcReturn);
    expect(
      parseVacationLocalInput('2026-12-04', '18：30', utcOffset: plus8),
      DateTime.utc(2026, 12, 4, 10, 30).millisecondsSinceEpoch,
    );
    expect(
      vacationStatusText(
        TeamMemberVacation(since: 1000, until: utcReturn),
        nowLocal: DateTime.utc(2026, 12, 3, 22, 0),
        utcOffset: plus8,
      ),
      '休假中 · 12-04 02:30 回归',
    );
    // UTC 12-04 02:15 在 UTC-5 退回前一天 12-03 21:15（與當地 12-03 同日）。
    final utcNextDay = DateTime.utc(2026, 12, 4, 2, 15).millisecondsSinceEpoch;
    expect(formatVacationInputs(utcNextDay, utcOffset: minus5), (date: '2026-12-03', time: '21:15'));
    expect(parseVacationLocalInput('2026-12-03', '21:15', utcOffset: minus5), utcNextDay);
    expect(
      vacationStatusText(
        TeamMemberVacation(since: 1000, until: utcNextDay),
        nowLocal: DateTime.utc(2026, 12, 3, 10, 0),
        utcOffset: minus5,
      ),
      '休假中 · 今天 21:15 回归',
    );
    // 手動銷假（until == null）與跨年顯示。
    expect(vacationStatusText(const TeamMemberVacation(since: 1000)), '休假中 · 需手动销假');
    final nextYear = DateTime.utc(2027, 1, 1, 0, 0).millisecondsSinceEpoch;
    expect(
      vacationStatusText(
        TeamMemberVacation(since: 1000, until: nextYear),
        nowLocal: DateTime.utc(2026, 12, 31, 20, 0),
        utcOffset: plus8,
      ),
      '休假中 · 2027-01-01 08:00 回归',
    );
    // 無效日期時間格式回 null。
    expect(parseVacationLocalInput('2026-02-30', '10:00', utcOffset: plus8), isNull);
    expect(parseVacationLocalInput('bad', '10:00', utcOffset: plus8), isNull);

    // 統籌即使資料裡帶 vacation 也不視為休假；一般成員休假不計入活躍人數。
    final summary = TeamSummary.fromJson({
      'id': 't1',
      'name': '测试组',
      'projectId': 'p1',
      'status': 'active',
      'members': [
        {
          'sessionId': 's-lead',
          'displayName': '统筹',
          'role': 'leader',
          'liveState': 'running',
          'vacation': {'since': 1000, 'until': null},
        },
        {
          'sessionId': 's-be',
          'displayName': '后端',
          'role': 'member',
          'liveState': 'running',
          'vacation': {'since': 1000, 'until': utcReturn},
        },
        {
          'sessionId': 's-qa',
          'displayName': '审查',
          'role': 'member',
          'liveState': 'quota_exhausted',
          'quota': {'exhausted': true, 'label': '5h', 'resetsAt': utcReturn},
        },
      ],
    });
    expect(summary.members[0].isOnVacation, isFalse);
    expect(summary.members[1].isOnVacation, isTrue);
    expect(memberStateLabel(summary.members[1]), '休假中');
    expect(teamActiveCount(summary), 1);
    expect(defaultVacationUntil(summary.members[2], nowMs: utcReturn - 3600000), utcReturn);
    expect(defaultVacationUntil(summary.members[2], nowMs: utcReturn + 1000), isNull);
  });

  test('等待评价：延迟队列送达通知不覆盖已完成评价、换过会话 ID 仍认同一成员、旧请求逾时自动收尾', () {
    const base = 1796373463933;
    final leader = TeamMember.fromJson({'sessionId': 's-lead', 'displayName': '统筹', 'role': 'leader'});
    // 1. 重現正式環境現場：seq 3690 發起請求 → seq 3691..3692 統籌先行評完前兩位 → seq 3700 佇列通知延遲送達（notice: true）
    //    → seq 3701 補評第三位。三位成員皆已完成評價，不應因延遲送達事件卡在「等待评价」。
    final fe = TeamMember.fromJson({
      'sessionId': '4745e9d1',
      'displayName': '前端主力',
      'role': 'member',
      'latestReview': {'score': 88, 'comment': '交付稳定', 'createdAt': base + 33053},
      'reviewCount': 2,
    });
    final be = TeamMember.fromJson({
      'sessionId': '64f244ef',
      'displayName': '后端B角',
      'role': 'member',
      'latestReview': {'score': 90, 'comment': '逻辑严密', 'createdAt': base + 65654},
      'reviewCount': 2,
    });
    final fs = TeamMember.fromJson({
      'sessionId': 'bb9c6c37',
      'displayName': '全栈牛马',
      'role': 'member',
      'latestReview': {'score': 91, 'comment': '修复及时', 'createdAt': base + 84340},
      'reviewCount': 3,
    });
    final prodEvents = [
      TeamEvent.fromJson({
        'seq': 3690,
        'teamId': 't',
        'kind': 'system',
        'payload': {
          'text': '已请求统筹评价成员',
          'reviewRequestId': '5d78f20d',
          'members': ['4745e9d1', '64f244ef', 'bb9c6c37'],
        },
        'createdAt': base,
      }),
      TeamEvent.fromJson({
        'seq': 3691,
        'teamId': 't',
        'kind': 'system',
        'payload': {'text': '统筹评价了「前端主力」：88 分', 'reviewId': 'r-fe', 'memberSessionId': '4745e9d1', 'score': 88},
        'createdAt': base + 33054,
      }),
      TeamEvent.fromJson({
        'seq': 3697,
        'teamId': 't',
        'kind': 'system',
        'payload': {'text': '统筹评价了「后端B角」：90 分', 'reviewId': 'r-be', 'memberSessionId': '64f244ef', 'score': 90},
        'createdAt': base + 65655,
      }),
      TeamEvent.fromJson({
        'seq': 3700,
        'teamId': 't',
        'kind': 'system',
        'payload': {
          'text': '已通知统筹评价成员',
          'notice': true,
          'deliveredAt': base + 73139,
          'reviewRequestId': '5d78f20d',
          'members': ['4745e9d1', '64f244ef', 'bb9c6c37'],
        },
        'createdAt': base + 73139,
      }),
      TeamEvent.fromJson({
        'seq': 3701,
        'teamId': 't',
        'kind': 'system',
        'payload': {'text': '统筹评价了「全栈牛马」：91 分', 'reviewId': 'r-fs', 'memberSessionId': 'bb9c6c37', 'score': 91},
        'createdAt': base + 84341,
      }),
    ];
    expect(pendingReviewMembers(prodEvents, [leader, fe, be, fs], nowMs: base + 90000), isEmpty);

    // 2. 成員重新連線換過會話 ID（1dc7671e → mid → 4745e9d1；2ae0895c → 64f244ef）：
    //    請求記在舊會話 ID 下時，未評完前照接替鏈認出新 ID 等待中；評價記在舊 ID 或僅靠成員名稱對應時，評完後立即解除。
    final unreviewedFe = TeamMember.fromJson({'sessionId': '4745e9d1', 'displayName': '前端主力', 'role': 'member'});
    final unreviewedBe = TeamMember.fromJson({'sessionId': '64f244ef', 'displayName': '后端B角', 'role': 'member'});
    const replacements = {'1dc7671e': 'mid-fe', 'mid-fe': '4745e9d1', '2ae0895c': '64f244ef'};
    final replacedRequestEvents = [
      TeamEvent.fromJson({
        'seq': 10,
        'teamId': 't',
        'kind': 'system',
        'payload': {
          'text': '已请求统筹评价成员',
          'reviewRequestId': 'req-old-sid',
          'members': ['1dc7671e', '2ae0895c'],
        },
        'createdAt': base,
      }),
    ];
    expect(
      pendingReviewMembers(
        replacedRequestEvents,
        [leader, unreviewedFe, unreviewedBe],
        sessionReplacements: replacements,
        nowMs: base + 5000,
      ),
      {'4745e9d1', '64f244ef'},
    );

    final afterReplacedReviews = [
      ...replacedRequestEvents,
      // 第一位以中途舊 ID 記錄評價，透過 sessionReplacements 歸併解除；
      TeamEvent.fromJson({
        'seq': 11,
        'teamId': 't',
        'kind': 'system',
        'payload': {'text': '统筹评价了「前端主力」：86 分', 'reviewId': 'rev-fe', 'memberSessionId': 'mid-fe', 'score': 86},
        'createdAt': base + 1000,
      }),
      // 第二位即使缺少接替表，也能從成員名稱歸併到同一位成員解除等待。
      TeamEvent.fromJson({
        'seq': 12,
        'teamId': 't',
        'kind': 'system',
        'payload': {'text': '统筹评价了「后端B角」：89 分', 'reviewId': 'rev-be', 'memberSessionId': 'legacy-gone', 'score': 89},
        'createdAt': base + 2000,
      }),
    ];
    expect(
      pendingReviewMembers(
        afterReplacedReviews,
        [leader, unreviewedFe, unreviewedBe],
        sessionReplacements: {'1dc7671e': 'mid-fe', 'mid-fe': '4745e9d1', '2ae0895c': '64f244ef'},
        nowMs: base + 5000,
      ),
      isEmpty,
    );

    // 3. 新版後端權威 pendingReview 欄位優先，且舊請求超過 pendingReviewMaxAgeMs（2 小時）自動收尾。
    final authoritativeDone = TeamMember.fromJson({
      'sessionId': '4745e9d1',
      'displayName': '前端主力',
      'role': 'member',
      'pendingReview': false,
    });
    expect(
      pendingReviewMembers(
        replacedRequestEvents,
        [leader, authoritativeDone],
        sessionReplacements: replacements,
        nowMs: base + 5000,
      ),
      isEmpty,
    );
    // 舊後端無 pendingReview 欄位時，距離請求未滿 2 小時仍顯示等待，超過 2 小時自動收尾。
    expect(
      pendingReviewMembers(
        replacedRequestEvents,
        [leader, unreviewedFe],
        sessionReplacements: replacements,
        nowMs: base + pendingReviewMaxAgeMs - 1000,
      ),
      {'4745e9d1'},
    );
    expect(
      pendingReviewMembers(
        replacedRequestEvents,
        [leader, unreviewedFe],
        sessionReplacements: replacements,
        nowMs: base + pendingReviewMaxAgeMs + 1,
      ),
      isEmpty,
    );
  });

  test('TeamController 本页基准：评价送达、后端确认无待处理请求、会话更替或全量重载后自动清除基准', () async {
    const now = 1796374000000;
    var detailPayload = <String, Object?>{
      'id': 't1',
      'name': '基准清理组',
      'projectId': 'p1',
      'status': 'active',
      'revision': 1,
      'lastSeq': 1,
      'members': [
        {'sessionId': 's-lead', 'displayName': '统筹', 'role': 'leader'},
        {'sessionId': 's-old', 'displayName': '前端主力', 'role': 'member', 'reviewCount': 1, 'pendingReview': false},
        {'sessionId': 's-qa', 'displayName': '审查', 'role': 'member', 'reviewCount': 0, 'pendingReview': false},
      ],
      'tasks': const <Object>[],
      'events': const <Object>[],
    };
    var requestResult = <String, Object?>{
      'requestId': 'req-1',
      'requestedMembers': ['s-old', 's-qa'],
      'pendingMembers': const <String>[],
    };
    final api = _ReviewFakeApi(onGet: (_) => detailPayload, onPost: (_, _) => requestResult);
    final space = _ReviewSpace(api);
    final controller = TeamController(space: space, teamId: 't1', initial: TeamDetail.fromJson(detailPayload));
    addTearDown(controller.dispose);
    await Future<void>.delayed(Duration.zero);

    // 送出評價請求後：伺服器回傳 revision 2 帶 pendingReview: true，兩位成員進入等待中。
    detailPayload = {
      ...detailPayload,
      'revision': 2,
      'members': [
        {'sessionId': 's-lead', 'displayName': '统筹', 'role': 'leader'},
        {
          'sessionId': 's-old',
          'displayName': '前端主力',
          'role': 'member',
          'reviewCount': 1,
          'pendingReview': true,
          'pendingReviewAt': now,
        },
        {
          'sessionId': 's-qa',
          'displayName': '审查',
          'role': 'member',
          'reviewCount': 0,
          'pendingReview': true,
          'pendingReviewAt': now,
        },
      ],
    };
    await controller.requestReviews();
    expect(controller.pendingReviewSessionIds, {'s-old', 's-qa'});

    // 成員 s-old 重新連線換成 s-new（space.sessions 記錄 replaces），且評價完成（reviewCount 1 → 2，pendingReview: false）：
    // s-new 的基準自動清除；s-qa 仍在等待。
    space.sessions = [
      Session.fromJson({
        'id': 's-new',
        'projectId': 'p1',
        'title': '前端主力',
        'agent': 'claude',
        'createdAt': now + 100,
        'status': 'running',
        'replaces': 's-old',
      }),
    ];
    detailPayload = {
      ...detailPayload,
      'revision': 3,
      'members': [
        {'sessionId': 's-lead', 'displayName': '统筹', 'role': 'leader'},
        {
          'sessionId': 's-new',
          'displayName': '前端主力',
          'role': 'member',
          'reviewCount': 2,
          'latestReview': {'score': 90, 'comment': '完成', 'createdAt': now + 200},
          'pendingReview': false,
        },
        {
          'sessionId': 's-qa',
          'displayName': '审查',
          'role': 'member',
          'reviewCount': 0,
          'pendingReview': true,
          'pendingReviewAt': now,
        },
      ],
    };
    await controller.refresh(incremental: true);
    expect(controller.pendingReviewSessionIds, {'s-qa'});

    // 全量重新載入（refresh(incremental: false)）且伺服器已無待處理請求：殘留基準全部清空，不再卡在等待中。
    detailPayload = {
      ...detailPayload,
      'revision': 4,
      'members': [
        {'sessionId': 's-lead', 'displayName': '统筹', 'role': 'leader'},
        {'sessionId': 's-new', 'displayName': '前端主力', 'role': 'member', 'reviewCount': 2, 'pendingReview': false},
        {'sessionId': 's-qa', 'displayName': '审查', 'role': 'member', 'reviewCount': 0, 'pendingReview': false},
      ],
    };
    await controller.refresh(incremental: false);
    expect(controller.pendingReviewSessionIds, isEmpty);
  });

  test('膠囊要看验证清单时，时间线的验证事件触发重读；读取中又来事件时读完补读一次，不是每则都读', () async {
    const now = 1796374000000;
    final detail = <String, Object?>{
      'id': 't1',
      'name': '验证组',
      'projectId': 'p1',
      'status': 'active',
      'revision': 1,
      'lastSeq': 1,
      'members': [
        {'sessionId': 's-lead', 'displayName': '统筹', 'role': 'leader'},
      ],
      'tasks': const <Object>[],
      'events': const <Object>[],
    };
    var seq = 1;
    final api = _VerifyFakeApi(
      detail: () => {
        ...detail,
        'events': [
          {
            'seq': ++seq,
            'teamId': 't1',
            'kind': 'verify',
            'createdAt': now + seq,
            'payload': {'jobId': 'v$seq', 'name': '后端测试', 'status': 'running'},
          },
        ],
      },
    );
    final controller = TeamController(space: _ReviewSpace(api), teamId: 't1', initial: TeamDetail.fromJson(detail));
    addTearDown(controller.dispose);
    // 沒有人看驗證清單時，驗證事件不讀。
    await controller.refresh(incremental: true);
    expect(api.verifyReads, 0);
    // 有整合中的批次（統籌頁設 watchVerify）：還沒讀過也跟著事件讀；讀失敗之後下一則事件照樣重讀。
    controller.watchVerify = true;
    api.failVerify = true;
    await controller.refresh(incremental: true);
    await api.settle();
    expect(api.verifyReads, 1);
    expect(controller.verifyError, isNotNull);
    api.failVerify = false;
    await controller.refresh(incremental: true);
    await api.settle();
    expect(api.verifyReads, 2);
    expect(controller.verify, isNotNull);
    // 讀取中又來了三則事件：讀完補讀一次（共多兩次），不是每則都讀。
    api.holdVerify();
    final first = controller.loadVerify();
    await Future<void>.delayed(Duration.zero);
    expect(controller.loadingVerify, isTrue);
    for (var i = 0; i < 3; i++) {
      unawaited(controller.loadVerify());
    }
    api.releaseVerify();
    await first;
    await api.settle();
    expect(api.verifyReads, 4);
    expect(controller.loadingVerify, isFalse);
  });
}

class _ReviewFakeApi extends Api {
  _ReviewFakeApi({required this.onGet, required this.onPost}) : super('http://fake');

  final Map<String, Object?> Function(String path) onGet;
  final Map<String, Object?> Function(String path, Object? body) onPost;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => Map<String, dynamic>.from(onGet(path)) as T;

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async =>
      Map<String, dynamic>.from(onPost(path, body)) as T;
}

class _ReviewSpace extends ServerSpace {
  _ReviewSpace(this._api) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final Api _api;

  @override
  Api get api => _api;
}

/// 驗證清單讀取可以卡住（模擬讀取中又來事件）、可以失敗；團隊詳情每次讀都帶一則新的驗證事件。
class _VerifyFakeApi extends Api {
  _VerifyFakeApi({required this.detail}) : super('http://fake');

  final Map<String, Object?> Function() detail;
  var verifyReads = 0;
  var failVerify = false;
  Completer<void>? _hold;
  final _pending = <Future<void>>[];

  void holdVerify() => _hold = Completer<void>();
  void releaseVerify() {
    _hold?.complete();
    _hold = null;
  }

  /// 等觸發出去的讀取都結束。
  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
      await Future.wait(List.of(_pending));
      await Future<void>.delayed(Duration.zero);
    }
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path.endsWith('/verify')) {
      verifyReads++;
      final hold = _hold;
      if (hold != null) {
        _pending.add(hold.future);
        await hold.future;
      }
      if (failVerify) throw const ApiError('读取失败', 500);
      return <String, dynamic>{'verify': const <Object>[], 'jobs': const <Object>[]} as T;
    }
    return Map<String, dynamic>.from(detail()) as T;
  }
}
