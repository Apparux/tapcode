// 團隊模式的統籌會話：輸入權在另一台時，輸入卡跟一般會話一樣變灰、蓋上「切换到这台」，取得輸入權後才能發送；
// 狀態列的分支與改動照樣點得開（經後端的接口，不寫進 CLI）；一般會話狀態列照舊變灰、點不到，要先切換到這台。
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/pages/session/branch_menu.dart';
import 'package:tap_code/pages/team/team_lead.dart' show TeamLeadSetup;

import 'takeover_layout_test.dart' show TakeoverHarness;

const _now = 1_800_000_000_000;

Object? _answer(String method, String path) {
  if (path == '/sessions/s1/git') {
    return {
      'repo': true,
      'branch': 'feature',
      'files': [
        {'path': 'lib/login.dart', 'kind': 'modified', 'added': 3, 'removed': 1},
      ],
    };
  }
  if (path == '/sessions/s1/git/branches') {
    return {
      'local': [
        {'name': 'feature', 'current': true},
      ],
      'remote': [],
    };
  }
  if (method == 'POST' && path == '/teams/team_1/messages') {
    return {
      'event': {
        'seq': 1,
        'teamId': 'team_1',
        'kind': 'user_msg',
        'sessionId': 's1',
        'createdAt': _now,
        'payload': {'text': '请安排第二批任务'},
      },
      'targetSessionId': 's1',
      'targetName': '统筹',
      'queued': false,
    };
  }
  if (path.startsWith('/teams/team_1')) {
    return {
      'id': 'team_1',
      'name': '登录与设置重构组',
      'projectId': 'p1',
      'status': 'active',
      'createdAt': _now - 200000,
      'updatedAt': _now,
      'lastSeq': 0,
      'hasOlder': false,
      'stats': {'totalTasks': 0, 'doneTasks': 0, 'runningMembers': 0, 'waitingApprovals': 0, 'blockedTasks': 0},
      'members': [
        {
          'sessionId': 's1',
          'displayName': '统筹',
          'role': 'leader',
          'useWorktree': false,
          'sortOrder': 0,
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
        },
        {
          'sessionId': 's2',
          'displayName': '后端开发',
          'role': 'member',
          'useWorktree': true,
          'sortOrder': 1,
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
        },
      ],
      'tasks': [],
      'events': [],
    };
  }
  return null;
}

/// 串流接上、控制權的狀態（在另一台）送到之後，再等頁面讀完 git 狀態。
Future<void> _settle(WidgetTester tester, TakeoverHarness harness) async {
  for (var i = 0; i < 300 && !harness.connected; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  expect(harness.connected, isTrue);
  for (var i = 0; i < 30; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  await tester.pump(const Duration(seconds: 2));
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.tap(target, warnIfMissed: false);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 450));
}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  setUpAll(() => HttpOverrides.global = null);

  testWidgets('团队模式：输入在另一台时，输入卡盖上「切换到这台」且送不出，状态列的分支菜单与「改动」照样打得开', (tester) async {
    _phone(tester);
    final harness = await TakeoverHarness.start(tester, mine: false);
    harness.space.capabilities = const {'teamLeaderControl': true};
    harness.api.answer = _answer;
    try {
      await tester.pumpWidget(
        harness.app(
          teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
        ),
      );
      await _settle(tester, harness);
      // 統籌頁沒有輸入權時，輸入卡蓋上「切换到这台」且不可輸入。
      expect(find.text('输入权属于其他设备'), findsOneWidget);
      expect(find.bySemanticsLabel('切换到这台'), findsOneWidget);
      expect(harness.composer(tester).canInput, isFalse);
      // 狀態列的分支與「改动」照樣點得開。
      final branch = find.bySemanticsLabel(RegExp('^分支：feature'));
      expect(branch, findsOneWidget);
      await _tap(tester, branch);
      expect(find.byType(BranchMenu), findsOneWidget);
      // 收起滿寬分支頁（C9），再點「改动」：手機上推入右側欄的那一頁。
      await _tap(tester, find.bySemanticsLabel('返回'));
      expect(find.byType(BranchMenu), findsNothing);
      final navigator = tester.state<NavigatorState>(find.byType(Navigator).first);
      expect(navigator.canPop(), isFalse);
      await _tap(tester, find.bySemanticsLabel(RegExp('^改动：')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(navigator.canPop(), isTrue);
      expect(tester.takeException(), isNull);
    } finally {
      await harness.close(tester);
    }
  });

  testWidgets('团队模式：无统筹输入权时仍可点「@成员」发给一般成员；点「切换到这台」后才能发给统筹并附带非公开识别', (tester) async {
    _phone(tester);
    final harness = await TakeoverHarness.start(tester, mine: false);
    harness.space.capabilities = const {'teamLeaderControl': true};
    var rejectNext = false;
    harness.api.answer = (method, path) {
      if (rejectNext && method == 'POST' && path == '/teams/team_1/messages') {
        return const ApiError('输入权属于其他设备，请先切换到这台', 409);
      }
      return _answer(method, path);
    };
    try {
      await tester.pumpWidget(
        harness.app(
          teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
        ),
      );
      await _settle(tester, harness);
      expect(find.bySemanticsLabel('切换到这台'), findsOneWidget);
      expect(find.bySemanticsLabel('@成员'), findsOneWidget);
      expect(harness.composer(tester).canInput, isFalse);

      // 1. 統籌輸入權在別台時，點交接卡上的「@成员」選擇「@后端开发」：交接卡收起、可直接發給一般成員，且不搶統籌輸入權。
      await _tap(tester, find.bySemanticsLabel('@成员'));
      expect(find.text('@后端开发'), findsOneWidget);
      await _tap(tester, find.text('@后端开发'));
      expect(find.bySemanticsLabel('切换到这台'), findsNothing);
      expect(harness.composer(tester).canInput, isTrue);
      expect(harness.takeovers, 0);

      await tester.enterText(harness.field, '@后端开发 先跑单测');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('发送'));
      for (var i = 0; i < 40 && harness.composer(tester).controller.text.isNotEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      final memberSent = harness.api.postBodies.where((b) => b.$1 == '/teams/team_1/messages').toList();
      expect(memberSent, hasLength(1));
      final memberPayload = memberSent.single.$2! as Map;
      expect(memberPayload['text'], '@后端开发 先跑单测');
      expect(memberPayload['targetSessionId'], 's2');
      expect(memberPayload.containsKey('page'), isFalse);
      expect(memberPayload.containsKey('ownerKey'), isFalse);

      // 送完草稿清空，收件人回到統籌，「切换到这台」交接卡自動蓋回。
      expect(find.bySemanticsLabel('切换到这台'), findsOneWidget);
      expect(harness.composer(tester).canInput, isFalse);

      // 2. 點擊「切换到这台」→「确认切换」取得統籌輸入權。
      await _tap(tester, find.bySemanticsLabel('切换到这台'));
      expect(find.text('切换到这台设备输入？'), findsOneWidget);
      await _tap(tester, find.bySemanticsLabel('确认切换'));
      await harness.waitForControl(tester, true);
      expect(harness.takeovers, 1);
      expect(find.bySemanticsLabel('切换到这台'), findsNothing);
      expect(harness.composer(tester).canInput, isTrue);

      // 取得輸入權後發送給統籌：請求附帶非公開的 page 與 ownerKey，不帶公開的 attachmentId。
      await tester.enterText(harness.field, '请安排第二批任务');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('发送'));
      for (var i = 0; i < 40 && harness.composer(tester).controller.text.isNotEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      await tester.pump();
      final leaderSent = harness.api.postBodies.where((b) => b.$1 == '/teams/team_1/messages').last.$2! as Map;
      expect(leaderSent['text'], '请安排第二批任务');
      expect(leaderSent.containsKey('attachmentId'), isFalse);
      expect((leaderSent['page'] as String).isNotEmpty, isTrue);
      expect((leaderSent['ownerKey'] as String).isNotEmpty, isTrue);

      // 3. 模擬送出瞬間剛被另一台接走（後端先回 409）：草稿保留，並立即浮出交接卡。
      rejectNext = true;
      await tester.enterText(harness.field, '补充验收要求');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('发送'));
      await tester.pump();
      for (var i = 0; i < 40 && find.bySemanticsLabel('切换到这台').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pump(const Duration(milliseconds: 450));
      expect(harness.composer(tester).controller.text, '补充验收要求');
      expect(find.text('输入权属于其他设备'), findsOneWidget);
      expect(find.bySemanticsLabel('切换到这台'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await harness.close(tester);
    }
  });

  testWidgets('一般会话：输入在另一台时，状态列的分支保持唯读可查，写入操作停用并提示需先取得输入权', (tester) async {
    _phone(tester);
    final harness = await TakeoverHarness.start(tester, mine: false);
    harness.api.answer = _answer;
    try {
      await tester.pumpWidget(harness.app());
      await harness.waitForControl(tester, false);
      await _settle(tester, harness);
      expect(find.bySemanticsLabel('切换到这台'), findsOneWidget);
      // 非控制端可唯讀打開分支頁，但寫入操作全部停用並提示僅可查看。
      final branch = find.bySemanticsLabel(RegExp('^分支：feature'));
      expect(branch, findsOneWidget);
      await _tap(tester, branch);
      expect(find.byType(BranchMenu), findsOneWidget);
      expect(tester.widget<BranchMenu>(find.byType(BranchMenu)).readOnly, isTrue);
      expect(find.text('当前设备仅可查看分支，切换或提交操作需先取得输入权。'), findsOneWidget);
      expect(find.text('仅可查看'), findsWidgets);
      await _tap(tester, find.text('推送…').first);
      // 寫入操作已停用，不會推進推送預覽層。
      expect(find.text('当前设备仅可查看分支，切换或提交操作需先取得输入权。'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await harness.close(tester);
    }
  });
}
