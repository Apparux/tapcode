// 成員詳情與成員清單：純函式（卡片上的模型與強度、改名校驗、評價分頁），詳情的順序（狀態、成員資訊、角色說明在前，
// 評價在最下面）、改名送出與錯誤、評價只顯示最新一則並把歷史收合分頁、臨時統籌的名稱唯讀。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_member_detail.dart';
import 'package:tap_code/pages/team/team_member_detail.dart';
import 'package:tap_code/ui/controls.dart' show TapButton;

import 'login_test.dart' show wrap;
import 'test_now.dart';

TeamMember _member({
  String sid = 's_be',
  String name = '后端开发',
  String role = 'member',
  String? seat,
  int reviewCount = 0,
  Map<String, Object?>? latest,
}) => TeamMember.fromJson({
  'sessionId': sid,
  'displayName': name,
  'role': role,
  'leadershipSeat': ?seat,
  'useWorktree': false,
  'sortOrder': 1,
  'agent': 'claude',
  'status': 'running',
  'liveState': 'idle',
  'rolePrompt': '负责接口',
  'args': ['--model', 'opus', '--effort', 'high'],
  'reviewCount': reviewCount,
  'latestReview': ?latest,
});

TeamMemberReview _review(int i, {required int at}) => TeamMemberReview(
  id: 'r$i',
  teamId: 'team_1',
  memberSessionId: 's_be',
  reviewerSessionId: 's_lead',
  score: 70 + i,
  comment: '第 $i 次评价',
  createdAt: at,
);

Future<void> _pump(
  WidgetTester tester, {
  TeamMember? member,
  List<TeamMemberReview> reviews = const [],
  Future<void> Function(String name)? onRename,
  TeamSummary? summary,
}) async {
  tester.view.physicalSize = const Size(420, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final target = member ?? _member();
  await tester.pumpWidget(
    wrap(
      TeamMemberDetail(
        member: target,
        quota: const [],
        waking: false,
        onBack: () {},
        onOpenSession: (_) {},
        onWakeMember: (_, {openAfter = false}) {},
        onRemoveMember: (_) {},
        onSaveRolePrompt: (_) async {},
        canReview: true,
        onLoadReviews: (_) async => reviews,
        onRename: onRename,
        teamSummary: summary,
      ),
      Brightness.light,
    ),
  );
  await tester.pumpAndSettle();
}

TeamSummary _summary(List<TeamMember> members) => TeamSummary(
  id: 'team_1',
  name: '核心开发组',
  projectId: 'p1',
  autoWorktree: false,
  status: 'active',
  createdAt: 0,
  updatedAt: 0,
  members: members,
  stats: const TeamStats(),
);

void main() {
  group('纯函式', () {
    test('卡片上的模型与思考强度：两者都有、只有模型、都没有', () {
      TeamMemberMetrics metrics({String? model, String? effort, bool fast = false}) => TeamMemberMetrics(
        limits: const [],
        ring: resolveMemberMetrics(_member()).ring,
        model: model,
        effort: effort,
        fast: fast,
      );
      expect(teamMemberModelLine(metrics(model: 'Opus 5.5', effort: '高')), 'Opus 5.5 · 高');
      expect(teamMemberModelLine(metrics(model: 'Opus 5.5', fast: true)), 'Opus 5.5 · 快速');
      expect(teamMemberModelLine(metrics(effort: '高')), '高');
      expect(teamMemberModelLine(metrics()), isNull);
      expect(teamMemberModelLine(metrics(model: '  ', effort: '')), isNull);
    });

    test('改名校验：空的、换行、超过上限、重名（不分大小写、去头尾空白）', () {
      expect(teamMemberNameError('   '), '请输入名称');
      expect(teamMemberNameError('甲\n乙'), '名称不能包含换行');
      expect(teamMemberNameError('界' * 61), '名称最多 60 字');
      expect(teamMemberNameError(' Dev ', others: ['dev']), '名称已被使用');
      expect(teamMemberNameError(' 前端 ', others: ['后端']), isNull);
    });

    test('临时统筹与已封存的席位不能改名，原统筹与一般成员可以', () {
      expect(teamMemberRenamable(_member()), isTrue);
      expect(teamMemberRenamable(_member(role: 'leader')), isTrue);
      expect(teamMemberRenamable(_member(role: 'acting_leader', seat: 'deputy')), isFalse);
    });

    test('评价分成最新一则与历史（照后端写入的先后，不照评价时间重排），历史每页 5 则', () {
      final base = testNow;
      final reviews = [for (var i = 0; i < 12; i++) _review(i, at: base - i * 1000)];
      final split = teamReviewSplit(reviews);
      expect(split.latest?.id, 'r0');
      // 最後寫入的是補登的（評價時間較早）：照後端的順序它仍是最新一則，跟摘要的 latestReview（MAX(rowid)）一致。
      final backfilled = teamReviewSplit([_review(9, at: base - 86400000), _review(1, at: base)]);
      expect(backfilled.latest?.id, 'r9');
      expect(backfilled.history.single.id, 'r1');
      expect(split.history.map((r) => r.id).toList(), [for (var i = 1; i < 12; i++) 'r$i']);
      expect(teamReviewPageCount(11), 3);
      expect(teamReviewPage(split.history, 0).map((r) => r.id), ['r1', 'r2', 'r3', 'r4', 'r5']);
      expect(teamReviewPage(split.history, 2).map((r) => r.id), ['r11']);
      expect(teamReviewPage(split.history, 9).map((r) => r.id), ['r11']);
      expect(teamReviewSplit(const []).latest, isNull);
      expect(teamReviewPageCount(0), 0);
    });
  });

  testWidgets('顺序：状态与操作、成员信息、角色说明在前，工作评价在最下面、移出成员之前', (tester) async {
    await _pump(
      tester,
      reviews: [_review(1, at: testNow - 1000)],
      onRename: (_) async {},
    );
    double top(String text) => tester.getTopLeft(find.text(text).first).dy;
    expect(top('状态与操作'), lessThan(top('成员信息')));
    expect(top('成员信息'), lessThan(top('角色说明')));
    expect(top('角色说明'), lessThan(top('工作评价')));
    expect(top('工作评价'), lessThan(top('移出成员')));
    // 成員資訊列出工具、模型與思考強度。
    expect(find.text('工具'), findsOneWidget);
    expect(find.text('思考强度'), findsOneWidget);
  });

  testWidgets('改名：送出去头尾空白的名称；重名与空的不能保存；后端拒绝时写出原因', (tester) async {
    final sent = <String>[];
    var reject = false;
    await _pump(
      tester,
      summary: _summary([_member(), _member(sid: 's_fe', name: '前端开发')]),
      onRename: (name) async {
        if (reject) throw const ApiError('团队中已有名为「界面」的成员，请使用其他名称', 400);
        sent.add(name);
      },
    );
    final field = find.descendant(
      of: find.byKey(const ValueKey('member-name-field')),
      matching: find.byType(EditableText),
    );
    TapButton save() => tester.widget<TapButton>(find.widgetWithText(TapButton, '保存名称'));
    expect(save().onPressed, isNull, reason: '没改时不能保存');

    await tester.enterText(field, ' 前端开发 ');
    await tester.pump();
    expect(find.text('名称已被使用'), findsOneWidget);
    expect(save().onPressed, isNull);

    await tester.enterText(field, '   ');
    await tester.pump();
    expect(find.text('请输入名称'), findsOneWidget);

    await tester.enterText(field, '  接口开发  ');
    await tester.pump();
    expect(save().onPressed, isNotNull);
    await tester.tap(find.widgetWithText(TapButton, '保存名称'));
    await tester.pumpAndSettle();
    expect(sent, ['接口开发']);

    reject = true;
    await tester.enterText(field, '界面');
    await tester.pump();
    await tester.tap(find.widgetWithText(TapButton, '保存名称'));
    await tester.pumpAndSettle();
    expect(find.text('保存失败：团队中已有名为「界面」的成员，请使用其他名称'), findsOneWidget);
  });

  testWidgets('读屏：名称栏自成一个节点，「保存名称」按钮与「成员信息」标题不并进输入框', (tester) async {
    final semantics = tester.ensureSemantics();
    await _pump(tester, onRename: (_) async {});
    expect(find.bySemanticsLabel('保存名称'), findsOneWidget);
    expect(find.bySemanticsLabel('成员信息'), findsOneWidget);
    final field = tester.getSemantics(
      find.descendant(of: find.byKey(const ValueKey('member-name-field')), matching: find.byType(EditableText)),
    );
    expect(field.label, isNot(contains('保存名称')));
    semantics.dispose();
  });

  testWidgets('临时统筹的名称唯读：没有名称栏，写出名称', (tester) async {
    await _pump(
      tester,
      member: _member(name: '临时统筹', role: 'acting_leader', seat: 'deputy'),
      onRename: (_) async {},
    );
    expect(find.byKey(const ValueKey('member-name-field')), findsNothing);
    expect(find.text('临时统筹'), findsWidgets);
  });

  testWidgets('评价：只显示最新一则，历史收合成「历史评价（11）」，展开后分页', (tester) async {
    final reviews = [for (var i = 0; i < 12; i++) _review(i, at: testNow - i * 60000)];
    await _pump(tester, member: _member(reviewCount: 12), reviews: reviews);
    expect(find.text('第 0 次评价'), findsOneWidget);
    expect(find.text('第 1 次评价'), findsNothing);
    final history = find.text('历史评价（11）');
    expect(history, findsOneWidget);
    await tester.tap(history);
    await tester.pumpAndSettle();
    for (var i = 1; i <= 5; i++) {
      expect(find.text('第 $i 次评价'), findsOneWidget);
    }
    expect(find.text('第 6 次评价'), findsNothing);
    expect(find.text('第 1 / 3 页'), findsOneWidget);
    TapButton button(String label) => tester.widget<TapButton>(find.widgetWithText(TapButton, label));
    expect(button('上一页').onPressed, isNull);
    await tester.tap(find.widgetWithText(TapButton, '下一页'));
    await tester.pumpAndSettle();
    expect(find.text('第 2 / 3 页'), findsOneWidget);
    expect(find.text('第 6 次评价'), findsOneWidget);
    expect(find.text('第 1 次评价'), findsNothing);
    await tester.tap(find.widgetWithText(TapButton, '下一页'));
    await tester.pumpAndSettle();
    expect(find.text('第 11 次评价'), findsOneWidget);
    expect(button('下一页').onPressed, isNull);
    // 收起後再展開：停在原來那一頁。
    await tester.tap(find.text('历史评价（11）'));
    await tester.pumpAndSettle();
    expect(find.text('第 11 次评价'), findsNothing);
    await tester.tap(find.text('历史评价（11）'));
    await tester.pumpAndSettle();
    expect(find.text('第 3 / 3 页'), findsOneWidget);
    expect(find.text('第 11 次评价'), findsOneWidget);
    // 推送進來新的一則評價（評價數變了）：回到第 1 頁。
    await _pump(
      tester,
      member: _member(reviewCount: 13),
      reviews: [
        _review(12, at: testNow + 1000),
        ...reviews,
      ],
    );
    expect(find.text('第 12 次评价'), findsOneWidget);
    expect(find.text('第 1 / 3 页'), findsOneWidget);
    expect(find.text('第 0 次评价'), findsOneWidget);
  });

  testWidgets('评价只有一则时不显示历史', (tester) async {
    await _pump(
      tester,
      member: _member(reviewCount: 1),
      reviews: [_review(0, at: testNow)],
    );
    expect(find.text('第 0 次评价'), findsOneWidget);
    expect(find.textContaining('历史评价'), findsNothing);
  });
}
