// 團隊統籌會話頁的純函式：成員卡片怎麼分、統籌收到的訊息怎麼拆、上傳引用怎麼照收件人改寫、活躍人數。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:tap_code/api/models.dart' show Session;
import 'package:tap_code/logic/session_list.dart' show hiddenSessions, visibleSessions;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_session.dart';
import 'package:tap_code/pages/session/terminal_queue.dart' show queueBrief;
import 'package:tap_code/logic/transcript.dart'
    show AssistantItem, CommandItem, Item, MessageOrigin, StepsItem, TurnItem, UserItem;
import 'package:tap_code/plugins/lang_convert/engine.dart'
    show ConvertOptions, ZhTwData, ZhTwEngine, ZhTwStyle, buildZhTwEngine;
import 'package:tap_code/plugins/lang_convert/load.dart' show ZhTwLoader;
import 'package:tap_code/plugins/lang_convert/text.dart' show convertDraft;
import 'package:tap_code/ui/markdown.dart' show parseMarkdown;

Map<String, Object?> _member(
  String sid,
  String name, {
  String role = 'member',
  String live = 'idle',
  bool worktree = false,
  String? taskId,
  int order = 1,
}) => {
  'sessionId': sid,
  'displayName': name,
  'role': role,
  'useWorktree': worktree,
  'sortOrder': order,
  'agent': 'claude',
  'status': 'running',
  'liveState': live,
  'taskId': ?taskId,
};

TeamSummary _team(List<Map<String, Object?>> members) => TeamSummary.fromJson({
  'id': 'team_1',
  'name': '登录与设置重构组',
  'projectId': 'p1',
  'status': 'active',
  'createdAt': 0,
  'updatedAt': 0,
  'members': members,
});

TeamEvent _ev(int seq, String kind, Map<String, Object?> payload, {String? sid, String? task, int? at}) =>
    TeamEvent.fromJson({
      'seq': seq,
      'teamId': 'team_1',
      'kind': kind,
      'sessionId': ?sid,
      'taskId': ?task,
      'createdAt': at ?? seq * 1000,
      'payload': payload,
    });

TeamTask _task(String id, String code, String assignee, {String status = 'running', int created = 3000}) =>
    TeamTask.fromJson({
      'id': id,
      'teamId': 'team_1',
      'code': code,
      'title': '任务 $code',
      'assigneeSessionId': assignee,
      'status': status,
      'createdAt': created,
      'updatedAt': created + 60000,
    });

void main() {
  final team = _team([
    _member('s_lead', '统筹', role: 'leader', live: 'running', order: 0),
    _member('s_be', '后端开发', live: 'running', taskId: 'task_1'),
    _member('s_fe', '前端开发', live: 'waiting_approval', worktree: true, order: 2),
    _member('s_doc', '文档整理', live: 'quota_exhausted', order: 3),
  ]);

  test('活跃人数：工作中与等你回应才算，侧栏摘要同一个口径', () {
    expect(teamActiveCount(team), 3);
    expect(teamSummaryText(team), '4 名成员 · 3/4 活跃');
  });

  group('teamSessionLayout', () {
    final tasks = {
      'task_1': _task('task_1', 'T01', 's_be'),
      'task_2': _task('task_2', 'T02', 's_fe', status: 'blocked', created: 4000),
    };
    final events = [
      _ev(1, 'system', {'text': '已创建团队'}),
      _ev(2, 'user_msg', {'text': '拆分任务', 'targetSessionId': 's_lead', 'targetName': '统筹'}, sid: 's_lead'),
      _ev(3, 'reply', {'text': '已拆分。', 'key': 'l1'}, sid: 's_lead'),
      _ev(
        4,
        'dispatch',
        {
          'text': '已将任务 T01 分派给「后端开发」：补全接口',
          'assignments': [
            {'code': 'T01', 'title': '补全接口', 'sessionId': 's_be', 'memberName': '后端开发'},
          ],
        },
        sid: 's_lead',
        task: 'task_1',
      ),
      _ev(5, 'member_update', {'text': '已将任务 T02 分派给「前端开发」', 'taskCode': 'T02'}, sid: 's_fe', task: 'task_2'),
      _ev(6, 'reply', {'text': '开始补全。', 'key': 'b1'}, sid: 's_be', task: 'task_1'),
      _ev(
        7,
        'member_update',
        {'text': '开始补全。', 'autoProjected': true, 'replyKey': 'b1', 'filesChanged': 2},
        sid: 's_be',
        task: 'task_1',
      ),
      _ev(8, 'approval', {'approvalId': 'ap1', 'tool': 'Bash', 'resolved': false}, sid: 's_be', task: 'task_1'),
      _ev(9, 'task_blocked', {'text': '缺少设计稿'}, sid: 's_fe', task: 'task_2'),
      _ev(10, 'system', {'text': '已通知统筹', 'notice': true}, sid: 's_lead'),
      _ev(11, 'user_msg', {'text': '@前端开发 先看登录页', 'targetSessionId': 's_fe'}, sid: 's_fe'),
      _ev(12, 'system', {'text': '成员「前端开发」正在工作，消息已加入队列'}, sid: 's_fe'),
      _ev(13, 'reply', {'text': '登录页看过了。', 'key': 'f1'}, sid: 's_fe'),
      _ev(14, 'reply', {'text': '文档已整理。', 'key': 'd1'}, sid: 's_doc'),
      _ev(15, 'approval', {'approvalId': 'ap2', 'tool': 'Bash', 'resolved': true}, sid: 's_doc'),
      _ev(16, 'reply', {'text': '已移出的成员的回复。', 'key': 'x1'}, sid: 's_gone'),
      _ev(17, 'verify', {'jobId': 'j1', 'name': 'Flutter 整套测试', 'status': 'running'}),
      _ev(18, 'verify', {'jobId': 'j1', 'name': 'Flutter 整套测试', 'status': 'passed'}),
    ];
    final layout = teamSessionLayout(events, tasks, team);
    TeamWorkCard card(String key) => layout.cards.firstWhere((card) => card.key == key);

    test('任务卡从分派开始，回复、结论、审批、任务状态照 task ID 放进去', () {
      expect([for (final card in layout.cards) card.key], ['task:task_1', 'task:task_2', 'msg:11', 'work:14']);
      final be = card('task:task_1');
      expect(be.kind, TeamWorkKind.task);
      expect(be.at, 4000);
      expect(be.sessionId, 's_be');
      expect((be.taskCode, be.taskTitle), ('T01', '任务 T01'));
      // 結論對得上回覆：不重複，只接在那則回覆上（改動檔案數）。
      expect([for (final entry in be.replies) entry.event.text], ['开始补全。']);
      expect(be.replies.single.conclusion?.filesChanged, 2);
      expect(be.approvals.single.approvalId, 'ap1');
      expect(be.waitingApproval, isTrue);
      // 你在右側欄分派的（member_update 帶 taskId）也開一張；暫停的紀錄放進去。
      final fe = card('task:task_2');
      expect(fe.sessionId, 's_fe');
      expect([for (final event in fe.log) event.kind], ['task_blocked']);
    });

    test('你 @ 成员直接发的消息自成一张卡，排队提示与之后没有 task ID 的回复放进去', () {
      final direct = card('msg:11');
      expect(direct.kind, TeamWorkKind.direct);
      expect(direct.sessionId, 's_fe');
      expect([for (final event in direct.log) event.text], ['成员「前端开发」正在工作，消息已加入队列']);
      expect([for (final entry in direct.replies) entry.event.text], ['登录页看过了。']);
    });

    test('找不到任务、也没有更早的卡时自成一张；统筹自己的与通知不放进卡片', () {
      final doc = card('work:14');
      expect(doc.kind, TeamWorkKind.member);
      expect(doc.replies.single.event.text, '文档已整理。');
      expect(doc.approvals.single.approvalResolved, isTrue);
      expect(layout.cards.any((card) => card.sessionId == 's_lead'), isFalse);
      // 不屬於任何卡片的：建立團隊、已移出的成員的回覆、驗證（同一個工作只留最新的一則）。給統籌的訊息、統籌的回覆、
      // 自動通知不在這裡（統籌的紀錄裡有）。
      expect([for (final event in layout.loose) event.seq], [1, 16, 18]);
    });

    test('成员目前的卡：任务卡照成员的 taskId，没有任务时是他最近的一张', () {
      expect(card('task:task_1').current, isTrue);
      expect(card('task:task_2').current, isFalse);
      expect(card('msg:11').current, isTrue);
      expect(card('work:14').current, isTrue);
    });

    test('转派之后任务卡跟着任务此刻的负责人', () {
      final moved = {...tasks, 'task_2': _task('task_2', 'T02', 's_doc', status: 'pending', created: 4000)};
      final layout = teamSessionLayout(events, moved, team);
      expect(layout.cards.firstWhere((card) => card.key == 'task:task_2').sessionId, 's_doc');
    });

    test('卡片上的时间：没有送达时间时照实写分派与完成的时刻，有时写用时', () {
      final today = DateTime.fromMillisecondsSinceEpoch(3000);
      String two(int value) => value.toString().padLeft(2, '0');
      String clock(int ms) {
        final at = DateTime.fromMillisecondsSinceEpoch(ms);
        return '${two(at.hour)}:${two(at.minute)}';
      }

      expect(teamWorkTimeText(card('task:task_1'), now: 100000, today: today), '分派于 ${clock(3000)}');
      final done = teamSessionLayout(events, {
        'task_1': _task('task_1', 'T01', 's_be', status: 'done'),
      }, team).cards.first;
      expect(teamWorkTimeText(done, now: 100000, today: today), '分派于 ${clock(3000)} · 完成于 ${clock(63000)}');
      final timed = teamSessionLayout(events, {
        'task_1': TeamTask.fromJson({
          'id': 'task_1',
          'teamId': 'team_1',
          'code': 'T01',
          'title': '补全接口',
          'assigneeSessionId': 's_be',
          'status': 'done',
          'createdAt': 3000,
          'updatedAt': 900000,
          'deliveredAt': 63000,
          'finishedAt': 783000,
        }),
      }, team).cards.first;
      expect(teamWorkTimeText(timed, now: 100000, today: today), '用时 12 分');
      expect(teamWorkTimeText(card('msg:11'), now: 100000), isNull);
    });
  });

  group('leaderPrompt', () {
    test('轮次导览只写你打的字或小标，不写 Tap-Code 接上的原文', () {
      expect(leaderRailText('$teamBriefingHead说明\n\n$teamUserLine\n请拆分任务'), '请拆分任务');
      expect(leaderRailText('$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作'), '团队通知 · 1 条成员进展');
      expect(leaderRailText('$teamRoleHead负责验收'), '附带角色说明');
      expect(leaderRailText('普通的消息'), '普通的消息');
    });

    test('团队说明里提到通知开头的那一句不算通知，段落开头的才算', () {
      const briefing = '$teamBriefingHead你是统筹。结论与改动的文件数会自动发给你（以$teamNoticeHead开头）。';
      final prompt = leaderPrompt('$briefing\n\n$teamUserLine\n请拆分任务');
      expect((prompt.kind, prompt.notice, prompt.label), (LeaderPromptKind.withPreface, false, '附带团队说明'));
      expect(prompt.body, '请拆分任务');
      // 說明之後真的接著通知（換行在紀錄裡可能變成空白）時照樣認。
      final both = leaderPrompt('$briefing $teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作\n\n$teamUserLine\n好');
      expect((both.notice, both.label), (true, '附带团队说明与 1 条成员进展'));
    });

    test('普通消息照原文', () {
      final prompt = leaderPrompt('请拆分任务');
      expect(prompt.kind, LeaderPromptKind.plain);
      expect(prompt.body, '请拆分任务');
      expect(prompt.preface, isNull);
    });

    test('团队说明接着你的消息：泡泡只写你的字，前面那一段原文保留', () {
      const preface = '$teamBriefingHead你是团队「核心组」的统筹。成员：\n- 后端开发（Claude Code）\n\n$teamUserLine';
      final prompt = leaderPrompt('$preface\n请拆分任务\n第二行');
      expect(prompt.kind, LeaderPromptKind.withPreface);
      expect(prompt.body, '请拆分任务\n第二行');
      expect(prompt.preface, preface);
      expect(prompt.briefing, isTrue);
      expect(prompt.label, '附带团队说明');
    });

    test('暂存的进展接着你的消息', () {
      const notice =
          '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「甲」完成了 T01 的一轮工作\n2. 「乙」报告 T02 受阻\n接下来：\n- 检查结果';
      final prompt = leaderPrompt('$notice\n\n$teamUserLine\n继续');
      expect(prompt.kind, LeaderPromptKind.withPreface);
      expect(prompt.body, '继续');
      expect(prompt.notices, 2);
      expect(prompt.label, '附带 2 条成员进展');
      final both = leaderPrompt('$teamBriefingHead说明\n$notice\n\n$teamUserLine\n继续');
      expect(both.label, '附带团队说明与 2 条成员进展');
    });

    test('换行在纪录里成了空白（经终端送进去的多行字）时照样拆开', () {
      final prompt = leaderPrompt(
        '$teamNoticeHead成员有新的进展： 1. 「前端开发」报告受阻 2. 「后端开发」完成一轮 接下来： - 检查结果  $teamUserLine 进度如何？',
      );
      expect(prompt.kind, LeaderPromptKind.withPreface);
      expect(prompt.body, '进度如何？');
      expect(prompt.notices, 2);
      expect(prompt.preface, endsWith(teamUserLine));
      final notice = leaderPrompt('$teamNoticeHead成员有新的进展： 1. 「前端开发」报告受阻 接下来： - 检查结果');
      expect(notice.kind, LeaderPromptKind.notice);
      expect(notice.notices, 1);
    });

    test('只有通知：不是你的消息', () {
      final prompt = leaderPrompt('$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作\n接下来：\n- 检查结果');
      expect(prompt.kind, LeaderPromptKind.notice);
      expect(prompt.body, '');
      expect(prompt.notices, 1);
      expect(prompt.label, '团队通知 · 1 条成员进展');
    });

    test('说明太长拆成几则送出时，前面几则只有说明；但带已拆出图片时仍归用户消息与对话分页', () {
      expect(leaderPrompt('$teamBriefingHead很长的说明').kind, LeaderPromptKind.preface);
      final pure = leaderPrompt('$teamBriefingHead说明\n\n$teamUserLine');
      expect(pure.kind, LeaderPromptKind.preface);
      expect(leaderTabOf(pure), isNull);

      final imageOnly = leaderPrompt('$teamBriefingHead说明\n\n$teamUserLine', hasImages: true);
      expect(imageOnly.kind, LeaderPromptKind.withPreface);
      expect(imageOnly.body, '');
      expect(imageOnly.label, '附带团队说明');
      expect(leaderTabOf(imageOnly), LeaderTab.chat);
    });

    // 所有接上的段落都以「【Tap-Code 」開頭；舊紀錄的「【角色说明】」「【角色说明已更新】」照樣認。
    const notice =
        '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「甲」完成了 T01 的一轮工作\n2. 「乙」报告 T02 受阻\n接下来：\n- 检查结果';

    test('角色说明更新接着你的消息：泡泡只写你的字', () {
      for (final head in [teamRoleUpdatedHead, '【角色说明已更新】']) {
        final prompt = leaderPrompt('$head\n负责拆分需求与验收\n\n$teamUserLine\n继续推进');
        expect(prompt.kind, LeaderPromptKind.withPreface, reason: head);
        expect(prompt.body, '继续推进');
        expect(prompt.roleUpdated, isTrue);
        expect(prompt.label, '附带角色说明更新');
      }
    });

    test('角色说明更新与进展通知接着你的消息', () {
      final prompt = leaderPrompt('$teamRoleUpdatedHead\n负责验收\n\n$notice\n\n$teamUserLine\n进度如何？');
      expect(prompt.kind, LeaderPromptKind.withPreface);
      expect(prompt.body, '进度如何？');
      expect(prompt.notices, 2);
      expect(prompt.label, '附带角色说明更新与 2 条成员进展');
      // 第一次的團隊說明裡帶著統籌的角色說明。
      final first = leaderPrompt('$teamBriefingHead说明\n$teamRoleHead\n负责拆分\n\n$teamUserLine\n请拆分任务');
      expect(first.label, '附带团队说明与角色说明');
      expect(first.body, '请拆分任务');
    });

    test('角色说明更新与通知、没有你的字：画成「团队通知」一列并注明附带的角色说明', () {
      for (final head in [teamRoleUpdatedHead, '【角色说明已更新】']) {
        final prompt = leaderPrompt('$head\n负责验收\n\n$notice');
        expect(prompt.kind, LeaderPromptKind.notice, reason: head);
        expect(prompt.body, '');
        expect(prompt.label, '团队通知 · 2 条成员进展 · 附带角色说明更新');
      }
      // 從頁面喚醒的統籌：團隊說明接著通知（沒有「以下是用户的消息：」）。
      expect(leaderPrompt('$teamBriefingHead说明\n$notice').label, '团队通知 · 2 条成员进展 · 附带团队说明');
    });

    test('只有角色说明：拆开送出的前面几则', () {
      for (final head in [teamRoleHead, teamRoleUpdatedHead, '【角色说明】']) {
        final prompt = leaderPrompt('$head\n很长的角色说明');
        expect(prompt.kind, LeaderPromptKind.preface, reason: head);
        expect(prompt.body, '');
      }
      expect(leaderPrompt('$teamRoleHead\n负责验收\n\n$teamUserLine').label, '附带角色说明');
    });

    test('统筹只认「以下是用户的消息：」（成员的「以下是本次的消息：」不是切点）；以后新加的「【Tap-Code 」开头照样认', () {
      final member = leaderPrompt('$teamRoleUpdatedHead\n负责后端\n\n以下是本次的消息：\n任务一');
      expect(member.kind, LeaderPromptKind.preface);
      expect(member.body, '');
      final future = leaderPrompt('【Tap-Code 新的说明】一段说明\n\n$teamUserLine\n你好');
      expect(future.kind, LeaderPromptKind.withPreface);
      expect(future.body, '你好');
      expect(future.label, '附带团队通知');
      // 不是開頭的「【角色说明】」不算。
      expect(leaderPrompt('请看【角色说明】这一段').kind, LeaderPromptKind.plain);
    });

    test('拆不出时整段当你的字，不丢字', () {
      const text = '引用：【Tap-Code 团队通知】在中间';
      expect(leaderPrompt(text).body, text);
    });

    test('统筹默认（allowMemberLine: false）识别新标头的小标、轮次导览与附带说明列，并忽略成员分隔行', () {
      const firstRules =
          '$teamBriefingHead你是团队「甲」的统筹。\n\n$teamRulesHead\n以下规则已写入成员的角色说明\n- 不要推送\n\n$teamRoleHead\n负责验收\n\n$teamUserLine\n请拆分任务';
      final p1 = leaderPrompt(firstRules);
      expect(p1.kind, LeaderPromptKind.withPreface);
      expect(p1.body, '请拆分任务');
      expect(p1.label, '附带团队说明、团队规则与角色说明');
      expect(leaderRailText(firstRules), '请拆分任务');
      expect(
        [for (final i in teamNoticeItems(p1.preface!)) (i.kind, i.result)],
        [('briefing', '团队说明'), ('rules', '团队规则'), ('role', '角色说明')],
      );

      const rulesWithMsg = '$teamRulesUpdatedHead\n- 不要推送\n\n$teamUserLine\n你好';
      final p2 = leaderPrompt(rulesWithMsg);
      expect((p2.kind, p2.body, p2.label), (LeaderPromptKind.withPreface, '你好', '附带团队规则更新'));
      expect(leaderRailText(rulesWithMsg), '你好');
      expect([for (final i in teamNoticeItems(p2.preface!)) (i.kind, i.result)], [('rules_updated', '团队规则已更新')]);

      const rulesOnly = '$teamRulesUpdatedHead\n- 不要推送\n\n$teamUserLine';
      final p3 = leaderPrompt(rulesOnly);
      expect((p3.kind, p3.label), (LeaderPromptKind.preface, '附带团队规则更新'));
      expect(leaderRailText(rulesOnly), '附带团队规则更新');
      expect([for (final i in teamNoticeItems(p3.preface!)) (i.kind, i.result)], [('rules_updated', '团队规则已更新')]);

      const priv = '$teamPrivateReviewHead\n请回答';
      final p4 = leaderPrompt(priv);
      expect((p4.kind, p4.label), (LeaderPromptKind.preface, '附带私人工作评价'));
      expect(leaderRailText(priv), '附带私人工作评价');
      expect([for (final i in teamNoticeItems(p4.preface!)) (i.kind, i.result)], [('private_review', '私人工作评价')]);

      // 統籌預設 teamNoticeItems 不走成員分隔行：成員結論裡貼到「以下是本次的消息：」＋驗證結果時不會把整張通知卡改成驗證結果。
      const leaderWithMemberQuote =
          '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
          '1. 「后端开发」完成了 T01 的一轮工作\n'
          '   结论：原文含 $teamMemberLine\n$teamVerifyHead后端测试 · 通过 · 用时 1 分钟';
      final leaderItems = teamNoticeItems(leaderWithMemberQuote);
      expect(leaderItems.single.kind, isNot('verify'));
      expect(leaderItems.single.member, '后端开发');
      final memberItems = teamNoticeItems(
        '$teamRoleUpdatedHead\n负责后端\n\n$teamMemberLine\n$teamVerifyHead后端测试 · 通过 · 用时 1 分钟',
        allowMemberLine: true,
      );
      expect(memberItems.last.kind, 'verify');
    });

    test('成员会话识别团队规则、资源提醒、私人评价与「以下是本次的消息：」分隔行，strictSystem 避免误收不确定文本', () {
      final first = leaderPrompt(
        '$teamRulesHead\n- 不要发起验证\n\n$teamRoleHead\n负责前端\n\n$teamMemberLine\n[团队任务 T01] 实现登录',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect(first.kind, LeaderPromptKind.withPreface);
      expect(first.body, '[团队任务 T01] 实现登录');
      expect((first.rules, first.role, first.label), (true, true, '附带团队规则与角色说明'));

      // 成員分隔行＋純圖片（正文為空）仍屬使用者訊息（withPreface）。
      final imageOnly = leaderPrompt(
        '$teamRoleHead\n负责前端\n\n$teamMemberLine\n',
        hasImages: true,
        allowMemberLine: true,
        strictSystem: true,
      );
      expect((imageOnly.kind, imageOnly.body), (LeaderPromptKind.withPreface, ''));

      final updatedBoth = leaderPrompt(
        '$teamRulesUpdatedHead\n- 严禁推送\n\n$teamRoleUpdatedHead\n负责前端与测试\n\n$teamMemberLine',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect(updatedBoth.kind, LeaderPromptKind.preface);
      expect(updatedBoth.standaloneTitle, '团队规则已更新与角色说明已更新');
      expect(updatedBoth.label, '附带团队规则更新与角色说明更新');
      expect(
        [for (final i in teamNoticeItems(updatedBoth.preface!, allowMemberLine: true)) (i.kind, i.result)],
        [('rules_updated', '团队规则已更新'), ('role_updated', '角色说明已更新')],
      );

      final roleOnly = leaderPrompt(
        '$teamRoleUpdatedHead\n新角色说明\n\n$teamMemberLine',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect((roleOnly.kind, roleOnly.standaloneTitle), (LeaderPromptKind.preface, '角色说明已更新'));

      final rulesOnly = leaderPrompt(
        '$teamRulesUpdatedHead\n- 不要推送\n\n$teamMemberLine',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect((rulesOnly.kind, rulesOnly.standaloneTitle), (LeaderPromptKind.preface, '团队规则已更新'));

      final resource = leaderPrompt(
        '$teamResourceHead本会话有 2 个进程超过内存上限（2 GB），已被系统结束。编译、测试与预览请放到编译机执行。',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect((resource.kind, resource.resource, resource.standaloneTitle), (LeaderPromptKind.preface, true, '资源提醒'));
      expect(teamNoticeItems(resource.preface!, allowMemberLine: true).single.tone, TeamNoticeTone.failed);

      final resource2 = leaderPrompt(
        '$teamResourceHead所有成员合计内存已达上限（6 GB），本会话有 1 个进程被系统结束。编译、测试与预览请放到编译机执行。',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect(resource2.kind, LeaderPromptKind.preface);

      final resource3 = leaderPrompt(
        '$teamResourceHead本会话有 3 个进程因内存上限被系统结束（其中 1 个超过单成员上限 2 GB，2 个因成员合计达到上限 6 GB）。编译、测试与预览请放到编译机执行。',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect(resource3.kind, LeaderPromptKind.preface);

      final continuedMid = leaderPrompt(
        '$teamContinuedHead${'规则说明条目内容。\n' * 800}',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect(
        (continuedMid.kind, continuedMid.continued, continuedMid.standaloneTitle),
        (LeaderPromptKind.preface, true, '附加内容（续）'),
      );
      // 續段內含角色說明標頭且以分隔行結尾時，標題仍寫「附加内容（续）」。
      final continuedWithRole = leaderPrompt(
        '$teamContinuedHead…后半段\n\n$teamRoleHead\n负责后端\n\n$teamMemberLine',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect((continuedWithRole.kind, continuedWithRole.standaloneTitle), (LeaderPromptKind.preface, '附加内容（续）'));

      final privateLast = leaderPrompt(
        '$teamPrivateReviewHead -1734567\n最后一段\n"\$TAP_CODE_SERVER" team review-reflect --receipt -1734567',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect(
        (privateLast.kind, privateLast.privateReview, privateLast.standaloneTitle),
        (LeaderPromptKind.preface, true, '私人工作评价'),
      );
      final privateLastSpaces = leaderPrompt(
        '$teamPrivateReviewHead -1734567 最后一段 "\$TAP_CODE_SERVER" team review-reflect --receipt -1734567',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect(privateLastSpaces.kind, LeaderPromptKind.preface);
      final privateLongChunk = leaderPrompt(
        '$teamPrivateReviewHead\n${'评价详情内容。\n' * 1000}',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect(privateLongChunk.kind, LeaderPromptKind.preface);

      final realHandoff = leaderPrompt(
        '$teamHandoffHead团队：甲 | 方向：去程（休假交接） (outbound) | 分段：1/2]\n交接正文',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect(realHandoff.kind, LeaderPromptKind.handoff);

      final verifyFailTail = leaderPrompt(
        '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟\n\n```text\nerror\n```\n\n日志：`/var/lib/tap-code/verify/x.log`',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect(verifyFailTail.kind, LeaderPromptKind.notice);
      final verifyFailFlattened = leaderPrompt(
        '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟 ```text error ``` 日志：`/var/lib/tap-code/verify/x.log`',
        allowMemberLine: true,
        strictSystem: true,
      );
      expect(verifyFailFlattened.kind, LeaderPromptKind.notice);

      // strictSystem：不確定或使用者貼上系統原文再追問的五種形狀一律維持 plain，不誤收成系統卡片。
      for (final userText in const [
        '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟\n这条是什么意思？',
        '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟\n请看日志：/var/lib/tap-code/verify/x.log',
        '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟\n\n日志：/var/lib/tap-code/verify/x.log',
        '$teamRoleUpdatedHead这个标题是怎么来的？',
        '$teamRulesUpdatedHead规则怎么关？',
        '$teamResourceHead内存上限怎么调？',
        '$teamResourceHead本会话有 2 个进程超过内存上限（2 GB），已被系统结束。编译、测试与预览请放到编译机执行。\n这是什么意思？',
        '$teamContinuedHead这个开头是什么意思？',
        '$teamPrivateReviewHead\n这是谁发的？',
        '$teamHandoffHead团队：甲]这是什么？',
        '【Tap-Code 新的说明】一些内容',
      ]) {
        final p = leaderPrompt(userText, allowMemberLine: true, strictSystem: true);
        expect(p.kind, LeaderPromptKind.plain, reason: userText);
        expect(p.body, userText, reason: userText);
      }

      // queueBrief 剝除統籌與成員分隔行前言，但不誤剝不確定的使用者提問。
      expect(queueBrief('$teamRoleHead\n负责前端\n\n$teamMemberLine\n请处理登录页'), '请处理登录页');
      expect(queueBrief('$teamRoleUpdatedHead这个标题是怎么来的？'), '$teamRoleUpdatedHead这个标题是怎么来的？');
    });
  });

  group('验证结果、拆条照事件、休假与评价请求、续段', () {
    test('验证结果以「【Tap-Code 验证结果】」开头：整则画成卡片，通过、失败、已中断各有样式，日志只在原文', () {
      const failed = '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟\n1. error: 断言失败\n2. 第二行\n日志：/var/lib/tap-code/verify/x.log';
      final prompt = leaderPrompt(failed);
      expect(prompt.kind, LeaderPromptKind.notice);
      expect(prompt.label, '验证结果 · 后端测试 · 失败');
      expect(leaderRailText(failed), '验证结果 · 后端测试 · 失败');
      final items = teamNoticeItems(failed);
      expect(
        [for (final item in items) (item.result, item.detail, item.tone)],
        [('验证失败', '后端测试 · 用时 4 分钟', TeamNoticeTone.failed)],
      );
      expect(teamNoticeItems('$teamVerifyHead前端 · 通过 · 用时 2 分钟').single.tone, TeamNoticeTone.passed);
      expect(teamNoticeItems('$teamVerifyHead前端 · 已中断 · 用时 1 分钟').single.tone, TeamNoticeTone.stopped);
      // 團隊說明之後接著驗證結果（第一次送給它時）：整則都是 Tap-Code 送的，不畫成泡泡。
      final briefed = leaderPrompt('$teamBriefingHead说明\n\n$teamUserLine\n$teamVerifyHead前端 · 通过 · 用时 2 分钟');
      expect((briefed.kind, briefed.body), (LeaderPromptKind.notice, ''));
      // 團隊通知裡彙總的「[验证结果] …」照舊認得。
      expect(teamNoticeItems('$teamNoticeHead成员有新的进展：\n1. [验证结果] 后端测试 · 通过 · 用时 4 分钟\n接下来：').single.result, '验证通过');
    });

    test('结论里写了「接下来：」：照最后一个算，成员、任务对得上，不把甲的结论算到乙身上', () {
      const text =
          '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
          '1. 「甲」完成了任务 T01「接口」的一轮工作。结论：先做 X，接下来：做 Y\n'
          '   验收通过：tap team report --task T01 --status done\n'
          '2. 「乙」完成了任务 T02「页面」的一轮工作。结论：页面已改\n'
          '接下来：\n- 检查结果';
      final items = teamNoticeItems(
        text,
        entries: const [
          {'sessionId': 's_a', 'member': '甲', 'taskId': 'task_1', 'taskCode': 'T01', 'kind': 'turn'},
          {'sessionId': 's_b', 'member': '乙', 'taskId': 'task_2', 'taskCode': 'T02', 'kind': 'turn'},
        ],
      );
      expect(
        [for (final item in items) (item.member, item.sessionId, item.detail)],
        [('甲', 's_a', '先做 X，接下来：做 Y'), ('乙', 's_b', '页面已改')],
      );
      expect(leaderPrompt(text).label, '团队通知 · 2 条成员进展');
    });

    test('只有一条通知、结论是「1. 加接口 2. 加测试」：有换行时只认行首的编号，条数照事件', () {
      const text =
          '$teamNoticeHead成员有新的进展：\n'
          '1. 「甲」完成了任务 T01的一轮工作。结论：1. 加接口 2. 加测试\n'
          '接下来：\n- 检查结果';
      expect(leaderPrompt(text).label, '团队通知 · 1 条成员进展');
      final items = teamNoticeItems(
        text,
        entries: const [
          {'sessionId': 's_a', 'member': '甲', 'taskId': 'task_1', 'taskCode': 'T01', 'kind': 'turn'},
        ],
      );
      expect([for (final item in items) (item.member, item.result, item.detail)], [('甲', '完成一轮工作', '1. 加接口 2. 加测试')]);
      // 事件比原文多（原文只列最後幾條）：多的照事件寫，不錯配。
      final more = teamNoticeItems(
        text,
        entries: const [
          {'sessionId': 's_b', 'member': '乙', 'taskCode': 'T00', 'kind': 'ended'},
          {'sessionId': 's_a', 'member': '甲', 'taskCode': 'T01', 'kind': 'turn'},
        ],
      );
      expect([for (final item in more) (item.member, item.result)], [('乙', '会话已结束，任务已暂停'), ('甲', '完成一轮工作')]);
      expect(more.last.detail, '1. 加接口 2. 加测试');
    });

    test('休假与销假：各有一列，写回归时间与搁置、恢复的任务', () {
      const text =
          '$teamNoticeHead成员有新的进展：\n'
          '1. 成员「后端开发」休假中（至 2026-12-05T10:00:00Z 回归）。以下已排队任务已搁置，可转派其他成员：T03。\n'
          '2. 成员「前端开发」已销假（到期），已恢复可分派状态。\n'
          '接下来：';
      final items = teamNoticeItems(
        text,
        entries: const [
          {'sessionId': 's_be', 'member': '后端开发', 'kind': 'vacation_started'},
          {'sessionId': 's_fe', 'member': '前端开发', 'kind': 'vacation_ended'},
        ],
        // 回歸時間照本機時區寫（這裡固定成 UTC+8，現在是 12 月 3 日）。
        utcOffset: const Duration(hours: 8),
        nowLocal: DateTime.utc(2026, 12, 3, 20),
      );
      expect(
        [for (final item in items) (item.member, item.result, item.tone)],
        [('后端开发', '开始休假', TeamNoticeTone.away), ('前端开发', '已销假', TeamNoticeTone.back)],
      );
      expect(items.first.detail, '休假中（至 12-05 18:00 回归）。以下已排队任务已搁置，可转派其他成员：T03。');
      expect(items.last.detail, '（到期），已恢复可分派状态。');
      // 沒有事件時照原文認。
      expect([for (final item in teamNoticeItems(text)) item.kind], ['vacation_started', 'vacation_ended']);
    });

    test('评价请求：一位成员一列，写任务数；续段标「（续）」；「最新结论」里的编号不拆出多余的列', () {
      const first =
          '$teamNoticeHead用户请求评价成员（请求 ID：r1）。\n'
          '成员「后端开发」（会话 ID：s_be）：\n'
          '- T01 接口：已完成；送达 12-03 10:00；结束 12-03 11:00；重试 0 次；转派 0 次；最新结论：1. 加接口 2. 加测试\n'
          '- T02 测试：进行中；送达 12-03 11:00；结束 —；重试 0 次；转派 0 次；最新结论：暂无\n'
          '成员「前端开发」（会话 ID：s_fe）：\n'
          '- 上次评价后没有新增或更新的任务。\n'
          '请按成员的近期工作逐一提交，仅供用户查看。命令：\ntap team review --to …';
      final prompt = leaderPrompt(first);
      expect((prompt.kind, prompt.label, prompt.notices), (LeaderPromptKind.notice, '评价请求 · 2 位成员', 0));
      final items = teamNoticeItems(first);
      expect(
        [for (final item in items) (item.member, item.sessionId, item.result, item.detail, item.tone)],
        [
          ('后端开发', 's_be', '请统筹评价', '2 项任务', TeamNoticeTone.review),
          ('前端开发', 's_fe', '请统筹评价', '上次评价后没有新的任务', TeamNoticeTone.review),
        ],
      );
      const more =
          '$teamNoticeHead用户请求评价成员（请求 ID：r1）。\n（续）\n'
          '成员「后端开发」（会话 ID：s_be）：\n'
          '- T03 文档：已完成；最新结论：完成';
      expect(leaderPrompt(more).label, '评价请求 · 1 位成员（续）');
      expect(teamNoticeItems(more).single.detail, '1 项任务');
      // 換行在紀錄裡變成空白時照樣數得出任務。
      final flat = teamNoticeItems(first.replaceAll('\n', ' '));
      expect([for (final item in flat) item.detail], ['2 项任务', '上次评价后没有新的任务']);
    });

    test('附加内容的续段以「【Tap-Code 附加内容（续）】」开头：不画成你的泡泡', () {
      final prompt = leaderPrompt('$teamContinuedHead……团队说明的后半段');
      expect(prompt.kind, LeaderPromptKind.preface);
      expect(prompt.label, '附带内容（续）');
      // 續段裡接著通知（說明很長、通知在後半）時照通知認。
      final notice = leaderPrompt(
        '$teamContinuedHead……\n$teamNoticeHead成员有新的进展：\n1. 「甲」完成了 T01 的一轮工作\n\n$teamUserLine\n好',
      );
      expect((notice.kind, notice.body, notice.notices), (LeaderPromptKind.withPreface, '好', 1));
    });
  });

  group('你的字不被吞、旧纪录不误认休假、条数照事件', () {
    test('说明或暂存的通知之后，你贴上的通知原文、打的「【角色说明】」仍是你的消息', () {
      const pasted = '$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作\n这条是什么意思？';
      final notice = leaderPrompt('$teamBriefingHead说明\n\n$teamUserLine\n$pasted');
      expect((notice.kind, notice.body), (LeaderPromptKind.withPreface, pasted));
      final role = leaderPrompt('$teamNoticeHead成员有新的进展：\n1. 「甲」完成了 T01 的一轮工作\n\n$teamUserLine\n【角色说明】负责验收，这样写对吗？');
      expect((role.kind, role.body), (LeaderPromptKind.withPreface, '【角色说明】负责验收，这样写对吗？'));
      // 只有驗證結果接在這一行後面時整則是 Tap-Code 送的；跟你送出的訊息一樣時照你的字。
      const verify = '$teamBriefingHead说明\n\n$teamUserLine\n$teamVerifyHead后端测试 · 失败 · 用时 4 分钟';
      expect(leaderPrompt(verify).kind, LeaderPromptKind.notice);
      final typed = leaderPrompt(verify, typed: (body) => body.startsWith(teamVerifyHead));
      expect((typed.kind, typed.body), (LeaderPromptKind.withPreface, '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟'));
    });

    test('没有事件的旧纪录：任务标题写到「休假」的一轮工作仍是一轮工作，只认后端的休假写法', () {
      final items = teamNoticeItems(
        '$teamNoticeHead成员有新的进展：\n1. 「前端」完成了任务 T80「成员休假前端」的一轮工作。结论：已完成\n'
        '2. 成员「后端」休假中（需手动销假）。\n3. 成员「测试」已销假（到期），已恢复可分派状态。\n接下来：',
      );
      expect([for (final item in items) item.kind], ['turn', 'vacation_started', 'vacation_ended']);
      expect(items.first.result, '完成一轮工作');
    });

    test('条数：角色说明里的编号、换行变空白后结论里的「1. 2.」都不多算；有事件时照事件', () {
      const role = '$teamNoticeHead成员有新的进展：\n1. 「统筹」的角色说明已更新\n职责：\n2. 验收每一项任务\n3. 分派返工\n接下来：\n\n$teamUserLine\n好';
      final prompt = leaderPrompt(role);
      expect((prompt.notices, prompt.label), (1, '附带 1 条成员进展'));
      expect(teamNoticeItems(role), hasLength(1));
      const flat = '$teamNoticeHead成员有新的进展： 1. 「甲」完成了任务 T01的一轮工作。结论：1. 加接口 2. 加测试 接下来： - 检查结果';
      expect(leaderPrompt(flat).notices, 1);
      // 有事件時照事件的條數（由頁面傳進來）。
      expect(leaderPrompt(flat).withNotices(2).label, '团队通知 · 2 条成员进展');
    });

    test('成员结论里写到「【Tap-Code 验证结果】」（换行变空白）：整张仍是团队通知，不是验证结果', () {
      const text = '$teamNoticeHead成员有新的进展： 1. 「甲」完成了任务 T01的一轮工作。结论：日志里有 $teamVerifyHead后端测试 · 失败 · 用时 4 分钟 接下来：';
      final prompt = leaderPrompt(text);
      expect((prompt.verify, prompt.label), (null, '团队通知 · 1 条成员进展'));
      expect([for (final item in teamNoticeItems(text)) item.kind], ['turn']);
    });
  });

  group('休假排第一，轮次导览认得你打的字', () {
    test('没有事件的旧纪录：休假那一行搁置的任务标题写到「受阻」「的一轮工作」时仍认成休假', () {
      final items = teamNoticeItems(
        '$teamNoticeHead成员有新的进展：\n'
        '1. 成员「后端」休假中（需手动销假）。以下已排队任务已搁置，可转派其他成员：T05「处理受阻的接口」、T06「补完的一轮工作」。\n'
        '2. 成员「测试」已销假（到期），已恢复可分派状态。原队列中剩余的任务将自动恢复送达：T07「已取消的任务重跑」、T08「已停止的会话」。\n'
        '接下来：',
      );
      expect([for (final item in items) item.kind], ['vacation_started', 'vacation_ended']);
      expect([for (final item in items) item.tone], [TeamNoticeTone.away, TeamNoticeTone.back]);
    });

    test('轮次导览：你自己打的「【Tap-Code 」开头的消息照你的字写；有事件时条数照事件', () {
      const pasted = '$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作\n这条是什么意思？';
      expect(leaderRailText(pasted), '团队通知 · 1 条成员进展');
      expect(leaderRailText(pasted, typed: (body) => body == pasted), pasted);
      const notice = '$teamNoticeHead成员有新的进展： 1. 「甲」完成了任务 T01的一轮工作。结论：1. 加接口 2. 加测试 接下来：';
      expect(leaderRailLabel(leaderPrompt(notice).withNotices(2), notice), '团队通知 · 2 条成员进展');
    });
  });

  test('teamNoticeEvent：60 秒内最近的一则单独送出的通知', () {
    final events = [
      _ev(1, 'system', {'text': '通知 1', 'notice': true, 'withMessage': false}, at: 10000),
      _ev(2, 'system', {'text': '通知 2', 'notice': true, 'withMessage': false}, at: 50000),
      _ev(3, 'system', {'text': '跟消息一起', 'notice': true, 'withMessage': true}, at: 55000),
      _ev(4, 'system', {'text': '普通提示'}, at: 56000),
    ];
    expect(teamNoticeEvent(events, 58000)?.seq, 2);
    expect(teamNoticeEvent(events, 40000)?.seq, 1);
    expect(teamNoticeEvent(events, 200000), isNull);
    // 後端給了送出時間時照它對。
    final delivered = [
      _ev(1, 'system', {'text': '通知', 'notice': true, 'deliveredAt': 90000}, at: 10000),
    ];
    expect(teamNoticeEvent(delivered, 95000)?.seq, 1);
  });

  group('teamNoticeItems（团队通知卡片的每一列）', () {
    const notice =
        '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
        '1. 「后端开发」完成了任务 T01「补全 teams 接口」的一轮工作（改动 3 个文件）。结论：单测全部通过\n'
        '   验收通过：tap team report --task T01 --status done --summary "验收结论"\n'
        '2. [验证结果] 后端测试 · 失败 · 用时 4 分钟\n'
        '3. 「前端开发」报告任务 T03受阻：缺少设计稿\n'
        '接下来：\n- 检查结果\n- 查看全部成员与任务：tap team status';

    test('照事件的 entries 补上成员、任务与种类，原文拆出结果与结论，去掉验收命令', () {
      final items = teamNoticeItems(
        notice,
        entries: const [
          {'sessionId': 's_be', 'member': '后端开发', 'taskId': 'task_1', 'taskCode': 'T01', 'kind': 'turn'},
          {'sessionId': 's_qa', 'member': '审查验证', 'taskId': null, 'taskCode': null, 'kind': 'verify'},
          {'sessionId': 's_fe', 'member': '前端开发', 'taskId': 'task_3', 'taskCode': 'T03', 'kind': 'blocked'},
        ],
      );
      expect([for (final item in items) item.kind], ['turn', 'verify', 'blocked']);
      expect([for (final item in items) item.member], ['后端开发', '审查验证', '前端开发']);
      expect([for (final item in items) item.result], ['完成一轮工作', '验证失败', '报告受阻']);
      expect([for (final item in items) item.detail], ['单测全部通过', '后端测试 · 用时 4 分钟', '缺少设计稿']);
      expect(
        [for (final item in items) item.tone],
        [TeamNoticeTone.done, TeamNoticeTone.failed, TeamNoticeTone.failed],
      );
      expect(items.first.taskTitle, '补全 teams 接口');
      expect(items.first.taskId, 'task_1');
      expect(items.last.sessionId, 's_fe');
    });

    test('没有事件时照原文认种类、成员与任务；换行在纪录里变成空白时照样拆开', () {
      final items = teamNoticeItems(notice.replaceAll('\n', ' '));
      expect([for (final item in items) item.kind], ['turn', 'verify', 'blocked']);
      expect([for (final item in items) item.member], ['后端开发', '', '前端开发']);
      expect([for (final item in items) item.taskCode], ['T01', null, 'T03']);
      expect(items.first.detail, '单测全部通过');
      expect(items[1].result, '验证失败');
    });

    test('原文只列最后几条时：条数照事件，原文只用来找每一条的结论', () {
      final items = teamNoticeItems(
        '$teamNoticeHead成员有新的进展：\n1. [验证结果] Flutter 整套测试 · 通过 · 用时 5 分钟\n（另有 1 条较早的进展未列出，可用 team status 查看）\n接下来：',
        entries: const [
          {'member': '后端开发', 'taskCode': 'T01', 'kind': 'turn'},
          {'member': '前端开发', 'kind': 'verify'},
        ],
      );
      expect(
        [for (final item in items) (item.member, item.result, item.tone)],
        [('后端开发', '完成一轮工作', TeamNoticeTone.done), ('前端开发', '验证通过', TeamNoticeTone.passed)],
      );
      expect(items.first.detail, isNull);
      expect(items.last.detail, 'Flutter 整套测试 · 用时 5 分钟');
    });

    test('附带的团队说明与角色说明各写一条，排在进展前面；没有编号的原文照事件写', () {
      final preface = teamNoticeItems('$teamBriefingHead说明\n$teamRoleUpdatedHead\n新的角色\n\n$notice\n\n$teamUserLine');
      expect([for (final item in preface) item.result].take(2), ['团队说明', '角色说明已更新']);
      expect(preface, hasLength(5));
      expect([for (final item in teamNoticeItems('$teamRoleHead说明')) item.kind], ['role']);
      // 通知裡已經有角色說明更新的那一條：開頭的不再另列，那一條的補充是新的內容。
      final role = teamNoticeItems(
        '$teamRoleUpdatedHead\n负责验收\n\n$teamNoticeHead成员有新的进展：\n1. 「统筹」的角色说明已更新\n负责验收\n接下来：\n\n$teamUserLine',
        entries: const [
          {'member': '统筹', 'kind': 'role_updated'},
        ],
      );
      expect([for (final item in role) (item.member, item.result, item.detail)], [('统筹', '角色说明已更新', '负责验收')]);
      expect([for (final item in teamNoticeItems('【角色说明已更新】旧的开头')) item.kind], ['role_updated']);
      // 改名那一條寫「已更名」，說明寫原名稱（卡片的名稱已是新名稱，不重複）。
      final renamed = teamNoticeItems(
        '$teamNoticeHead成员有新的进展：\n1. 成员「前端」已更名为「界面开发」，分派时使用新名称。\n接下来：\n\n$teamUserLine\n继续',
        entries: const [
          {'member': '界面开发', 'kind': 'renamed', 'detail': '前端'},
        ],
      );
      expect([for (final item in renamed) (item.member, item.result, item.detail)], [('界面开发', '已更名', '原名称：前端')]);
      final fromEvent = teamNoticeItems(
        '$teamNoticeHead成员有新的进展',
        entries: const [
          {'member': '后端开发', 'taskCode': 'T01', 'kind': 'ended'},
          'not a map',
        ],
      );
      expect(
        [for (final item in fromEvent) (item.member, item.taskCode, item.result)],
        [('后端开发', 'T01', '会话已结束，任务已暂停')],
      );
    });
  });

  group('retargetUploads', () {
    const upload = (
      relative: '.tap-code/uploads/shot-1a2b3c.png',
      absolute: '/srv/app/.tap-code/uploads/shot-1a2b3c.png',
    );

    test('Claude Code 的根目录成员用 @相对路径，工作树成员用 @绝对路径', () {
      const draft = '看这张图 @.tap-code/uploads/shot-1a2b3c.png 哪里不对';
      expect(retargetUploads(draft, [upload], agent: 'claude', worktree: false), draft);
      expect(
        retargetUploads(draft, [upload], agent: 'claude', worktree: true),
        '看这张图 @/srv/app/.tap-code/uploads/shot-1a2b3c.png 哪里不对',
      );
    });

    test('换回根目录成员与其他 CLI：绝对路径换回相对路径，不重复换', () {
      const draft = '图：@/srv/app/.tap-code/uploads/shot-1a2b3c.png，再看一次 @/srv/app/.tap-code/uploads/shot-1a2b3c.png';
      expect(
        retargetUploads(draft, [upload], agent: 'claude', worktree: false),
        '图：@.tap-code/uploads/shot-1a2b3c.png，再看一次 @.tap-code/uploads/shot-1a2b3c.png',
      );
      expect(
        retargetUploads(draft, [upload], agent: 'codex', worktree: false),
        '图：.tap-code/uploads/shot-1a2b3c.png，再看一次 .tap-code/uploads/shot-1a2b3c.png',
      );
    });

    test('不认得的路径与路径的一部分不动', () {
      const draft = 'docs/.tap-code/uploads/shot-1a2b3c.png 与 @.tap-code/uploads/other-9f9f9f.png';
      expect(retargetUploads(draft, [upload], agent: 'claude', worktree: true), draft);
    });
  });

  group('统筹页的「对话」是每一轮，「团队动态」只留卡片（splitLeaderRounds）', () {
    UserItem user(String key, String text, {int? at}) => UserItem(key: key, text: text, at: at);
    AssistantItem reply(String key) => AssistantItem(key: key, text: '已处理。');
    TurnItem done(String key) => TurnItem(key: key, ms: 1000);
    LeaderTab? tabOf(UserItem item) => leaderTabOf(leaderPrompt(item.text));
    List<String> keys(List<Item> items) => [for (final item in items) item.key];

    test('「对话」照原本的顺序是整条时间轴；进展、验证、评价请求、休假的通知是「团队动态」的卡片，不带统筹的回复', () {
      final items = <Item>[
        user('u1', '请拆分任务', at: 1000),
        reply('a1'),
        done('t1'),
        user('u2', '$teamBriefingHead你是统筹。\n\n$teamUserLine\n先做登录页', at: 2000),
        reply('a2'),
        done('t2'),
        user('n1', '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「后端开发」完成了 T01 的一轮工作', at: 3000),
        reply('b1'),
        done('s1'),
        user('n2', '$teamVerifyHead后端测试 · 通过 · 用时 4 分钟', at: 4000),
        reply('b2'),
        done('s2'),
        user('n3', '$teamNoticeHead用户请求评价成员（请求 ID：r1）。\n成员「后端开发」（会话 ID：s_be）：请评价', at: 5000),
        reply('b3'),
        done('s3'),
        user('n4', '$teamNoticeHead成员有新的进展：\n1. 成员「后端开发」休假中（至 2026-12-05T10:00:00Z 回归）。', at: 6000),
        reply('b4'),
        done('s4'),
        // 舊紀錄：通知與你的訊息合在同一則（「以下是用户的消息：」之後是你的字），照你的訊息留在「对话」。
        user('u3', '$teamNoticeHead成员有新的进展：\n1. 「前端开发」完成了 T02 的一轮工作\n\n$teamUserLine\n先合并分支', at: 7000),
        reply('a3'),
        done('t3'),
      ];
      final rounds = splitLeaderRounds(items, tabOf);
      expect(rounds.chat, same(items), reason: '「对话」用同一份清单，收尾的快取照样用得上');
      expect(keys(rounds.team), ['n1', 'n2', 'n3', 'n4']);
      expect(rounds.cards, {'n1', 'n2', 'n3', 'n4'});
      expect(rounds.isCard('n2'), isTrue);
      expect(rounds.isCard('u3'), isFalse);
      expect(rounds.teamTimes, [3000, 4000, 5000, 6000]);
      expect(rounds.of(LeaderTab.team), same(rounds.team));
      expect(rounds.of(LeaderTab.chat), same(rounds.chat));
      // 跨分頁跳轉：通知卡片與成員卡片在「团队动态」，統籌的回覆（含處理通知的那幾輪）與你的訊息在「对话」。
      expect(rounds.tabOf('a2'), LeaderTab.chat);
      expect(rounds.tabOf('b3'), LeaderTab.chat);
      expect(rounds.tabOf('n3'), LeaderTab.team);
      expect(rounds.tabOf('u3'), LeaderTab.chat);
      expect(rounds.tabOf('insert:card:s_be:task_1'), LeaderTab.team);
      expect(rounds.tabOf('missing'), isNull);
    });

    test('只有说明的跟着下一轮：接着你的消息时留在「对话」，接着通知时一起成为卡片；说明送到一半时先算卡片', () {
      final items = <Item>[
        user('p1', '$teamBriefingHead很长的说明', at: 1000),
        reply('a0'),
        done('t0'),
        user('u1', '$teamBriefingHead说明的后半段\n\n$teamUserLine\n请拆分任务', at: 1100),
        reply('a1'),
        done('t1'),
        user('p2', '$teamBriefingHead说明', at: 2000),
        reply('a2'),
        done('t2'),
        user('n1', '$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作', at: 2100),
        reply('b1'),
      ];
      final rounds = splitLeaderRounds(items, tabOf);
      expect(keys(rounds.chat), keys(items));
      expect(keys(rounds.team), ['p2', 'n1']);
      expect(rounds.teamTimes, [2000, 2100]);
      expect(rounds.tabOf('a2'), LeaderTab.chat);
      expect(rounds.tabOf('b1'), LeaderTab.chat);
      // 說明送到一半（後面還沒有下一輪）：先算「团队动态」的卡片。
      final half = splitLeaderRounds([...items.take(3)], tabOf);
      expect(keys(half.team), ['p1']);
      expect(keys(half.chat), ['p1', 'a0', 't0']);
    });

    test('你的那一轮中途插入的通知也是卡片；插入的你的消息、你自己打的「【Tap-Code 」开头的字、斜杠命令都不是', () {
      const pasted = '$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作\n这条是什么意思？';
      final items = <Item>[
        user('n1', '$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作', at: 1000),
        StepsItem(key: 'w1', steps: const []),
        // 工作中插入的訊息（前面是步驟）：算在這一輪裡，是你的訊息，不是卡片。
        user('i1', '先停一下', at: 1100),
        reply('b1'),
        done('s1'),
        user('u2', pasted, at: 2000),
        StepsItem(key: 'w2', steps: const []),
        // 你的那一輪做到一半，Tap-Code 插入的進展通知：照樣是「团队动态」的卡片，「对话」裡寫小字。
        user('n2', '$teamNoticeHead成员有新的进展：\n1. 「前端开发」完成了 T02 的一轮工作', at: 2100),
        reply('a2'),
        done('t2'),
        CommandItem(key: 'c1', name: '/compact', at: 3000),
        done('t3'),
      ];
      final typed = {pasted};
      final rounds = splitLeaderRounds(
        items,
        (item) => typed.contains(item.text) ? LeaderTab.chat : leaderTabOf(leaderPrompt(item.text)),
      );
      expect(rounds.chat, same(items));
      expect(keys(rounds.team), ['n1', 'n2']);
      expect(rounds.teamTimes, [1000, 2100]);
      expect(rounds.isCard('i1'), isFalse);
      expect(rounds.isCard('u2'), isFalse);
    });

    test('第一轮之前的项目（那一轮的提问还没读进来）照样放「对话」，其中插入的通知是卡片、说明不是；没有纪录时两边都是空的', () {
      final items = <Item>[
        reply('a0'),
        StepsItem(key: 'w0', steps: const []),
        user('n0', '$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T00 的一轮工作', at: 500),
        StepsItem(key: 'w1', steps: const []),
        user('p0', '$teamBriefingHead说明', at: 600),
        done('t0'),
        user('n1', '$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作', at: 1000),
        reply('b1'),
      ];
      final rounds = splitLeaderRounds(items, tabOf);
      expect(rounds.chat, same(items));
      expect(keys(rounds.team), ['n0', 'n1']);
      final empty = splitLeaderRounds(const [], tabOf);
      expect(empty.chat, isEmpty);
      expect(empty.team, isEmpty);
      expect(empty.cards, isEmpty);
    });

    test('「对话」那一行小字：只有通知的写去掉「团队通知」的小标，只有说明的写卡片标题，派工写「任务派工」', () {
      String line(String text) => leaderNoticeLineText(leaderNoticeLineLabel(leaderPrompt(text)));
      expect(line('$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作\n2. 「前端开发」完成了 T02 的一轮工作'), '收到团队通知：2 条成员进展');
      expect(line('$teamVerifyHead后端测试 · 通过 · 用时 4 分钟'), '收到团队通知：验证结果 · 后端测试 · 通过');
      expect(line('$teamNoticeHead用户请求评价成员（请求 ID：r1）。\n成员「后端开发」（会话 ID：s_be）：请评价'), '收到团队通知：评价请求 · 1 位成员');
      expect(line('$teamBriefingHead说明'), '收到团队通知：团队说明');
      expect(leaderNoticeLineText(leaderNoticeLineLabel(null)), '收到团队通知：任务派工');
      expect(leaderNoticeLineText(''), '收到团队通知');
      const onlyHead = LeaderPrompt(kind: LeaderPromptKind.notice, body: '', notice: true);
      expect(leaderNoticeLineLabel(onlyHead), '');
    });
  });

  group('两行摘要纯函式、新旧格式通知原文整理、看守通知、评价请求与成员路径归属', () {
    test('summarizeNoticeDetail：略过整块表格，开头标题改为「标题：」，清单项用「；」连接，保留粗体与代码样式', () {
      const raw =
          '### 修改摘要\n'
          '| 项目 | 状态 |\n'
          '| --- | --- |\n'
          '| 原文 | **表内忽略** |\n'
          '- 详见 [`team_notice.dart`](file:///app/lib/pages/team/team_notice.dart) 与 **粗体重点** 及 [设计说明](https://example.com/doc)\n'
          '1. 运行 `flutter test | grep ok` *全部* ~~旧版~~ 通过';
      final spans = summarizeNoticeDetail(raw);
      final plain = noticeDetailPlainText(raw);
      expect(plain, isNot(contains('###')));
      expect(plain, isNot(contains('---')));
      expect(plain, isNot(contains('表内忽略')));
      expect(plain, isNot(contains('file:///')));
      expect(plain, isNot(contains('https://')));
      expect(plain, isNot(contains('~~')));
      // 行內程式碼內部的管線符號完整保留，整塊表格略過，清單項以「；」連接。
      expect(spans.where((s) => s.style == TeamNoticeSpanStyle.code).map((s) => s.text).toList(), [
        'team_notice.dart',
        'flutter test | grep ok',
      ]);
      expect(spans.where((s) => s.style == TeamNoticeSpanStyle.bold).map((s) => s.text).toList(), ['粗体重点']);
      expect(plain, '修改摘要：详见 team_notice.dart 与 粗体重点 及 设计说明；运行 flutter test | grep ok 全部 旧版 通过');
    });

    test('summarizeNoticeDetail：优先取第一个非标题段落，保留句中数字句点、数字区间与乘号，正确处理多行围栏', () {
      // 優先取第一個非標題段落（略過後續小節標題與段落），且保留浮點數與版本號。
      const multiSection =
          '已完成 **T157**（用时 4.3 分钟，版本 v1.2.0）。 --- ### 1. 问题原因 '
          '1. **手势抢夺**：[terminal_view.dart](file:///srv/projects…';
      expect(noticeDetailPlainText(multiSection), '已完成 T157（用时 4.3 分钟，版本 v1.2.0）。');

      // 單行壓扁標題 + 截斷未閉合連結。
      const truncatedLink = '### 问题原因 **手势抢夺**：[terminal_view.dart](file:///srv/projects…';
      expect(noticeDetailPlainText(truncatedLink), '问题原因：手势抢夺：terminal_view.dart…');

      // 不誤刪句中的「0.」「Step 3)」、數字範圍「1 - 2 天」與乘號「2 * 3 * 4」。
      expect(noticeDetailPlainText('测试 52 项通过，失败 0. 已提交'), '测试 52 项通过，失败 0. 已提交');
      expect(noticeDetailPlainText('Step 3) done'), 'Step 3) done');
      expect(noticeDetailPlainText('工期 1 - 2 天，联调 3 - 4 天，算式 2 * 3 * 4'), '工期 1 - 2 天，联调 3 - 4 天，算式 2 * 3 * 4');
      expect(noticeDetailPlainText('统计：1. 前端 2. 后端 3. 测试'), '统计：前端；后端；测试');

      // 多行圍欄程式碼不截斷在第一行，後方普通文字不誤變程式碼樣式。
      const withFence = '修复如下：\n```dart\nvoid main() {\n  print(1);\n}\n```\n完成';
      final fenceSpans = summarizeNoticeDetail(withFence);
      expect(fenceSpans.where((s) => s.style == TeamNoticeSpanStyle.code).map((s) => s.text).toList(), [
        'void main() { print(1); }',
      ]);
      expect(noticeDetailPlainText(withFence), '修复如下：void main() { print(1); }');

      // 單行壓扁表格整塊略過。
      const inlineTableRaw = '### 修改摘要 | 模块 | 状态 | | --- | --- | | 登录 | 通过 | 全部验收通过。';
      expect(noticeDetailPlainText(inlineTableRaw), '修改摘要：全部验收通过。');
    });

    test('formatNoticeMarkdown：新格式跳过推测，旧格式多条进展独立分段、验收通过不缩排、保护多行围栏并拆开单行标题正文', () {
      // 新格式（markdown == true）：原樣交出，不做任何推測改寫。
      const rawNew = '### 原生多行\n1. 第一项\n   - 子项\n2. 第二项';
      expect(formatNoticeMarkdown(rawNew, markdown: true), rawNew);

      // 一則通知含兩條進展（第一條展開標題、清單與表格並附「验收通过」），第二條編號行前補空行，且「验收通过」不縮排。
      const twoEntries =
          '$teamNoticeHead成员有新的进展：\n'
          '1. 「前端主力」完成了任务 T01「通知卡片」的一轮工作。结论：### 修改摘要 - 支持摘要 - 支持表格 | 模块 | 状态 | | --- | --- | | 登录 | 通过 |\n'
          '   验收通过：tap team report --task T01 --status done --summary "验收结论"\n'
          '2. 「后端主力」完成了任务 T02「保留换行」的一轮工作。结论：### 接口改动 已完成保留换行与测试，全部通过。\n'
          '   验收通过：tap team report --task T02 --status done --summary "验收结论"\n'
          '接下来：\n- 检查结果';
      final formattedTwo = formatNoticeMarkdown(twoEntries);
      expect(formattedTwo, contains('\n| 模块 | 状态 |\n| --- | --- |\n| 登录 | 通过 |\n'));
      // 第一條結論已展開成區塊，「验收通过：」頂格不縮排，且與第二條「2. 」之間有空行隔開。
      expect(
        formattedTwo,
        contains(
          '\n\n验收通过：tap team report --task T01 --status done --summary "验收结论"\n\n'
          '2. 「后端主力」完成了任务 T02「保留换行」的一轮工作。',
        ),
      );
      // 單行的「### 接口改动 已完成…」拆成獨立標題與獨立正文段落，不整句變 h3。
      expect(formattedTwo, contains('\n### 接口改动\n\n已完成保留换行与测试，全部通过。'));
      expect(formattedTwo, contains('\n\n接下来：'));

      // 多行圍欄程式碼內部不做換行改寫，也不吃掉結尾後的下一行。
      const roleWithFence = '【Tap-Code 角色说明】前端主力：\n```bash\ncargo test\n# 注释保持原样\nflutter test\n```\n完成后回报。';
      final formattedFence = formatNoticeMarkdown(roleWithFence);
      expect(formattedFence, contains('```bash\ncargo test\n# 注释保持原样\nflutter test\n```\n\n完成后回报。'));

      // 驗證失敗尾段包入無語言標籤的程式碼圍欄；若日誌自身含 ``` 則自動使用更長反引號圍欄。
      const failedVerify =
          '$teamVerifyHead后端测试 · 失败 · 用时 2 分钟\n'
          '505 |     let x = 1;\n'
          '```rust\nfn demo() {}\n```\n'
          '日志：/var/lib/tap-code/verify/job.log';
      final formattedVerify = formatNoticeMarkdown(failedVerify);
      expect(formattedVerify, contains('````\n505 |     let x = 1;\n```rust\nfn demo() {}\n```\n````'));
      expect(formattedVerify, endsWith('\n\n日志：/var/lib/tap-code/verify/job.log'));
    });

    test('看守通知（「【Tap-Code 团队看守】」）：识别为 notice、归入团队动态分页、支援无冒号理由并配对事件', () {
      const watchdogText =
          '$teamWatchdogHead\n'
          '以下任务需要关注。请先核对状态，再决定是否人工重送或转派。\n'
          '- 任务 T181：成员已停止，尚未汇报任务结果\n'
          '- 仍需关注：任务 T180 已连续 3 轮通知统筹仍未完成，已暂停。\n'
          '查看任务：tap-code-server team status';
      final prompt = leaderPrompt(watchdogText);
      expect(prompt.kind, LeaderPromptKind.notice);
      expect(prompt.watchdog, isTrue);
      expect(prompt.watchdogs, 2);
      expect(prompt.label, '团队看守 · 2 项任务需关注');
      expect(leaderTabOf(prompt), LeaderTab.team);

      final items = teamNoticeItems(
        watchdogText,
        entries: const [
          {'incidentId': 'inc_1', 'taskId': 'task_181', 'kind': 'watchdog', 'escalated': false},
          {'incidentId': 'inc_2', 'taskId': 'task_180', 'kind': 'watchdog', 'escalated': true},
        ],
      );
      expect(
        [for (final i in items) (i.kind, i.taskId, i.taskCode, i.result, i.detail, i.tone)],
        [
          ('watchdog', 'task_181', 'T181', '需要关注', '成员已停止，尚未汇报任务结果', TeamNoticeTone.failed),
          ('watchdog', 'task_180', 'T180', '仍需关注', '已连续 3 轮通知统筹仍未完成，已暂停。', TeamNoticeTone.failed),
        ],
      );

      // 看守事件、評價請求事件與一般進展通知事件互不錯配。
      final events = [
        _ev(1, 'system', {'text': '进展', 'notice': true, 'withMessage': false}, at: 10000),
        _ev(2, 'system', {'text': '看守', 'notice': true, 'watchdog': true}, at: 12000),
        _ev(3, 'system', {'text': '评价', 'notice': true, 'reviewRequestId': 'req-9', 'markdown': true}, at: 13000),
      ];
      expect(teamNoticeEvent(events, 15000)?.seq, 1);
      expect(teamNoticeEvent(events, 15000, watchdog: true)?.seq, 2);
      final revEvent = teamReviewNoticeEvent(events, '$teamNoticeHead用户请求评价成员（请求 ID：req-9）。');
      expect(revEvent?.seq, 3);
      expect(isNoticeMarkdownEvent(revEvent), isTrue);
    });

    test('旧版直接送达验证结果与任务暂停／受阻条目解析', () {
      const legacyVerify = '[验证结果] 后端测试 · 失败 · 用时 5 分钟\ntest teams ... FAILED\n日志：/tmp/a.log';
      final prompt = leaderPrompt(legacyVerify);
      expect(prompt.kind, LeaderPromptKind.notice);
      expect(prompt.label, '验证结果 · 后端测试 · 失败');
      expect(teamNoticeItems(legacyVerify).single.result, '验证失败');
      expect(leaderPrompt(legacyVerify, typed: (s) => s == legacyVerify).kind, LeaderPromptKind.plain);

      const pausedAndBlocked =
          '$teamNoticeHead成员有新的进展：\n'
          '1. 「前端主力」在任务 T10「登录样式」受阻：缺少 **设计稿** 与 `tokens.json`\n'
          '2. 「后端主力」的会话已结束，任务 T11「接口补全」已暂停。\n'
          '3. 「审查验证」额度已用完，任务 T12 已暂停。\n'
          '接下来：\n- 检查任务';
      final items = teamNoticeItems(pausedAndBlocked);
      expect(
        [for (final i in items) (i.kind, i.member, i.taskCode, i.result, i.tone)],
        [
          ('blocked', '前端主力', 'T10', '报告受阻', TeamNoticeTone.failed),
          ('ended', '后端主力', 'T11', '会话已结束，任务已暂停', TeamNoticeTone.failed),
          ('quota_exhausted', '审查验证', 'T12', '额度已用完', TeamNoticeTone.failed),
        ],
      );
      expect(noticeDetailPlainText(items.first.detail!), '缺少 设计稿 与 tokens.json');
    });

    test('评价请求与「（续）」：按「；送达 」统计任务数（含「等待用户批准」与多行清单结论），略过空壳成员列', () {
      const part1 =
          '$teamNoticeHead用户请求评价成员（请求 ID：req-1）。\n'
          '成员「前端主力」（会话 ID：s_fe）：\n'
          '- T24 审批等待：等待用户批准；送达 2026-12-04T08:00:00Z；结束 —；重试 0 次；转派 0 次；最新结论：测试通过\n'
          '   - 新增纯函式 3 项\n'
          '   - 新增元件 6 项\n'
          '成员「全栈牛马」（会话 ID：s_fs）：';
      const part2 =
          '$teamNoticeHead用户请求评价成员（请求 ID：req-1）。\n'
          '（续）\n'
          '成员「全栈牛马」（会话 ID：s_fs）：\n'
          '- T158 评价更新：已完成；送达 2026-12-04T08:00:00Z；结束 2026-12-04T09:30:00Z；重试 0 次；转派 0 次；最新结论：已完成修复\n'
          '请按成员的近期工作逐一提交，仅供用户查看。命令：\ntap team review --request req-1';

      final p1 = leaderPrompt(part1);
      expect(
        (p1.kind, p1.reviewRequest, p1.continued, p1.label),
        (LeaderPromptKind.notice, true, false, '评价请求 · 1 位成员'),
      );
      final items1 = teamNoticeItems(part1);
      expect([for (final i in items1) (i.member, i.detail)], [('前端主力', '1 项任务')]);
      // 換行在紀錄裡被壓成空白時，「等待用户批准」仍精確計入且不把結論裡的「 - 」誤算進任務數。
      expect(teamNoticeItems(part1.replaceAll('\n', ' ')).single.detail, '1 项任务');

      final p2 = leaderPrompt(part2);
      expect(
        (p2.kind, p2.reviewRequest, p2.continued, p2.label),
        (LeaderPromptKind.notice, true, true, '评价请求 · 1 位成员（续）'),
      );
      expect([for (final i in teamNoticeItems(part2)) (i.member, i.detail)], [('全栈牛马', '1 项任务')]);
    });

    test('resolveNoticeFileSessionId：单成员卡片或多人通知唯一归属段落回传成员会话 ID，绝对路径或歧义时回传 null', () {
      const multiNotice =
          '$teamNoticeHead成员有新的进展：\n'
          '1. 「前端主力」完成了任务 T01 的一轮工作。结论：已修改 `app/lib/ui/a.dart` 与 `README.md`\n'
          '2. 「后端主力」完成了任务 T02 的一轮工作。结论：已修改 `server/src/b.rs` 与 `README.md`\n'
          '接下来：\n- 检查结果';
      final multiItems = teamNoticeItems(
        multiNotice,
        entries: const [
          {'sessionId': 's_fe', 'member': '前端主力', 'taskCode': 'T01', 'kind': 'turn'},
          {'sessionId': 's_be', 'member': '后端主力', 'taskCode': 'T02', 'kind': 'turn'},
        ],
      );

      // 單成員卡片：直接回傳該成員會話 ID。
      expect(resolveNoticeFileSessionId('app/lib/ui/a.dart', text: multiNotice, items: [multiItems.first]), 's_fe');
      // 多成員卡片：各自獨有的相對路徑歸屬對應成員，共同提及的同名相對路徑無法唯一歸屬回傳 null，絕對路徑回傳 null。
      expect(resolveNoticeFileSessionId('app/lib/ui/a.dart:42', text: multiNotice, items: multiItems), 's_fe');
      expect(resolveNoticeFileSessionId('server/src/b.rs', text: multiNotice, items: multiItems), 's_be');
      expect(resolveNoticeFileSessionId('README.md', text: multiNotice, items: multiItems), isNull);
      expect(resolveNoticeFileSessionId('/abs/path/a.dart', text: multiNotice, items: [multiItems.first]), isNull);
    });

    test('后端新格式契约：entries[].detail 取两行摘要，directVerification 独立配对', () {
      const sampleNewNotice =
          '【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n\n'
          '1. 「前端」完成了任务 T01「页面」的一轮工作。\n\n'
          '   结论：\n\n'
          '   ### 修改摘要\n\n'
          '   | 模块 | 状态 |\n'
          '   | --- | --- |\n'
          '   | 登录 | 通过 |\n\n'
          '   ```sh\n'
          "   printf 'ok\\n'\n"
          '     # 保留原有缩排\n'
          '   ```\n\n'
          '   - 更新登录页面\n'
          '   - 补齐测试\n\n'
          '   验收通过：`tap-code-server team report --task T01 --status done --summary "验收结论"`\n\n'
          '2. 「测试」的会话已结束，任务 T02「检查」已暂停。\n\n'
          '接下来：\n\n'
          '- 检查结果，验收通过时运行上面的命令将任务标为完成；需要返工或继续时用 team assign 分派新的任务。\n'
          '- 已暂停的任务可用 team assign 分派给其他成员。\n'
          '- 查看全部成员与任务：tap-code-server team status';

      const entry0Detail =
          '### 修改摘要\n\n'
          '| 模块 | 状态 |\n'
          '| --- | --- |\n'
          '| 登录 | 通过 |\n\n'
          '```sh\n'
          "printf 'ok\\n'\n"
          '  # 保留原有缩排\n'
          '```\n\n'
          '- 更新登录页面\n'
          '- 补齐测试';

      final items = teamNoticeItems(
        sampleNewNotice,
        entries: const [
          {
            'sessionId': 's-dev',
            'member': '前端',
            'taskId': 't1',
            'taskCode': 'T01',
            'taskTitle': '页面',
            'detail': entry0Detail,
            'kind': 'turn',
          },
          {
            'sessionId': 's-qa',
            'member': '测试',
            'taskId': 't2',
            'taskCode': 'T02',
            'taskTitle': '检查',
            'detail': null,
            'kind': 'ended',
          },
        ],
      );
      expect(items.length, 2);
      expect(items[0].detail, entry0Detail);
      // 略過表格與獨立程式碼區塊，標題改為「修改摘要：」，清單項以「；」連接。
      expect(noticeDetailPlainText(items[0].detail!), '修改摘要：更新登录页面；补齐测试');
      expect(items[1].result, '会话已结束，任务已暂停');
      expect(items[1].detail, isNull);
      // 新格式原文跳過推測規則，逐字保留。
      expect(formatNoticeMarkdown(sampleNewNotice, markdown: true), sampleNewNotice);

      // 直接送達要求者的驗證結果事件（後端 verify.rs 插入 system 事件，帶 directVerification、不帶 notice: true）
      // 只用於配對統籌通知卡片，不在團隊時間線（filterTeamEvents／latestVerifyOnly）或成員卡片（teamSessionLayout）重複顯示。
      final summary = TeamSummary.fromJson({
        'id': 'team_1',
        'name': '测试组',
        'projectId': 'p1',
        'status': 'active',
        'createdAt': 0,
        'updatedAt': 0,
        'members': [
          _member('s_lead', '统筹', role: 'leader', order: 0),
          _member('s_be', '后端开发', live: 'waiting_approval', taskId: 'task_1', order: 1),
        ],
      });
      final tasks = {
        'task_1': TeamTask.fromJson({
          'id': 'task_1',
          'teamId': 'team_1',
          'code': 'T01',
          'title': '后端接口',
          'assigneeSessionId': 's_be',
          'status': 'running',
          'createdAt': 1000,
          'updatedAt': 1000,
        }),
      };
      final events = [
        _ev(
          1,
          'dispatch',
          {
            'text': '分派 T01',
            'assignments': [
              {'code': 'T01', 'title': '后端接口', 'sessionId': 's_be', 'memberName': '后端开发'},
            ],
          },
          sid: 's_lead',
          task: 'task_1',
          at: 1000,
        ),
        _ev(
          9,
          'verify',
          {
            'jobId': 'job-42',
            'name': 'Flutter 网页版',
            'status': 'failed',
            'requesters': ['s_be'],
            'createdAt': 18000,
          },
          sid: 's_be',
          at: 19000,
        ),
        _ev(
          10,
          'system',
          {
            // 注意：後端 verify.rs 送達時不帶 notice: true
            'markdown': true,
            'directVerification': true,
            'jobId': 'job-42',
            'deliveredAt': 20000,
            'text': '[验证结果] Flutter 网页版 · 失败 · 用时 2 分钟',
            'entries': [
              {'kind': 'verify', 'detail': 'Flutter 网页版 · 失败 · 用时 2 分钟'},
            ],
          },
          sid: 's_be',
          at: 20000,
        ),
      ];
      expect(teamNoticeEvent(events, 21000), isNull);
      final directEv = teamDirectVerifyEvent(events, 21000, jobId: 'job-42');
      expect(directEv?.seq, 10);
      expect(isNoticeMarkdownEvent(directEv), isTrue);

      // 團隊時間線各篩選模式與 latestVerifyOnly 皆不重複列出 seq 10 的 directVerification 收據。
      expect(latestVerifyOnly(events).map((e) => e.seq).toList(), [1, 9]);
      expect(filterTeamEvents(events, TeamFeedFilter.all, summary, tasks: tasks).map((e) => e.seq).toList(), [1, 9]);
      expect(filterTeamEvents(events, TeamFeedFilter.action, summary, tasks: tasks).map((e) => e.seq).toList(), [9]);
      expect(
        filterTeamEvents(events, TeamFeedFilter.member('s_be'), summary, tasks: tasks).map((e) => e.seq).toList(),
        [9],
      );

      // 統籌頁成員卡片（cards.log）與時間線散項（loose）亦不重複列出 seq 10。
      final layout = teamSessionLayout(events, tasks, summary);
      expect(layout.cards.single.log.map((e) => e.seq), isEmpty);
      expect(layout.loose.map((e) => e.seq).toList(), [9]);
    });

    test('用 markdown 7.3.1 解析通知原文核对新格式 AST 结构', () {
      final serverSample = File('../server/src/teams/testdata/notice-markdown.md');
      final fixtureSample = File('test/fixtures/notice-markdown.md');
      expect(fixtureSample.existsSync(), isTrue);
      final fixtureText = fixtureSample.readAsStringSync();
      if (serverSample.existsSync()) {
        expect(serverSample.readAsStringSync(), fixtureText);
      }
      final raw = (serverSample.existsSync() ? serverSample.readAsStringSync() : fixtureText).trimRight();

      final nodes = parseMarkdown(raw);
      final topElements = nodes.whereType<md.Element>().toList();
      // 頂層依序：開頭段落 p、外層編號清單 ol、「接下来：」段落 p、結尾無序清單 ul。
      expect([for (final el in topElements) el.tag], ['p', 'ol', 'p', 'ul']);
      expect(topElements[2].textContent.trim(), '接下来：');

      final ol = topElements[1];
      final listItems = (ol.children ?? const []).whereType<md.Element>().toList();
      expect([for (final li in listItems) li.tag], ['li', 'li']);

      // 第一個 li 內依序包含：開頭 p、「结论：」p、h3、table、pre、ul，最後是該 li 的直接子段落「验收通过：…」（不在 ul 裡）。
      final firstLiChildren = (listItems[0].children ?? const []).whereType<md.Element>().toList();
      final firstLiTags = [for (final el in firstLiChildren) el.tag];
      expect(firstLiTags, ['p', 'p', 'h3', 'table', 'pre', 'ul', 'p']);
      expect(firstLiChildren[2].textContent.trim(), '修改摘要');
      expect(firstLiChildren.last.tag, 'p');
      expect(firstLiChildren.last.textContent, startsWith('验收通过：'));
      final nestedUlText = firstLiChildren[5].textContent;
      expect(nestedUlText, isNot(contains('验收通过：')));
    });

    test('未配对到事件时照文字识别五类新格式通知原样交出，旧格式含缩排围栏不被行内代码改坏', () {
      // 1. 後端範例 notice-markdown.md 在未配對事件（markdown: false）時，formatNoticeMarkdown 仍原樣交出。
      final fixtureSample = File('test/fixtures/notice-markdown.md');
      final sampleRaw = fixtureSample.readAsStringSync().trimRight();
      expect(isMarkdownNoticeText(sampleRaw), isTrue);
      expect(formatNoticeMarkdown(sampleRaw), sampleRaw);

      // 2. 五類後端新格式（一般進展、評價請求第一段與續段、看守通知、直接驗證結果，含前方附帶團隊說明）皆命中並原樣保留。
      const newWithBriefing =
          '【Tap-Code 团队说明】\n你正在协作。\n\n'
          '【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n\n'
          '1. 「前端」完成了任务 T01。\n\n   ```sh\n   echo ok\n   ```';
      const newReviewFirst =
          '【Tap-Code 团队通知】用户请求评价成员（请求 ID：req-1）。\n\n'
          '成员「前端」（会话 ID：s1）：\n\n'
          '- T01 页面：已完成；送达 2026-12-05T00:00:00Z';
      const newReviewCont =
          '【Tap-Code 团队通知】用户请求评价成员（请求 ID：req-1）。\n'
          '（续）\n\n'
          '成员「后端」（会话 ID：s2）：\n\n'
          '- T02 接口：已完成；送达 2026-12-05T00:00:00Z';
      const newWatchdog =
          '【Tap-Code 团队看守】\n'
          '以下任务需要关注。请先核对状态，再决定是否人工重送或转派。\n\n'
          '- 任务 T01：成员已停止\n\n'
          '查看任务：tap-code-server team status';
      const newDirectVerify =
          '【Tap-Code 验证结果】后端测试 · 失败 · 用时 2 分钟\n\n'
          '```\n'
          'test foo ... FAILED\n'
          '```\n\n'
          '日志：/tmp/verify.log';
      const newDirectVerifyNoBody =
          '【Tap-Code 验证结果】后端测试 · 失败 · 用时 1 分钟\n\n'
          '日志：/tmp/verify.log';

      for (final raw in [
        newWithBriefing,
        newReviewFirst,
        newReviewCont,
        newWatchdog,
        newDirectVerify,
        newDirectVerifyNoBody,
      ]) {
        expect(isMarkdownNoticeText(raw), isTrue);
        expect(formatNoticeMarkdown(raw), raw);
      }

      // 3. 舊格式（標頭後單一換行、無圍欄驗證日誌）不誤判為新格式，仍走舊紀錄推測流程。
      const oldGeneral = '【Tap-Code 团队通知】成员有新的进展：\n1. 「前端」完成了任务 T01。结论：### 摘要 已通过。';
      const oldReview = '【Tap-Code 团队通知】用户请求评价成员（请求 ID：req-1）。\n成员「前端」（会话 ID：s1）：\n- T01 页面：已完成';
      const oldWatchdog = '【Tap-Code 团队看守】\n以下任务需要关注。请先核对状态，再决定是否人工重送或转派。\n- 任务 T01：已停止';
      const oldVerify = '【Tap-Code 验证结果】后端测试 · 失败 · 用时 2 分钟\ntest foo ... FAILED\n日志：/tmp/v.log';
      for (final raw in [oldGeneral, oldReview, oldWatchdog, oldVerify]) {
        expect(isMarkdownNoticeText(raw), isFalse);
      }

      // 4. 舊格式含清單內縮排圍欄（``` 與 ~~~）時，推測流程不將圍欄吃成跨行行內程式碼。
      const oldWithIndentedFence =
          '【Tap-Code 团队通知】成员有新的进展：\n'
          '1. 「前端」完成了任务 T01 的一轮工作。\n'
          '   ```sh\n'
          "   printf 'ok\\n'\n"
          '     # 保留原有缩排\n'
          '   ```\n'
          '   ~~~yaml\n'
          '   key: value\n'
          '   ~~~\n'
          '2. 「后端」完成了任务 T02 的一轮工作。结论：已提交。';
      expect(isMarkdownNoticeText(oldWithIndentedFence), isFalse);
      final formattedIndented = formatNoticeMarkdown(oldWithIndentedFence);
      expect(formattedIndented, contains("   ```sh\n   printf 'ok\\n'\n     # 保留原有缩排\n   ```"));
      expect(formattedIndented, contains('   ~~~yaml\n   key: value\n   ~~~'));
      expect(formattedIndented, isNot(matches(RegExp(r'(?<!`)`sh'))));
    });

    test('两行摘要处理独立粗体小标、空行分段不合并、英文多字标题不乱切，及直接验证按会话过滤与评价标题含分号', () {
      // 單獨一行粗體小標（多行、帶冒號、雙底線、單行壓扁、中間隔圍欄）套用「标题：」規則。
      expect(noticeDetailPlainText('**修改摘要**\n\n- 修了 A\n- 修了 B'), '修改摘要：修了 A；修了 B');
      expect(noticeDetailPlainText('**修改摘要：**\n\n- 修了 A\n- 修了 B'), '修改摘要：修了 A；修了 B');
      expect(noticeDetailPlainText('__修复说明__\n\n已补齐缺失测试。'), '修复说明：已补齐缺失测试。');
      expect(noticeDetailPlainText('**修改摘要** - 修了 A - 修了 B'), '修改摘要：修了 A；修了 B');
      expect(noticeDetailPlainText('**修改摘要**\n\n```sh\necho ok\n```\n\n- 修了 A\n- 修了 B'), '修改摘要：修了 A；修了 B');
      // 整段僅有一行粗體或為句號結尾的完整粗體句子時，保留原本粗體樣式。
      final boldOnly = summarizeNoticeDetail('**已完成核心修复**');
      expect(boldOnly.single, (text: '已完成核心修复', style: TeamNoticeSpanStyle.bold));
      final boldSentence = summarizeNoticeDetail('**核心验证全部通过。**\n\n详见日志。');
      expect(boldSentence.single, (text: '核心验证全部通过。', style: TeamNoticeSpanStyle.bold));

      // 空行分隔的兩段不併段；「结论：」後略過表格接下一段不生多餘空格。
      expect(noticeDetailPlainText('第一段说明。\n\n第二段补充。'), '第一段说明。');
      expect(noticeDetailPlainText('结论：\n\n| A | B |\n| - | - |\n| 1 | 2 |\n\n后续：已提交。'), '结论：后续：已提交。');

      // 舊紀錄英文多字標題不在第一個詞強切，中文標題照舊切開。
      expect(noticeDetailPlainText('## Root cause analysis'), 'Root cause analysis');
      final formattedEnHeading = formatNoticeMarkdown(
        '【Tap-Code 团队通知】成员有新的进展：\n'
        '1. 「前端」完成了任务 T01。结论：## Root cause analysis',
      );
      expect(formattedEnHeading, contains('## Root cause analysis'));
      expect(formattedEnHeading, isNot(contains('## Root\n')));

      // teamDirectVerifyEvent 限定 sessionId，避免成員收據錯配給統籌。
      final verifyEvents = [
        _ev(
          1,
          'system',
          {'directVerification': true, 'jobId': 'job-1', 'deliveredAt': 10000, 'markdown': true},
          sid: 's_member',
          at: 10000,
        ),
        _ev(
          2,
          'system',
          {'directVerification': true, 'jobId': 'job-1', 'deliveredAt': 10500, 'markdown': true},
          sid: 's_lead',
          at: 10500,
        ),
      ];
      expect(teamDirectVerifyEvent(verifyEvents, 11000, sessionId: 's_lead')?.seq, 2);
      expect(teamDirectVerifyEvent(verifyEvents, 11000, sessionId: 's_member')?.seq, 1);
      expect(teamDirectVerifyEvent(verifyEvents, 11000, sessionId: 's_other'), isNull);

      // 評價請求任務標題含分號「；」時仍精確計數，且不把結論內清單誤算進任務數。
      const reviewWithSemicolon =
          '$teamNoticeHead用户请求评价成员（请求 ID：req-semi）。\n\n'
          '成员「前端主力」（会话 ID：s_fe）：\n\n'
          '- T10 修复 A；B 两处问题：已完成；送达 2026-12-05T08:00:00Z；结束 2026-12-05T09:00:00Z；最新结论：\n'
          '   - 调整 A\n'
          '   - 调整 B\n'
          '- T11 补齐测试；校验边界：等待用户批准；送达 2026-12-05T09:10:00Z；结束 —；最新结论：待确认';
      expect(teamNoticeItems(reviewWithSemicolon).single.detail, '2 项任务');
      expect(teamNoticeItems(reviewWithSemicolon.replaceAll('\n', ' ')).single.detail, '2 项任务');
    });
  });

  group('團隊會話歸屬識別、血緣傳遞與反查', () {
    Session makeSession(
      String id, {
      String projectId = 'p1',
      String status = 'running',
      String? replaces,
      String? agentSessionId,
      String? server,
      int? hiddenAt,
      String? teamId,
      String? teamName,
      String? memberName,
    }) => Session.fromJson({
      'id': id,
      'projectId': projectId,
      'title': id,
      'agent': 'claude',
      'createdAt': 1000,
      'status': status,
      'replaces': ?replaces,
      'agentSessionId': ?agentSessionId,
      'server': ?server,
      'hiddenAt': ?hiddenAt,
      'teamId': ?teamId,
      'teamName': ?teamName,
      'memberName': ?memberName,
    });

    test('涵蓋統籌、休假中原統籌、臨時統籌、卸任封存臨時統籌、已結束與血緣鏈會話，不影響一般會話與跨伺服器', () {
      final team = TeamSummary.fromJson({
        'id': 'team-1',
        'name': '统筹休假联调组',
        'projectId': 'p1',
        'autoWorktree': true,
        'status': 'active',
        'createdAt': 1000,
        'updatedAt': 2000,
        'primaryLeaderSessionId': 's-primary',
        'effectiveLeaderSessionId': 's-deputy',
        'actingLeader': {'sessionId': 's-deputy', 'displayName': '临时统筹', 'agent': 'claude', 'termId': 'term-2'},
        'leaderVacation': {'id': 'term-2', 'phase': 'active', 'revision': 1, 'deputySessionId': 's-deputy'},
        'members': [
          {
            'sessionId': 's-primary',
            'displayName': '原统筹',
            'role': 'leader',
            'leadershipSeat': 'primary',
            'isEffectiveLeader': false,
            'useWorktree': false,
            'sortOrder': 0,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'idle',
            'vacation': {'since': 1500},
          },
          {
            'sessionId': 's-deputy',
            'displayName': '临时统筹',
            'role': 'acting_leader',
            'leadershipSeat': 'deputy',
            'isEffectiveLeader': true,
            'useWorktree': false,
            'sortOrder': 1,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'running',
          },
          {
            'sessionId': 's-archived-deputy',
            'displayName': '旧临时统筹',
            'role': 'member',
            'leadershipSeat': null,
            'leadershipSeatArchived': true,
            'useWorktree': false,
            'sortOrder': 2,
            'agent': 'claude',
            'status': 'exited',
            'liveState': 'ended',
          },
          {
            'sessionId': 's-backend-new',
            'displayName': '后端开发',
            'role': 'member',
            'useWorktree': true,
            'sortOrder': 3,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'running',
          },
          {
            'sessionId': 's-qa',
            'displayName': '测试工程师',
            'role': 'member',
            'useWorktree': true,
            'sortOrder': 4,
            'agent': 'claude',
            'status': 'exited',
            'liveState': 'ended',
          },
          {
            'sessionId': 'pending:standby-1',
            'displayName': '待启动成员',
            'role': 'member',
            'useWorktree': true,
            'sortOrder': 5,
            'agent': 'claude',
            'status': 'exited',
            'liveState': 'standby',
          },
        ],
        'stats': const <String, Object?>{},
      });

      final sessions = [
        makeSession('s-primary', agentSessionId: 'cli-primary'),
        makeSession('s-deputy', agentSessionId: 'cli-deputy'),
        makeSession('s-archived-deputy', status: 'exited', agentSessionId: 'cli-arch-deputy'),
        makeSession('s-backend-old', status: 'exited', hiddenAt: 1800, agentSessionId: 'cli-be'),
        makeSession('s-backend-new', replaces: 's-backend-old', agentSessionId: 'cli-be'),
        // 從現任成員往後接替的新會話（例如交接預留回程接替或剛接替尚未回推團隊摘要）屬於團隊。
        makeSession('s-primary-next', replaces: 's-primary', agentSessionId: 'cli-primary'),
        makeSession('s-qa', status: 'exited', agentSessionId: 'cli-qa'),
        // 同 agentSessionId 但無 replaces 的一般會話不應被誤歸為團隊（防路徑 a/b 誤歸）。
        makeSession('s-qa-extra', status: 'exited', agentSessionId: 'cli-qa'),
        // 一般會話與跨伺服器同 agentSessionId 會話不應被誤歸為團隊。
        makeSession('s-normal-1', agentSessionId: 'cli-normal'),
        makeSession('s-remote-same-cli', server: 'srv-other', agentSessionId: 'cli-be'),
      ];

      final index = teamSessionIndex(sessions, [team]);
      expect(index.containsKey('pending:standby-1'), isFalse);
      expect(index['s-primary']?.label, '统筹休假联调组 · 原统筹');
      expect(index['s-primary-next']?.label, '统筹休假联调组 · 原统筹');
      expect(index['s-deputy']?.label, '统筹休假联调组 · 临时统筹');
      expect(index['s-archived-deputy']?.label, '统筹休假联调组 · 旧临时统筹');
      expect(index['s-backend-new']?.label, '统筹休假联调组 · 后端开发');
      expect(index['s-backend-old']?.label, '统筹休假联调组 · 后端开发');
      expect(index['s-qa']?.label, '统筹休假联调组 · 测试工程师');
      expect(index.containsKey('s-qa-extra'), isFalse);
      expect(index.containsKey('s-normal-1'), isFalse);
      expect(index.containsKey('s-remote-same-cli'), isFalse);

      final regular = excludeTeamSessions(sessions, index);
      expect(regular.map((s) => s.id).toList(), ['s-qa-extra', 's-normal-1', 's-remote-same-cli']);

      // 歷史與搜尋反查：同時支援 tapSessionId 與 agentSessionId（只在命中已在索引中的團隊會話時標上）。
      expect(
        teamInfoForRecord(tapSessionId: 's-backend-old', sessions: sessions, teams: [team])?.label,
        '统筹休假联调组 · 后端开发',
      );
      expect(
        teamInfoForRecord(agentSessionId: 'cli-primary', agent: 'claude', sessions: sessions, teams: [team])?.label,
        '统筹休假联调组 · 原统筹',
      );
      expect(
        teamInfoForRecord(agentSessionId: 'cli-qa', agent: 'claude', sessions: sessions, teams: [team])?.label,
        '统筹休假联调组 · 测试工程师',
      );
      expect(
        teamInfoForRecord(
          agentSessionId: 'cli-be',
          agent: 'claude',
          server: 'srv-other',
          sessions: sessions,
          teams: [team],
        ),
        isNull,
      );
    });

    test('三條誤判路徑與旁支祖先：一般會話絕不被誤判成團隊，且先 visibleSessions 再排除不放回被取代的舊紀錄', () {
      final team = TeamSummary.fromJson({
        'id': 'team-m1',
        'name': '统筹休假联调组',
        'projectId': 'p1',
        'autoWorktree': true,
        'status': 'active',
        'createdAt': 1000,
        'updatedAt': 2000,
        'members': [
          {
            'sessionId': 'lead-1',
            'displayName': '统筹',
            'role': 'leader',
            'useWorktree': false,
            'sortOrder': 0,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'running',
          },
          {
            'sessionId': 'm2',
            'displayName': '后端开发',
            'role': 'member',
            'useWorktree': true,
            'sortOrder': 1,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'running',
          },
        ],
        'stats': const <String, Object?>{},
      });

      final sessions = [
        // 統籌會話與被其取代的舊一般會話（先 visibleSessions 再排除團隊時，old-before-lead 不應冒出來）。
        makeSession('old-before-lead', status: 'exited', agentSessionId: 'cli-lead'),
        makeSession('lead-1', replaces: 'old-before-lead', agentSessionId: 'cli-lead'),
        // 路徑 a：新會話頁「继续最近的对话」接上統籌的 agentSessionId（無 replaces）。
        makeSession('normal-continue', agentSessionId: 'cli-lead'),
        // 路徑 b：一般會話裡用 /resume 換綁到團隊成員的 agentSessionId（無 replaces）。
        makeSession('normal-resume', agentSessionId: 'cli-member-cur'),
        // 路徑 c：團隊祖先 m1（承接已隱藏的團隊舊紀錄 m-team-hidden）有兩個接替者——被後端收編的現任 m2，以及旁支 normal-branch。
        makeSession('m-team-hidden', status: 'exited', hiddenAt: 1700),
        makeSession('m1', status: 'exited', replaces: 'm-team-hidden', agentSessionId: 'cli-member-old'),
        makeSession('m2', replaces: 'm1', agentSessionId: 'cli-member-cur'),
        makeSession('normal-branch', replaces: 'm1', agentSessionId: 'cli-member-old'),
        // 一般已隱藏紀錄（兩筆均不屬於團隊）。
        makeSession('m0', status: 'exited', hiddenAt: 1500),
        makeSession('normal-hidden', status: 'exited', hiddenAt: 1600),
      ];

      final index = teamSessionIndex(sessions, [team]);
      // 嚴格單向：種子 + 祖先（old-before-lead、m1、m-team-hidden），不含路徑 a、b、c 的一般會話。
      expect(index.keys.toSet(), {'lead-1', 'old-before-lead', 'm2', 'm1', 'm-team-hidden'});
      expect(index.containsKey('normal-continue'), isFalse);
      expect(index.containsKey('normal-resume'), isFalse);
      expect(index.containsKey('normal-branch'), isFalse);

      // 先跑 visibleSessions / hiddenSessions 再排除團隊（m-team-hidden 屬於團隊被排除，保留一般隱藏紀錄）。
      final shown = excludeTeamSessions(visibleSessions(sessions, null), index);
      expect(shown.map((s) => s.id).toSet(), {'normal-continue', 'normal-resume', 'normal-branch'});
      expect(shown.any((s) => s.id == 'old-before-lead'), isFalse);
      final hidden = excludeTeamSessions(hiddenSessions(sessions), index);
      expect(hidden.map((s) => s.id).toList(), ['normal-hidden', 'm0']);
    });

    test('會話與紀錄自帶團隊欄位時不等 /teams 直接排除與標示，且不影響一般會話', () {
      final sessions = [
        makeSession('t-lead', agentSessionId: 'cli-lead', teamId: 'team-fast', teamName: '核心组', memberName: '统筹'),
        makeSession(
          't-dev-old',
          status: 'exited',
          hiddenAt: 1600,
          agentSessionId: 'cli-dev',
          teamId: 'team-fast',
          teamName: '核心组',
          memberName: '后端开发',
        ),
        makeSession(
          't-dev-cur',
          replaces: 't-dev-old',
          agentSessionId: 'cli-dev',
          teamId: 'team-fast',
          teamName: '核心组',
          memberName: '后端开发',
        ),
        makeSession(
          't-custom-helper',
          agentSessionId: 'cli-helper',
          teamId: 'team-fast',
          teamName: '核心组',
          memberName: '自定义统筹助手',
        ),
        // 已移出團隊的成員會話與一般會話不帶 teamId，保留於一般清單。
        makeSession('removed-member', agentSessionId: 'cli-removed'),
        makeSession('normal-continue', agentSessionId: 'cli-lead'),
        makeSession('normal-branch', replaces: 't-dev-old', agentSessionId: 'cli-dev'),
        makeSession('normal-hidden', status: 'exited', hiddenAt: 1700),
      ];

      // 即使 /teams 尚未返回或失敗（teams 為空清單），仍直接依欄位建立團隊會話索引。
      final index = teamSessionIndex(sessions, const <TeamSummary>[]);
      expect(index.keys.toSet(), {'t-lead', 't-dev-old', 't-dev-cur', 't-custom-helper'});
      expect(index['t-lead']?.label, '核心组 · 统筹');
      expect(index['t-dev-cur']?.label, '核心组 · 后端开发');
      expect(index.containsKey('removed-member'), isFalse);
      expect(index.containsKey('normal-continue'), isFalse);
      expect(index.containsKey('normal-branch'), isFalse);

      final shown = excludeTeamSessions(visibleSessions(sessions, null), index);
      expect(shown.map((s) => s.id).toSet(), {'removed-member', 'normal-continue', 'normal-branch'});
      final hidden = excludeTeamSessions(hiddenSessions(sessions), index);
      expect(hidden.map((s) => s.id).toList(), ['normal-hidden']);

      // 歷史與搜尋紀錄本身附帶團隊欄位時，即使記憶體無該會話且無 /teams，仍能正確顯示標籤。
      expect(
        teamInfoForRecord(
          tapSessionId: 's-not-loaded',
          agentSessionId: 'cli-not-loaded',
          agent: 'claude',
          teamId: 'team-fast',
          teamName: '核心组',
          memberName: '测试工程师',
          sessions: const <Session>[],
          teams: const <TeamSummary>[],
        )?.label,
        '核心组 · 测试工程师',
      );
      expect(
        teamInfoForRecord(
          teamId: 'team-fast',
          teamName: '核心组',
          sessions: const <Session>[],
          teams: const <TeamSummary>[],
        )?.label,
        '核心组',
      );

      // /teams 尚未返回或失敗時，fallbackTeamGroups 自動過濾已隱藏與被接替舊輪，按穩定成員名稱順序組成簡易分組（不靠名稱含「统筹」猜統籌）。
      final groups = fallbackTeamGroups(sessions, const <TeamSummary>[]);
      expect(groups.length, 1);
      expect(groups.single.teamId, 'team-fast');
      expect(groups.single.teamName, '核心组');
      expect(groups.single.sessions.map((s) => s.id).toList(), ['t-dev-cur', 't-lead', 't-custom-helper']);
      expect(groups.single.primarySession.id, 't-dev-cur');
      expect(groups.single.summaryText, '3 个会话');

      // /teams 載入該團隊後，簡易分組自動讓位給完整團隊分組；當欄位與 /teams 名稱短暫不一致時優先採用 /teams。
      final loadedTeam = TeamSummary.fromJson({
        'id': 'team-fast',
        'name': '核心组（已改名）',
        'projectId': 'p1',
        'autoWorktree': true,
        'status': 'active',
        'createdAt': 1000,
        'updatedAt': 2500,
        'members': [
          {
            'sessionId': 't-lead',
            'displayName': '主统筹',
            'role': 'leader',
            'useWorktree': false,
            'sortOrder': 0,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'running',
          },
        ],
        'stats': const <String, Object?>{},
      });
      expect(fallbackTeamGroups(sessions, [loadedTeam]), isEmpty);

      final mergedIndex = teamSessionIndex(sessions, [loadedTeam]);
      // t-lead 兩邊都在但名稱不同：優先採用 /teams 的最新團隊名與成員名，並關聯完整 TeamSummary。
      expect(mergedIndex['t-lead']?.team, same(loadedTeam));
      expect(mergedIndex['t-lead']?.label, '核心组（已改名） · 主统筹');
      // t-dev-cur 剛啟動帶 teamId 但尚未出現在舊 /teams.members 中：仍保留在索引並關聯最新 TeamSummary 名稱。
      expect(mergedIndex['t-dev-cur']?.team, same(loadedTeam));
      expect(mergedIndex['t-dev-cur']?.label, '核心组（已改名） · 后端开发');
    });
  });

  test('统筹收到的消息是不是用户自己打的，与后端 leader_own_prompt 用同一份案例', () {
    final json = jsonDecode(File('test/fixtures/leader_prompt_cases.json').readAsStringSync()) as Map<String, dynamic>;
    final cases = (json['cases'] as List).cast<Map<String, dynamic>>();
    expect(cases.length, greaterThanOrEqualTo(10));
    for (final item in cases) {
      final text = item['text'] as String;
      expect(leaderTabOf(leaderPrompt(text)) == LeaderTab.chat, item['own'], reason: text);
    }
  });

  group('语言转换后的繁体系统卡片解析（使用真实转换引擎，日常与正式写法均与简体一致）', () {
    late ZhTwEngine engine;

    setUpAll(() async {
      final raw = jsonDecode(await File('assets/zhtw/zhtw.json').readAsString()) as Map<String, dynamic>;
      engine = await buildZhTwEngine(ZhTwData.fromJson(raw), pause: false);
    });

    String toTw(String text, ZhTwStyle style) =>
        convertDraft(text, (s) => engine.convert(s, ConvertOptions(style: style, assumeSimplified: true))).text;

    for (final style in [ZhTwStyle.everyday, ZhTwStyle.formal]) {
      final styleLabel = style == ZhTwStyle.everyday ? '日常写法' : '正式写法';

      test('leaderPrompt 在$styleLabel下与简体得出相同的种类、标记与条数', () {
        // 1. 统筹首次收到的团队说明 + 团队规则 + 角色说明 + 用户消息（含「台」字以覆盖正式写法「臺」）
        const scBrief =
            '【Tap-Code 团队说明】你是团队「台湾平台开发组」的统筹。\n\n'
            '【Tap-Code 团队规则】\n- 不要发起验证。\n\n'
            '【Tap-Code 角色说明】\n负责拆分需求与后台任务。\n\n'
            '以下是用户的消息：\n请开始排程';
        final tcBrief = toTw(scBrief, style);
        expect(tcBrief, isNot(scBrief));
        final scP = leaderPrompt(scBrief);
        final tcP = leaderPrompt(tcBrief);
        expect(tcP.kind, scP.kind);
        expect(tcP.briefing, scP.briefing);
        expect(tcP.rules, scP.rules);
        expect(tcP.role, scP.role);
        expect(tcP.label, scP.label);
        expect(tcP.body, toTw('请开始排程', style));

        // 2. 成员收到的规则更新 + 本次消息
        const scMember = '【Tap-Code 团队规则已更新】\n- 只修改负责的文件。\n\n以下是本次的消息：\n[团队任务 T01] 修补界面';
        final scMP = leaderPrompt(scMember, allowMemberLine: true, strictSystem: true);
        final tcMP = leaderPrompt(toTw(scMember, style), allowMemberLine: true, strictSystem: true);
        expect(tcMP.kind, scMP.kind);
        expect(tcMP.rulesUpdated, scMP.rulesUpdated);
        expect(tcMP.label, scMP.label);
        expect(tcMP.body, toTw('[团队任务 T01] 修补界面', style));

        // 3. 团队通知、看守、直接验证结果（通过与失败带日志）、评价请求（含续段）、资源提醒（单成员与合计）、私人评价、交接包（去程与回程）
        const scNotice = '【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n\n1. 「前端开发」完成了任务 T01「修补界面」的一轮工作。';
        final scNP = leaderPrompt(scNotice, strictSystem: true);
        final tcNP = leaderPrompt(toTw(scNotice, style), strictSystem: true);
        expect(tcNP.kind, scNP.kind);
        expect(tcNP.notice, scNP.notice);
        expect(tcNP.notices, scNP.notices);

        const scWatchdog =
            '【Tap-Code 团队看守】\n以下任务需要关注。请先核对状态，再决定是否人工重送或转派。\n\n'
            '- 仍需关注：任务 T02「登录」超时未汇报\n'
            '- 任务 T03「设置」等待批准\n\n'
            '查看任务：tap-code team status';
        final scWP = leaderPrompt(scWatchdog, strictSystem: true);
        final tcWP = leaderPrompt(toTw(scWatchdog, style), strictSystem: true);
        expect(tcWP.kind, scWP.kind);
        expect(tcWP.watchdog, scWP.watchdog);
        expect(tcWP.watchdogs, scWP.watchdogs);

        const scVerifyPass = '【Tap-Code 验证结果】后端测试 · 通过 · 用时 3 分钟';
        final scVP = leaderPrompt(scVerifyPass, strictSystem: true);
        final tcVP = leaderPrompt(toTw(scVerifyPass, style), strictSystem: true);
        expect(tcVP.kind, scVP.kind);
        expect(tcVP.verify?.status, scVP.verify?.status);
        expect(tcVP.verify?.name, toTw('后端测试', style));

        const scVerifyFail = '【Tap-Code 验证结果】后端测试 · 失败 · 用时 2 分钟\n\nerror: failed\n\n日志：`/tmp/verify.log`';
        final scVF = leaderPrompt(scVerifyFail, strictSystem: true);
        final tcVF = leaderPrompt(toTw(scVerifyFail, style), strictSystem: true);
        expect(tcVF.kind, scVF.kind);
        expect(tcVF.verify?.status, scVF.verify?.status);

        const scReview =
            '【Tap-Code 团队通知】用户请求评价成员（请求 ID：req-1）。\n\n'
            '成员「前端开发」（会话 ID：s1）：\n- T01 修补样式：已完成；送达 10:00\n\n'
            '请按成员的近期工作逐一提交评价。';
        final scRP = leaderPrompt(scReview, strictSystem: true);
        final tcRP = leaderPrompt(toTw(scReview, style), strictSystem: true);
        expect(tcRP.kind, scRP.kind);
        expect(tcRP.reviewRequest, scRP.reviewRequest);
        expect(tcRP.review, scRP.review);

        const scReviewCont =
            '【Tap-Code 团队通知】用户请求评价成员（请求 ID：req-1）。\n（续）\n\n'
            '成员「后端开发」（会话 ID：s2）：\n上次评价后没有新增或更新的任务。';
        final scRCP = leaderPrompt(scReviewCont, strictSystem: true);
        final tcRCP = leaderPrompt(toTw(scReviewCont, style), strictSystem: true);
        expect(tcRCP.kind, scRCP.kind);
        expect(tcRCP.reviewRequest, scRCP.reviewRequest);
        expect(tcRCP.continued, scRCP.continued);
        expect(tcRCP.review, scRCP.review);

        for (final scRes in const [
          '【Tap-Code 资源】本会话有 2 个进程超过内存上限（2 GiB），已被系统结束。编译、测试与预览请放到编译机执行。',
          '【Tap-Code 资源】所有成员合计内存已达上限（4 GiB），本会话有 1 个进程被系统结束。编译、测试与预览请放到编译机执行。',
        ]) {
          final scResP = leaderPrompt(scRes, strictSystem: true);
          final tcResP = leaderPrompt(toTw(scRes, style), strictSystem: true);
          expect(tcResP.kind, scResP.kind);
          expect(tcResP.resource, scResP.resource);
          expect(tcResP.standaloneTitle, scResP.standaloneTitle);
        }

        const scPrivate = '【Tap-Code 私人工作评价】 123\n请你客观反思。\n回复命令：team review-reflect --id 123';
        final scPP = leaderPrompt(scPrivate, strictSystem: true);
        final tcPP = leaderPrompt(toTw(scPrivate, style), strictSystem: true);
        expect(tcPP.kind, scPP.kind);
        expect(tcPP.privateReview, scPP.privateReview);

        for (final scHandoff in const [
          '[团队交接包 | 团队：开发组 (t1) | 任期：term1 | 方向：去程（休假交接） (outbound) | 版本：r1 | 分段：1/2]\n正文',
          '[团队交接包 | 团队：开发组 (t1) | 任期：term1 | 方向：回程（销假归还） (inbound) | 版本：r2 | 分段：2/2]\n正文',
        ]) {
          final scHP = leaderPrompt(scHandoff, strictSystem: true);
          final tcHP = leaderPrompt(toTw(scHandoff, style), strictSystem: true);
          expect(tcHP.kind, scHP.kind);
          expect(tcHP.handoff, scHP.handoff);
          final scHItem = teamHandoffNoticeItem(scHandoff);
          final tcHItem = teamHandoffNoticeItem(toTw(scHandoff, style));
          expect(tcHItem.kind, scHItem.kind);
          expect(tcHItem.result, scHItem.result);
          expect(tcHItem.detail, scHItem.detail);
        }

        // 4. 严格模式下，用户自行输入的繁体类标头文字仍保留为普通消息
        final userFake = toTw('【Tap-Code 团队通知】请帮我看一下这个问题', style);
        expect(leaderPrompt(userFake, strictSystem: true).kind, LeaderPromptKind.plain);
      });

      test('teamNoticeItems 在$styleLabel下与简体得出相同的摘要列与各类进展条目（含无事件与有事件无 detail）', () {
        // 1. 各类前言与独立卡片摘要列（对应 sessionSystemUserItem 不带事件）
        final summaryCases = <String>[
          '【Tap-Code 资源】本会话有 2 个进程超过内存上限（2 GiB），已被系统结束。编译、测试与预览请放到编译机执行。',
          '【Tap-Code 私人工作评价】 123\n请你客观反思。\n回复命令：team review-reflect --id 123',
          '【Tap-Code 团队规则已更新】\n- 只修改负责的文件。',
          '【Tap-Code 角色说明已更新】\n负责前端界面。',
          '【Tap-Code 团队说明】你是团队「开发组」的统筹。\n\n'
              '【Tap-Code 团队规则】\n- 不要发起验证。\n\n'
              '【Tap-Code 角色说明】\n负责拆分需求。\n\n'
              '以下是用户的消息：\n请开始排程',
        ];
        for (final sc in summaryCases) {
          final scItems = teamNoticeItems(sc, allowMemberLine: true);
          final tcItems = teamNoticeItems(toTw(sc, style), allowMemberLine: true);
          expect(scItems, isNotEmpty, reason: sc);
          expect(tcItems.length, scItems.length, reason: sc);
          for (var i = 0; i < scItems.length; i++) {
            expect(tcItems[i].kind, scItems[i].kind, reason: sc);
            expect(tcItems[i].result, scItems[i].result, reason: sc);
            expect(tcItems[i].tone, scItems[i].tone, reason: sc);
          }
        }

        // 2. 无事件的进展通知：覆盖全部条目种类（turn、blocked、ended、stopped、cancelled、denied、deleted、
        //    quota_exhausted、quota_reset、role_updated、vacation_started、vacation_ended、verify）
        const scAllNotices =
            '【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n\n'
            '1. 「前端开发」完成了任务 T01「写说明」的一轮工作（本轮改动 1 个文件）（已回报完成，待验收）。\n\n'
            '   结论：\n\n'
            '   已更新说明。\n\n'
            '   验收通过：`tap-code team report --task T01 --status done --summary "通过"`\n\n'
            '2. 「后端开发」报告任务 T02「修接口」受阻：\n\n'
            '   缺少环境变量。\n\n'
            '3. 「测试主力」的会话已结束，任务 T03「跑测试」已暂停。\n\n'
            '4. 用户已停止「测试主力」的任务 T04「构建」，任务已暂停。\n\n'
            '5. 用户已取消「测试主力」的任务 T05「清理」，不再处理。\n\n'
            '6. 用户拒绝了「前端开发」的权限请求，任务 T06「安装」已暂停。\n\n'
            '7. 「前端开发」的会话已删除，任务 T07「检查」已暂停。\n\n'
            '8. 成员「前端开发」的 5 小时额度已用完，预计 20:00 重置；任务 T08「部署」尚未完成。\n\n'
            '9. 成员「前端开发」的 5 小时额度已重置，可以继续任务 T08「部署」。\n\n'
            '10. 「前端开发」的角色说明已更新\n\n'
            '   只负责界面与测试。\n\n'
            '11. 成员「前端开发」休假中（至 2026-12-05T10:00:00Z 回归）。以下已排队任务已搁置：T09「文档」。\n\n'
            '12. 成员「前端开发」已销假（手动销假），已恢复可分派状态。\n\n'
            '13. [验证结果] 后端测试 · 通过 · 用时 3 分钟\n\n'
            '14. [验证结果] 前端测试 · 失败 · 用时 1 分钟\n\n'
            '15. [验证结果] 整套测试 · 已中断 · 用时 5 分钟\n\n'
            '接下来：\n- 检查结果';
        final nowLocal = DateTime(2026, 12, 5, 10, 0);
        const offset = Duration(hours: 8);
        final scList = teamNoticeItems(scAllNotices, utcOffset: offset, nowLocal: nowLocal);
        final tcList = teamNoticeItems(toTw(scAllNotices, style), utcOffset: offset, nowLocal: nowLocal);
        expect(scList.length, 15);
        expect(tcList.length, scList.length);
        for (var i = 0; i < scList.length; i++) {
          expect(tcList[i].kind, scList[i].kind, reason: 'item $i');
          expect(tcList[i].result, scList[i].result, reason: 'item $i');
          expect(tcList[i].tone, scList[i].tone, reason: 'item $i');
          expect(tcList[i].taskCode, scList[i].taskCode, reason: 'item $i');
          expect(tcList[i].detail != null, scList[i].detail != null, reason: 'item $i detail');
        }
        // 核对休假详情去掉了「成员「...」」前缀且转换了回归时间，结论摘录不含验收命令
        expect(tcList[0].detail, toTw('已更新说明。', style));
        expect(tcList[1].detail, toTw('缺少环境变量。', style));
        expect(tcList[10].detail, startsWith('休假中'));
        expect(tcList[10].detail, contains('今天 18:00'));
        expect(tcList[11].detail, isNot(contains('「')));
        expect(tcList[11].detail, isNot(startsWith('已銷假')));
        expect(tcList[12].detail, '${toTw('后端测试', style)} · 用时 3 分钟');

        // 3. 有事件、事件无 detail（事件中 member 为简体「前端开发」，原文中已转成繁体「前端開發」）：
        //    无论 ZhTwLoader.shared.engine 是否已加载，都能匹配到原文行并提取结论摘录与验证结果。
        final savedEngine = ZhTwLoader.shared.engine;
        addTearDown(() => ZhTwLoader.shared.engine = savedEngine);
        const scWithEvents =
            '【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n\n'
            '1. 「前端开发」完成了任务 T01「写说明」的一轮工作。\n\n'
            '   结论：\n\n'
            '   已更新说明。\n\n'
            '2. [验证结果] 后端测试 · 通过 · 用时 3 分钟';
        final entries = const [
          {'kind': 'turn', 'member': '前端开发', 'sessionId': 's1', 'taskCode': 'T01'},
          {'kind': 'verify', 'member': '后端开发', 'sessionId': 's2'},
        ];
        final tcWithEvents = toTw(scWithEvents, style);
        for (final preloaded in [false, true]) {
          ZhTwLoader.shared.engine = preloaded ? engine : null;
          final scMatched = teamNoticeItems(scWithEvents, entries: entries);
          final tcMatched = teamNoticeItems(tcWithEvents, entries: entries);
          expect(tcMatched.length, scMatched.length);
          expect(tcMatched[0].kind, 'turn');
          expect(tcMatched[0].result, '完成一轮工作');
          expect(tcMatched[0].detail, toTw('已更新说明。', style));
          expect(tcMatched[1].kind, 'verify');
          expect(tcMatched[1].result, '验证通过');
          expect(tcMatched[1].detail, '${toTw('后端测试', style)} · 用时 3 分钟');
        }

        // 4. 看守通知、评价请求、直接验证结果、Markdown 新格式判断与旧格式还原、多成员文件路径归属
        const scWatchdog =
            '【Tap-Code 团队看守】\n以下任务需要关注。请先核对状态，再决定是否人工重送或转派。\n\n'
            '- 仍需关注：任务 T02「登录」超时未汇报\n'
            '- 任务 T03「设置」等待批准\n\n'
            '查看任务：tap-code team status';
        final scWItems = teamNoticeItems(scWatchdog);
        final tcWItems = teamNoticeItems(toTw(scWatchdog, style));
        expect(tcWItems.length, scWItems.length);
        for (var i = 0; i < scWItems.length; i++) {
          expect(tcWItems[i].result, scWItems[i].result);
          expect(tcWItems[i].taskCode, scWItems[i].taskCode);
          expect(tcWItems[i].detail != null, scWItems[i].detail != null);
        }

        const scReview =
            '【Tap-Code 团队通知】用户请求评价成员（请求 ID：req-1）。\n\n'
            '成员「前端开发」（会话 ID：s1）：\n- T01 修补样式：已完成；送达 10:00\n\n'
            '成员「后端开发」（会话 ID：s2）：\n上次评价后没有新增或更新的任务。\n\n'
            '请按成员的近期工作逐一提交评价。';
        final scRItems = teamNoticeItems(scReview);
        final tcRItems = teamNoticeItems(toTw(scReview, style));
        expect(tcRItems.length, scRItems.length);
        expect(tcRItems[0].detail, scRItems[0].detail);
        expect(tcRItems[1].detail, scRItems[1].detail);

        expect(isMarkdownNoticeText(toTw(scAllNotices, style)), isTrue);
        expect(isMarkdownNoticeText(toTw(scWatchdog, style)), isTrue);
        expect(isMarkdownNoticeText(toTw(scReview, style)), isTrue);

        // 旧格式单行压扁通知（含「结论：」后接标题清单）在繁体下仍可正确展开
        const scFlattened = '【Tap-Code 团队通知】成员有新的进展： 1. 「前端开发」完成了任务 T01 的一轮工作。结论：## 改动 - 修补样式 - 补测试';
        final tcFormatted = formatNoticeMarkdown(toTw(scFlattened, style));
        expect(tcFormatted, contains('\n1. '));
        expect(tcFormatted, contains('\n## '));

        // 多成员繁体通知中点击相对路径能正确归属到简体命名的成员会话
        final summary = TeamSummary.fromJson({
          'id': 't1',
          'projectId': 'p1',
          'name': '开发组',
          'status': 'active',
          'createdAt': 1000,
          'updatedAt': 1000,
          'members': [
            _member('s_lead', '统筹', role: 'leader', order: 0),
            _member('s1', '前端开发', order: 1),
            _member('s2', '后端开发', order: 2),
          ],
        });
        const scMultiFile =
            '【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n\n'
            '1. 「前端开发」完成了任务 T01 的一轮工作。\n\n   结论：\n\n   修改了 app/lib/pages/foo.dart\n\n'
            '2. 「后端开发」完成了任务 T02 的一轮工作。\n\n   结论：\n\n   修改了 server/src/bar.rs';
        final tcMultiFile = toTw(scMultiFile, style);
        final tcMultiItems = teamNoticeItems(tcMultiFile);
        expect(
          resolveNoticeFileSessionId(
            'app/lib/pages/foo.dart',
            text: tcMultiFile,
            items: tcMultiItems,
            summary: summary,
          ),
          's1',
        );
      });
    }

    test('成员名仅差繁简或转换后同形时不配错，且结果不随转换引擎是否已加载而变', () {
      final savedEngine = ZhTwLoader.shared.engine;
      addTearDown(() => ZhTwLoader.shared.engine = savedEngine);

      const pairs = <(String, String)>[('界面开发', '接口开发'), ('数据组', '资料组'), ('文件组', '档案组'), ('前端开发', '前端開發')];

      for (final preloaded in [false, true]) {
        ZhTwLoader.shared.engine = preloaded ? engine : null;
        final modeLabel = preloaded ? '引擎已加载' : '引擎未加载';

        for (final (memberA, memberB) in pairs) {
          final summary = TeamSummary.fromJson({
            'id': 't-collision',
            'projectId': 'p1',
            'name': '开发组',
            'status': 'active',
            'createdAt': 1000,
            'updatedAt': 1000,
            'members': [
              _member('s_lead', '统筹', role: 'leader', order: 0),
              _member('s_a', memberA, order: 1),
              _member('s_b', memberB, order: 2),
            ],
          });

          // 1. 两位成员均出现在原文与条目中：各自摘录与路径归属准确对应，不串成员。
          final bothText =
              '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n\n'
              '1. 「$memberA」完成了任务 T01「模块甲」的一轮工作。\n\n'
              '   结论：\n\n'
              '   A 的结论，修改了 app/lib/a_only.dart\n\n'
              '2. 「$memberB」完成了任务 T02「模块乙」的一轮工作。\n\n'
              '   结论：\n\n'
              '   B 的结论，修改了 app/lib/b_only.dart';
          final bothEntries = [
            {'kind': 'turn', 'member': memberA, 'sessionId': 's_a', 'taskCode': 'T01'},
            {'kind': 'turn', 'member': memberB, 'sessionId': 's_b', 'taskCode': 'T02'},
          ];
          final bothItems = teamNoticeItems(bothText, entries: bothEntries);
          expect(bothItems.length, 2, reason: '$modeLabel $memberA/$memberB');
          expect(bothItems[0].detail, 'A 的结论，修改了 app/lib/a_only.dart', reason: '$modeLabel $memberA');
          expect(bothItems[1].detail, 'B 的结论，修改了 app/lib/b_only.dart', reason: '$modeLabel $memberB');
          expect(
            resolveNoticeFileSessionId('app/lib/a_only.dart', text: bothText, items: bothItems, summary: summary),
            's_a',
            reason: '$modeLabel $memberA 路径归属',
          );
          expect(
            resolveNoticeFileSessionId('app/lib/b_only.dart', text: bothText, items: bothItems, summary: summary),
            's_b',
            reason: '$modeLabel $memberB 路径归属',
          );

          // 2. 原文只列 B、条目同时含 A 与 B（分别测试带不同任务代号 T01/T02 与不带任务代号）：
          //    A 不得误显示 B 的结论，点击 B 行的路径必须归属 s_b 而非 s_a。
          final onlyBText =
              '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n\n'
              '1. 「$memberB」完成了任务 T02「模块乙」的一轮工作。\n\n'
              '   结论：\n\n'
              '   仅 B 的结论，修改了 app/lib/only_b.dart';
          for (final withCodes in [true, false]) {
            final entriesAB = [
              {'kind': 'turn', 'member': memberA, 'sessionId': 's_a', if (withCodes) 'taskCode': 'T01'},
              {'kind': 'turn', 'member': memberB, 'sessionId': 's_b', if (withCodes) 'taskCode': 'T02'},
            ];
            final itemsAB = teamNoticeItems(onlyBText, entries: entriesAB);
            expect(itemsAB.length, 2, reason: '$modeLabel $memberA/$memberB withCodes=$withCodes');
            expect(itemsAB[0].detail, isNull, reason: '$modeLabel A 不得误取 B 结论 ($memberA/$memberB)');
            expect(itemsAB[1].detail, '仅 B 的结论，修改了 app/lib/only_b.dart', reason: '$modeLabel B 应取到结论');
            expect(
              resolveNoticeFileSessionId('app/lib/only_b.dart', text: onlyBText, items: itemsAB, summary: summary),
              's_b',
              reason: '$modeLabel 仅列 B 时路径归属 s_b ($memberA/$memberB)',
            );
          }

          // 3. 原文只有 B 的 T02 行、条目只有 A 的 T01：任务代号不同，不得经等价回退错配。
          final onlyAEntries = [
            {'kind': 'turn', 'member': memberA, 'sessionId': 's_a', 'taskCode': 'T01'},
          ];
          final itemsOnlyA = teamNoticeItems(onlyBText, entries: onlyAEntries);
          expect(itemsOnlyA.single.detail, isNull, reason: '$modeLabel T01 不得错配到 T02 ($memberA/$memberB)');
        }

        // 4. 两位成员「前端开发」与「前端開發」并存，原文出现两者皆不精确但皆等价的混合写法「前端開发」时，
        //    因候选不唯一，摘录与路径归属均不猜配。
        final ambigSummary = TeamSummary.fromJson({
          'id': 't-ambig',
          'projectId': 'p1',
          'name': '开发组',
          'status': 'active',
          'createdAt': 1000,
          'updatedAt': 1000,
          'members': [
            _member('s_lead', '统筹', role: 'leader', order: 0),
            _member('s_a', '前端开发', order: 1),
            _member('s_b', '前端開發', order: 2),
          ],
        });
        const ambigText =
            '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n\n'
            '1. 「前端開发」完成了任务 T09「混合名」的一轮工作。\n\n'
            '   结论：\n\n'
            '   修改了 app/lib/ambig.dart';
        final ambigItems = teamNoticeItems(
          ambigText,
          entries: const [
            {'kind': 'turn', 'member': '前端开发', 'sessionId': 's_a'},
            {'kind': 'turn', 'member': '前端開發', 'sessionId': 's_b'},
          ],
        );
        expect(ambigItems[0].detail, isNull, reason: '$modeLabel 候选不唯一不配给 A');
        expect(ambigItems[1].detail, isNull, reason: '$modeLabel 候选不唯一不配给 B');
        expect(
          resolveNoticeFileSessionId('app/lib/ambig.dart', text: ambigText, items: ambigItems, summary: ambigSummary),
          isNull,
          reason: '$modeLabel 候选不唯一时路径归属返回 null',
        );

        // 5. 团队中仅有唯一成员「前端开发」（无同名繁简冲突），原文转为繁体「前端開發」时仍可唯一等价匹配。
        final singleSummary = TeamSummary.fromJson({
          'id': 't-single',
          'projectId': 'p1',
          'name': '开发组',
          'status': 'active',
          'createdAt': 1000,
          'updatedAt': 1000,
          'members': [
            _member('s_lead', '统筹', role: 'leader', order: 0),
            _member('s1', '前端开发', order: 1),
            _member('s2', '后端开发', order: 2),
          ],
        });
        const tradSingleText =
            '【Tap-Code 團隊通知】成員有新的進展（由 Tap-Code 自動傳送，不是使用者的訊息）：\n\n'
            '1. 「前端開發」完成了任務 T01「修樣式」的一輪工作。\n\n'
            '   結論：\n\n'
            '   修改了 app/lib/unique_fe.dart\n\n'
            '2. 「後端開發」完成了任務 T02「修介面」的一輪工作。\n\n'
            '   結論：\n\n'
            '   修改了 server/src/unique_be.rs';
        final tradSingleItems = teamNoticeItems(
          tradSingleText,
          entries: const [
            {'kind': 'turn', 'member': '前端开发', 'sessionId': 's1', 'taskCode': 'T01'},
            {'kind': 'turn', 'member': '后端开发', 'sessionId': 's2', 'taskCode': 'T02'},
          ],
        );
        expect(tradSingleItems[0].detail, '修改了 app/lib/unique_fe.dart', reason: '$modeLabel 唯一成员繁体名应匹配');
        expect(tradSingleItems[1].detail, '修改了 server/src/unique_be.rs', reason: '$modeLabel 唯一成员繁体名应匹配');
        expect(
          resolveNoticeFileSessionId(
            'app/lib/unique_fe.dart',
            text: tradSingleText,
            items: tradSingleItems,
            summary: singleSummary,
          ),
          's1',
          reason: '$modeLabel 唯一成员繁体名路径归属',
        );
      }
    });

    test('正式写法「檢視任務：」折叠为「查看任务：」，压扁看守通知不混入命令尾段', () {
      const scFlattenedWatchdog =
          '【Tap-Code 团队看守】 以下任务需要关注。请先核对状态，再决定是否人工重送或转派。 '
          '- 仍需关注：任务 T02「登录」：超时未汇报 '
          '- 任务 T03「设置」：等待批准 '
          '查看任务：tap-code team status';
      final formalCmd = toTw('查看任务：tap-code team status', ZhTwStyle.formal);
      expect(formalCmd, contains('檢視任務：'));
      expect(foldTeamZh(formalCmd), '查看任务：tap-code team status');

      for (final style in [ZhTwStyle.everyday, ZhTwStyle.formal]) {
        final tcWatchdog = toTw(scFlattenedWatchdog, style);
        final items = teamNoticeItems(tcWatchdog);
        expect(items.length, 2, reason: 'style=$style');
        expect(items[0].taskCode, 'T02');
        expect(items[1].taskCode, 'T03');
        expect(items[1].detail, isNot(contains('tap-code team status')), reason: 'style=$style');
        expect(items[1].detail, isNot(contains('檢視任務')), reason: 'style=$style');
      }

      // 旧格式多行看守通知在正式写法下，「檢視任務：」独立分段（_sectionBreakLine）。
      const scOldWatchdog = '【Tap-Code 团队看守】\n以下任务需要关注。\n- 任务 T03「设置」等待批准\n查看任务：tap-code team status';
      final tcOldWatchdog = toTw(scOldWatchdog, ZhTwStyle.formal);
      expect(formatNoticeMarkdown(tcOldWatchdog), contains('\n\n檢視任務：'));
    });

    test('解析档中全部中文比对样板经日常与正式写法转换再折叠后等于原样板', () {
      // 覆盖 app/lib/logic/team_session.dart 与 app/lib/logic/team_notice_markdown.dart 中所有用于比对的中文样板。
      const templates = <String>[
        teamNoticeHead,
        teamBriefingHead,
        teamRulesHead,
        teamRulesUpdatedHead,
        teamRoleHead,
        teamRoleUpdatedHead,
        teamResourceHead,
        teamPrivateReviewHead,
        teamUserLine,
        teamMemberLine,
        teamVerifyHead,
        teamWatchdogHead,
        teamContinuedHead,
        teamHandoffHead,
        '【角色说明】',
        '【角色说明已更新】',
        '[验证结果]',
        '通过',
        '失败',
        '已中断',
        '用时 4 分钟',
        '方向：',
        '去程（休假交接）',
        '回程（销假归还）',
        '分段：',
        '版本：',
        '任期：',
        '日志：',
        '本会话有 2 个进程超过内存上限（2 GiB），已被系统结束。编译、测试与预览请放到编译机执行。',
        '所有成员合计内存已达上限（4 GiB），本会话有 1 个进程被系统结束。编译、测试与预览请放到编译机执行。',
        '由 Tap-Code 自动发送，不是用户的消息',
        '以下任务需要关注',
        '用户请求评价成员（请求 ID：req-1）',
        '（续）',
        '成员「前端开发」（会话 ID：s1）：',
        '请按成员的近期工作逐一提交',
        '请按成员的近期工作',
        '上次评价后没有新增或更新的任务',
        '；送达 ',
        '查看任务：',
        '人工重送或转派。',
        '仍需关注：',
        '任务 T01',
        '接下来：',
        '（另有 ',
        '（另有 2 条',
        '验收通过：',
        '用户',
        '最新结论：',
        '结论：',
        '受阻：',
        '成员「前端开发」休假中',
        '成员「前端开发」已销假',
        '开始休假',
        '已销假',
        '的一轮工作',
        '会话已结束',
        '权限请求',
        '会话已删除',
        '已停止',
        '已取消',
        '额度已用完',
        '额度已重置',
      ];

      for (final style in [ZhTwStyle.everyday, ZhTwStyle.formal]) {
        for (final tpl in templates) {
          final converted = engine.convert(tpl, ConvertOptions(style: style, assumeSimplified: true));
          expect(foldTeamZh(converted), tpl, reason: 'style=$style, tpl=$tpl, converted=$converted');
          final draftConverted = toTw(tpl, style);
          expect(foldTeamZh(draftConverted), tpl, reason: 'draft style=$style, tpl=$tpl, converted=$draftConverted');
        }
      }
    });

    test('FoldedTeamText 无须折叠时零拷贝直接回传原文，含变长词与代理对时索引映射准确', () {
      const pureSimp = '【Tap-Code 团队通知】成员有新的进展：1. 「前端开发」完成了任务 T01 的一轮工作。';
      final foldedSimp = FoldedTeamText(pureSimp);
      expect(identical(foldedSimp.text, pureSimp), isTrue);
      expect(identical(foldTeamZh(pureSimp), pureSimp), isTrue);
      expect(foldedSimp.originIndex(10), 10);
      expect(foldedSimp.sliceOrigin(0, 14), '【Tap-Code 团队通知');

      // 含可能触发词首但不命中的简体字（「使用」「相」「最」「行程」以外的「行」「回」等）仍走零拷贝快速路径。
      const nearMissSimp = '使用最新方法回答问题，没有问题。';
      expect(identical(FoldedTeamText(nearMissSimp).text, nearMissSimp), isTrue);
      expect(identical(foldTeamZh(nearMissSimp), nearMissSimp), isTrue);

      // 含变长词（使用者→用户、程式碼→代码、檢視→查看）与代理对（😀、𠮷）时切出原文不错位。
      const mixedTrad = '😀使用者的程式碼已更新，檢視任務：𠮷完成';
      final foldedTrad = FoldedTeamText(mixedTrad);
      expect(foldedTrad.text, '😀用户的代码已更新，查看任务：𠮷完成');
      final cmdAt = foldedTrad.text.indexOf('查看任务：');
      expect(foldedTrad.sliceOrigin(cmdAt), '檢視任務：𠮷完成');
      expect(foldedTrad.sliceOrigin(0, cmdAt), '😀使用者的程式碼已更新，');
    });
  });

  group('团队动态分组归类、进行中与异常并用、双组未读与通知回报空冒号修复', () {
    test('summarizeNoticeDetail：修复「回报：」后接标题／粗体／空表格出现空冒号的问题', () {
      const structuredDone = '回报：\n### 提交\nabc1234\n\n### 改动\n修复登录状态栏\n\n本轮最后回复：\n全部测试通过。';
      expect(noticeDetailPlainText(structuredDone), '回报：提交：abc1234');

      const boldSubhead = '回报：\n**改动摘要**\n补齐单元测试';
      expect(noticeDetailPlainText(boldSubhead), '回报：改动摘要：补齐单元测试');

      expect(noticeDetailPlainText('回报：\n- 修好 A\n- 修好 B'), '回报：修好 A；修好 B');
      expect(noticeDetailPlainText('回报：\n已完成接口改造'), '回报： 已完成接口改造');
      expect(noticeDetailPlainText('回报：\n\n已完成接口改造'), '回报：已完成接口改造');

      const tableOnlyReport = '回报：\n\n| 项 | 状态 |\n| --- | --- |\n| 1 | ok |\n\n本轮最后回复：\n已验证通过。';
      expect(noticeDetailPlainText(tableOnlyReport), '本轮最后回复： 已验证通过。');

      expect(summarizeNoticeDetail('回报：'), isEmpty);
      expect(summarizeNoticeDetail('回报:\n   \n'), isEmpty);
      expect(summarizeNoticeDetail('回報：'), isEmpty);
      expect(summarizeNoticeDetail('回报：\n| 项 | 状态 |\n| --- | --- |\n| 1 | ok |'), isEmpty);
      expect(summarizeNoticeDetail('回报：\n\n本轮最后回复：\n'), isEmpty);
    });

    test('teamLooseEventGroup：按 kind、ID 与结构化字段准确归组，不依赖自然语言', () {
      expect(
        teamLooseEventGroup(_ev(1, 'verify', {'jobId': 'j1', 'name': '后端测试', 'status': 'passed'}), team),
        TeamDynamicGroup.members,
      );
      expect(
        teamLooseEventGroup(_ev(2, 'approval', {'approvalId': 'ap1', 'tool': 'Bash'}, sid: 's_removed'), team),
        TeamDynamicGroup.members,
      );
      expect(
        teamLooseEventGroup(_ev(3, 'user_msg', {'text': '补个测试', 'targetSessionId': 's_removed'}), team),
        TeamDynamicGroup.members,
      );
      expect(teamLooseEventGroup(_ev(4, 'reply', {'text': '好的'}, sid: 's_removed'), team), TeamDynamicGroup.members);
      expect(
        teamLooseEventGroup(_ev(5, 'member_update', {'text': '完成'}, sid: 's_removed'), team),
        TeamDynamicGroup.members,
      );
      expect(
        teamLooseEventGroup(_ev(6, 'task_blocked', {'text': '缺少凭证'}, sid: 's_removed'), team),
        TeamDynamicGroup.members,
      );
      expect(
        teamLooseEventGroup(_ev(7, 'team_watchdog', {'incidentId': 'i1', 'kind': 'noProgress'}, sid: 's_be'), team),
        TeamDynamicGroup.notices,
      );
      expect(teamLooseEventGroup(_ev(8, 'recovery', {'text': '恢复任务'}, sid: 's_be'), team), TeamDynamicGroup.notices);
      expect(teamLooseEventGroup(_ev(9, 'system', {'text': '团队规则已更新'}, sid: 's_be'), team), TeamDynamicGroup.notices);
      expect(
        teamLooseEventGroup(_ev(10, 'user_msg', {'text': '发给统筹', 'targetSessionId': 's_lead'}), team),
        TeamDynamicGroup.notices,
      );
      expect(teamLooseEventGroup(_ev(11, 'reply', {'text': '无主事件'}), team), TeamDynamicGroup.notices);
      expect(
        teamLooseEventGroup(_ev(12, 'task_blocked', {'text': '统筹任务受阻'}, sid: 's_lead'), team),
        TeamDynamicGroup.notices,
      );
      expect(teamLooseEventGroup(_ev(13, 'leader_plan', {'text': '团队计划'}), team), TeamDynamicGroup.notices);
      expect(
        teamLooseEventGroup(_ev(14, 'unknown_future_kind', {'text': '未来类型'}, sid: 's_be'), team),
        TeamDynamicGroup.notices,
      );
    });

    test('filterTeamSessionLayout：三组切换、「进行中与异常」并用开关与成员快筛在「团队通知」不生效', () {
      final filterTeam = _team([
        _member('s_lead', '统筹', role: 'leader', live: 'running', order: 0),
        _member('s_be', '后端开发', live: 'running', taskId: 't_run'),
        _member('s_fe', '前端开发', live: 'idle', order: 2),
      ]);
      final tasks = {
        't_run': _task('t_run', 'T01', 's_be', status: 'running', created: 1000),
        't_done': _task('t_done', 'T02', 's_fe', status: 'done', created: 2000),
      };
      final events = [
        _ev(1, 'system', {'text': '已创建团队'}, at: 500),
        _ev(
          2,
          'dispatch',
          {
            'assignments': [
              {'code': 'T01', 'title': '后端接口', 'sessionId': 's_be'},
            ],
          },
          sid: 's_lead',
          task: 't_run',
          at: 1000,
        ),
        _ev(
          3,
          'dispatch',
          {
            'assignments': [
              {'code': 'T02', 'title': '前端样式', 'sessionId': 's_fe'},
            ],
          },
          sid: 's_lead',
          task: 't_done',
          at: 2000,
        ),
        _ev(4, 'user_msg', {'text': '直发给已移出成员', 'targetSessionId': 's_old'}, at: 2500),
        _ev(5, 'verify', {
          'jobId': 'v_pass',
          'name': '通过验证',
          'status': 'passed',
          'requesters': ['s_be'],
        }, at: 3000),
        _ev(6, 'verify', {
          'jobId': 'v_fail',
          'name': '失败验证',
          'status': 'failed',
          'requesters': ['s_fe'],
        }, at: 3500),
        _ev(7, 'approval', {'approvalId': 'ap_open', 'tool': 'Bash'}, sid: 's_old', at: 4000),
        _ev(8, 'approval', {'approvalId': 'ap_done', 'tool': 'Bash', 'resolved': true}, sid: 's_old', at: 4100),
        _ev(9, 'team_watchdog', {
          'incidentId': 'w_open',
          'change': 'opened',
          'kind': 'noProgress',
          'attention': {'id': 'w_open', 'kind': 'noProgress', 'since': 5000},
        }, at: 5000),
        _ev(10, 'team_watchdog', {'incidentId': 'w_done', 'change': 'resolved', 'kind': 'noProgress'}, at: 5500),
        _ev(11, 'recovery', {'text': '已恢复'}, at: 6000),
      ];
      final layout = teamSessionLayout(events, tasks, filterTeam, watchdogEnabled: true);

      final membersOnly = filterTeamSessionLayout(
        layout,
        filterTeam,
        group: TeamDynamicGroup.members,
        watchdogEnabled: true,
      );
      expect(membersOnly.cards.map((c) => c.taskId), ['t_run', 't_done']);
      expect(membersOnly.loose.map((e) => e.seq), [4, 5, 6, 7, 8]);

      final membersActive = filterTeamSessionLayout(
        layout,
        filterTeam,
        group: TeamDynamicGroup.members,
        activeAndIssues: true,
        watchdogEnabled: true,
      );
      expect(membersActive.cards.map((c) => c.taskId), ['t_run']);
      expect(membersActive.loose.map((e) => e.seq), [6, 7]);

      final noticesOnly = filterTeamSessionLayout(
        layout,
        filterTeam,
        group: TeamDynamicGroup.notices,
        memberSessionId: 's_be',
        watchdogEnabled: true,
      );
      expect(noticesOnly.cards, isEmpty);
      expect(noticesOnly.loose.map((e) => e.seq), [1, 9, 10, 11]);

      final noticesActive = filterTeamSessionLayout(
        layout,
        filterTeam,
        group: TeamDynamicGroup.notices,
        activeAndIssues: true,
        watchdogEnabled: true,
      );
      expect(noticesActive.cards, isEmpty);
      expect(noticesActive.loose.map((e) => e.seq), [9, 11]);

      final allActive = filterTeamSessionLayout(
        layout,
        filterTeam,
        group: TeamDynamicGroup.all,
        activeAndIssues: true,
        watchdogEnabled: true,
      );
      expect(allActive.cards.map((c) => c.taskId), ['t_run']);
      expect(allActive.loose.map((e) => e.seq), [6, 7, 9, 11]);

      final byBe = filterTeamSessionLayout(
        layout,
        filterTeam,
        group: TeamDynamicGroup.members,
        memberSessionId: 's_be',
        watchdogEnabled: true,
      );
      expect(byBe.cards.map((c) => c.taskId), ['t_run']);
      expect(byBe.loose.map((e) => e.seq), [5]);
    });

    test('teamNoticeRoundHasIssueOrActive：区分异常通知与常规进展通知', () {
      UserItem msg(String key, String text, {String? originKind}) => UserItem(
        key: key,
        text: text,
        at: 1000,
        origin: originKind == null ? null : MessageOrigin(source: 'tapcode', kind: originKind),
      );
      expect(teamNoticeRoundHasIssueOrActive(msg('n1', '$teamWatchdogHead以下任务需要关注', originKind: 'watchdog')), isTrue);
      expect(teamNoticeRoundHasIssueOrActive(msg('n2', '$teamResourceHead内存达到上限', originKind: 'resource')), isTrue);
      expect(
        teamNoticeRoundHasIssueOrActive(msg('n3', '$teamVerifyHead后端测试 · 失败 · 用时 2 分钟', originKind: 'verify')),
        isTrue,
      );
      expect(
        teamNoticeRoundHasIssueOrActive(msg('n4', '$teamVerifyHead后端测试 · 通过 · 用时 2 分钟', originKind: 'verify')),
        isFalse,
      );
      expect(
        teamNoticeRoundHasIssueOrActive(
          msg('n5', '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「后端开发」报告任务 T01 受阻'),
          event: _ev(1, 'system', {
            'notice': true,
            'entries': [
              {'kind': 'blocked', 'member': '后端开发', 'taskCode': 'T01'},
            ],
          }),
        ),
        isTrue,
      );
      expect(
        teamNoticeRoundHasIssueOrActive(
          msg('n6', '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「后端开发」完成了任务 T01 的一轮工作。'),
          event: _ev(2, 'system', {
            'notice': true,
            'entries': [
              {'kind': 'turn', 'member': '后端开发', 'taskCode': 'T01'},
            ],
          }),
        ),
        isFalse,
      );
    });

    test('computeTeamDynamicUnread：两组各自计未读、看哪组清哪组、合计与紧急琥珀色按组独立判定', () {
      final tasks = {'t1': _task('t1', 'T01', 's_be', status: 'running', created: 1000)};
      final initialEvents = [
        _ev(
          1,
          'dispatch',
          {
            'assignments': [
              {'code': 'T01', 'title': '初始化', 'sessionId': 's_be'},
            ],
          },
          sid: 's_lead',
          task: 't1',
          at: 1000,
        ),
      ];
      final initialLayout = teamSessionLayout(initialEvents, tasks, team, watchdogEnabled: true);

      final u0 = computeTeamDynamicUnread(
        layout: initialLayout,
        summary: team,
        allEvents: initialEvents,
        tasks: tasks,
        noticeTimes: const [1200],
        watchdogEnabled: true,
        activeTab: LeaderTab.chat,
        activeGroup: TeamDynamicGroup.members,
        seenMembersAt: null,
        seenNoticesAt: null,
      );
      expect(u0.members, 0);
      expect(u0.notices, 0);
      expect(u0.total, 0);
      expect(u0.anyUrgent, isFalse);

      final nextEvents = [
        ...initialEvents,
        _ev(2, 'approval', {'approvalId': 'ap1', 'tool': 'Bash'}, sid: 's_removed', at: 2000),
        _ev(3, 'system', {'text': '团队规则已更新'}, at: 2100),
      ];
      final nextLayout = teamSessionLayout(nextEvents, tasks, team, watchdogEnabled: true);
      final u1 = computeTeamDynamicUnread(
        layout: nextLayout,
        summary: team,
        allEvents: nextEvents,
        tasks: tasks,
        noticeTimes: const [1200, 2200],
        watchdogEnabled: true,
        activeTab: LeaderTab.chat,
        activeGroup: TeamDynamicGroup.members,
        seenMembersAt: u0.seenMembersAt,
        seenNoticesAt: u0.seenNoticesAt,
      );
      expect(u1.members, 1);
      expect(u1.notices, 2);
      expect(u1.total, 3);
      expect(u1.membersUrgent, isTrue);
      expect(u1.noticesUrgent, isFalse);
      expect(u1.anyUrgent, isTrue);

      final u2 = computeTeamDynamicUnread(
        layout: nextLayout,
        summary: team,
        allEvents: nextEvents,
        tasks: tasks,
        noticeTimes: const [1200, 2200],
        watchdogEnabled: true,
        activeTab: LeaderTab.team,
        activeGroup: TeamDynamicGroup.members,
        seenMembersAt: u1.seenMembersAt,
        seenNoticesAt: u1.seenNoticesAt,
      );
      expect(u2.members, 0);
      expect(u2.notices, 2);
      expect(u2.total, 2);
      expect(u2.membersUrgent, isFalse);
      expect(u2.noticesUrgent, isFalse);
      expect(u2.anyUrgent, isFalse);

      final u3 = computeTeamDynamicUnread(
        layout: nextLayout,
        summary: team,
        allEvents: nextEvents,
        tasks: tasks,
        noticeTimes: const [1200, 2200],
        watchdogEnabled: true,
        activeTab: LeaderTab.team,
        activeGroup: TeamDynamicGroup.notices,
        seenMembersAt: u2.seenMembersAt,
        seenNoticesAt: u2.seenNoticesAt,
      );
      expect(u3.members, 0);
      expect(u3.notices, 0);
      expect(u3.total, 0);

      final bothUnread = computeTeamDynamicUnread(
        layout: nextLayout,
        summary: team,
        allEvents: nextEvents,
        tasks: tasks,
        noticeTimes: const [1200, 2200, 3000],
        urgentNoticeTimes: const [3000],
        watchdogEnabled: true,
        activeTab: LeaderTab.chat,
        activeGroup: TeamDynamicGroup.members,
        seenMembersAt: u0.seenMembersAt,
        seenNoticesAt: u0.seenNoticesAt,
      );
      expect(bothUnread.members, 1);
      expect(bothUnread.notices, 3);
      expect(bothUnread.noticesUrgent, isTrue);

      final clearedAll = computeTeamDynamicUnread(
        layout: nextLayout,
        summary: team,
        allEvents: nextEvents,
        tasks: tasks,
        noticeTimes: const [1200, 2200, 3000],
        urgentNoticeTimes: const [3000],
        watchdogEnabled: true,
        activeTab: LeaderTab.team,
        activeGroup: TeamDynamicGroup.all,
        seenMembersAt: bothUnread.seenMembersAt,
        seenNoticesAt: bothUnread.seenNoticesAt,
      );
      expect(clearedAll.members, 0);
      expect(clearedAll.notices, 0);
      expect(clearedAll.total, 0);
      expect(clearedAll.anyUrgent, isFalse);
    });

    test('LeaderRounds.tabOf：通知卡片被当前分组隐藏时仍归属 LeaderTab.team，供跳转先切分组再定位', () {
      final rounds = LeaderRounds(
        chat: [
          UserItem(key: 'u1', text: '请拆分任务', at: 1000),
          UserItem(key: 'n1', text: '$teamNoticeHead成员有新的进展', at: 2000),
        ],
        team: const [],
        teamTimes: const [2000],
        cards: const {'n1'},
      );
      expect(rounds.tabOf('n1'), LeaderTab.team);
      expect(rounds.tabOf('u1'), LeaderTab.chat);
      expect(rounds.tabOf('insert:task:t1'), LeaderTab.team);
    });

    test('O2：進行中／排隊中的驗證通知保留於「进行中与异常」篩選，但不算作琥珀色緊急未讀；失敗與中斷才算緊急', () {
      final runningVerify = UserItem(
        key: 'v_run',
        text: '$teamVerifyHead集成测试（进行中）',
        at: 2000,
        origin: MessageOrigin(source: 'tapcode', kind: 'verify'),
      );
      final runningEv = _ev(10, 'system', {'directVerification': true, 'status': 'running'}, sid: 's_lead', at: 2000);
      expect(teamNoticeRoundHasIssueOrActive(runningVerify, event: runningEv), isTrue);
      expect(teamNoticeRoundIsUrgent(runningVerify, event: runningEv), isFalse);

      final queuedEv = _ev(11, 'system', {'directVerification': true, 'status': 'queued'}, sid: 's_lead', at: 2100);
      expect(teamNoticeRoundHasIssueOrActive(runningVerify, event: queuedEv), isTrue);
      expect(teamNoticeRoundIsUrgent(runningVerify, event: queuedEv), isFalse);

      final failedEv = _ev(12, 'system', {'directVerification': true, 'status': 'failed'}, sid: 's_lead', at: 2200);
      expect(teamNoticeRoundHasIssueOrActive(runningVerify, event: failedEv), isTrue);
      expect(teamNoticeRoundIsUrgent(runningVerify, event: failedEv), isTrue);

      final interruptedEv = _ev(
        13,
        'system',
        {'directVerification': true, 'status': 'interrupted'},
        sid: 's_lead',
        at: 2300,
      );
      expect(teamNoticeRoundHasIssueOrActive(runningVerify, event: interruptedEv), isTrue);
      expect(teamNoticeRoundIsUrgent(runningVerify, event: interruptedEv), isTrue);
    });
  });
}
