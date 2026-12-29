// 成員會話與一般會話中 Tap-Code 系統訊息呈現測試：
// 1. 整則系統訊息（角色說明已更新、團隊規則已更新、資源提醒、驗證結果、續段）以預設收合的 TeamNoticeCard 顯示，點「原文」展開；
// 2. 前言＋派工內容（含「以下是本次的消息：」與「以下是用户的消息：」）保留正文氣泡並於下方折疊前言；
// 3. 連在一起的兩種系統訊息（角色說明已更新＋團隊通知、團隊規則已更新＋角色說明已更新）沿用統籌頁小標寫法；
// 4. 使用者自行輸入以「【Tap-Code 」開頭的文字仍照原樣畫成使用者氣泡；
// 5. 唯讀成員過程檢視（TranscriptPeek）同樣套用系統訊息分離呈現。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/composer.dart' show HistoryState;
import 'package:tap_code/logic/inspector.dart' show clearInspectorViews;
import 'package:tap_code/logic/team.dart' show TeamSummary;
import 'package:tap_code/logic/team_session.dart'
    show
        teamBriefingHead,
        teamContinuedHead,
        teamHandoffHead,
        teamNoticeHead,
        teamPrivateReviewHead,
        teamRoleHead,
        teamRoleUpdatedHead,
        teamUserLine,
        teamVerifyHead;
import 'package:tap_code/logic/transcript.dart' show TranscriptEvent;
import 'package:tap_code/pages/session/queue_panel.dart' show QueuePanel;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/transcript_peek.dart';
import 'package:tap_code/pages/team/team_notice.dart' show TeamNoticeCard, TeamPrefaceNote;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'conversation_test.dart' show Fixed;
import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;
import 'test_now.dart' show testNow;

int get _now => testNow;

// 直接寫出後端實際送出的固定標頭與成員分隔行，確保本測試檔可直接套到 main 驗證失敗。
const _rulesHead = '【Tap-Code 团队规则】';
const _rulesUpdatedHead = '【Tap-Code 团队规则已更新】';
const _resourceHead = '【Tap-Code 资源】';
const _memberLine = '以下是本次的消息：';

class _FakeMemberApi extends FakeApi {
  _FakeMemberApi(this.events, {this.teamEvents = const [], this.onTeamGet});

  final List<Map<String, Object?>> events;
  final List<Map<String, Object?>> teamEvents;
  final Object? Function(String path)? onTeamGet;
  final teamCalls = <String>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path.endsWith('/transcript')) {
      return <String, Object?>{
        'parser': 1,
        'available': true,
        'agentSessionId': 'conv_1',
        'start': 0,
        'cursor': 100,
        'size': 100,
        'more': false,
        'events': events,
      } as T;
    }
    if (path.startsWith('/teams/')) {
      teamCalls.add(path);
      if (onTeamGet != null) {
        final custom = onTeamGet!(path);
        if (custom is Exception) throw custom;
        if (custom != null) return custom as T;
      }
      if (teamEvents.isNotEmpty) {
        return <String, Object?>{'lastSeq': teamEvents.length, 'events': teamEvents, 'tasks': const <Object?>[]} as T;
      }
    }
    if (path.contains('/changes') || path.contains('/git') || path.contains('/files')) {
      return <String, Object?>{} as T;
    }
    return super.get<T>(path, wait: wait);
  }
}

class _FakeMemberSpace extends ServerSpace {
  _FakeMemberSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _FakeMemberApi fake;

  @override
  Api get api => fake;
}

Session _session({String id = 's_member', String? teamId = 'team_1'}) => Session(
  id: id,
  agent: 'claude',
  projectId: 'p1',
  title: teamId == null ? '普通会话' : '开发组-前端开发',
  status: 'running',
  createdAt: _now - 600000,
  teamId: teamId,
  cli: CliState(state: 'idle', since: _now - 5000),
);

Widget _host(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: false,
    child: TapThemeScope(brightness: Brightness.light, child: inner!),
  ),
  home: Scaffold(body: child),
);

Future<void> _mountSession(
  WidgetTester tester, {
  required _FakeMemberSpace space,
  required Session session,
  bool visible = true,
}) async {
  // 清單只建看得到的幾項：高一些，整段對話才都在樹上。
  tester.view.physicalSize = const Size(1280, 1400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    _host(
      SessionScreen(
        space: space,
        session: session,
        now: _now,
        waiting: 0,
        visible: visible,
        onScreen: visible,
        current: visible,
        onMenu: () {},
        onMissing: (_) {},
      ),
    ),
  );
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 內容不滿一頁時沒有縮影：把畫面縮矮，縮影（讀屏也讀得到各輪）才會出現。
Future<void> _shortView(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 460);
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _unmount(WidgetTester tester, _FakeMemberSpace space) async {
  await tester.pumpWidget(const SizedBox());
  // 讓 SessionScreen 內建的 10 秒連線逾時與清理計時器結束。
  await tester.pump(const Duration(seconds: 12));
  space.dispose();
}

void main() {
  tearDown(() {
    clearInspectorViews();
  });

  testWidgets('成员会话整则系统消息：角色说明已更新、团队规则已更新、资源提醒、验证结果、续页均画成默认收合卡片并可展开原文', (tester) async {
    final events = <Map<String, Object?>>[
      {
        'kind': 'user',
        'uuid': 'u1',
        'at': _now - 50000,
        'text': '$teamRoleUpdatedHead\n负责前端界面与交互开发，按设计规格实现。\n\n$_memberLine',
      },
      {'kind': 'assistant', 'uuid': 'a1', 'at': _now - 49000, 'text': '已收到角色说明更新。'},
      {
        'kind': 'user',
        'uuid': 'u2',
        'at': _now - 40000,
        'text': '$_rulesUpdatedHead\n- 不要发起验证（team verify）\n- 不要推送到远程仓库\n\n$_memberLine',
      },
      {'kind': 'assistant', 'uuid': 'a2', 'at': _now - 39000, 'text': '已收到团队规则更新。'},
      {
        'kind': 'user',
        'uuid': 'u3',
        'at': _now - 30000,
        'text': '$_resourceHead本会话有 2 个进程超过内存上限（2 GB），已被系统结束。编译、测试与预览请放到编译机执行。',
      },
      {'kind': 'assistant', 'uuid': 'a3', 'at': _now - 29000, 'text': '后续重活放到编译机执行。'},
      {
        'kind': 'user',
        'uuid': 'u4',
        'at': _now - 20000,
        'text':
            '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟\n\n```text\n1. error: 断言失败\n```\n\n日志：`/var/lib/tap-code/verify/x.log`',
      },
      {'kind': 'assistant', 'uuid': 'a4', 'at': _now - 19000, 'text': '开始排查失败原因。'},
      {'kind': 'user', 'uuid': 'u5', 'at': _now - 10000, 'text': '$teamContinuedHead\n续段补充说明内容。\n\n$_memberLine'},
      {'kind': 'assistant', 'uuid': 'a5', 'at': _now - 9000, 'text': '已读完续段。'},
    ];
    final space = _FakeMemberSpace(_FakeMemberApi(events));
    await _mountSession(tester, space: space, session: _session());

    final cards = tester.widgetList<TeamNoticeCard>(find.byType(TeamNoticeCard)).toList();
    expect(cards.length, 5);
    expect(cards.every((c) => c.source == '团队发送'), isTrue);
    expect(cards.map((c) => c.title).toSet(), {'角色说明已更新', '团队规则已更新', '资源提醒', '验证结果', '附加内容（续）'});

    // 預設皆收合原文，不展開成大段使用者氣泡。
    expect(find.textContaining('按设计规格实现', findRichText: true), findsNothing);
    expect(find.textContaining('不要推送到远程仓库', findRichText: true), findsNothing);
    expect(find.textContaining('超过内存上限', findRichText: true), findsNothing);
    expect(find.textContaining('error: 断言失败', findRichText: true), findsNothing);
    expect(find.textContaining('续段补充说明内容', findRichText: true), findsNothing);

    // 展開「团队规则已更新」的原文並收起確認。
    final rulesCard = find.byWidgetPredicate((w) => w is TeamNoticeCard && w.title == '团队规则已更新');
    expect(rulesCard, findsOneWidget);
    final toggle = find.descendant(of: rulesCard, matching: find.bySemanticsLabel('展开原文'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pump();
    expect(find.textContaining('不要推送到远程仓库', findRichText: true), findsOneWidget);

    await tester.tap(find.descendant(of: rulesCard, matching: find.bySemanticsLabel('收起原文')));
    await tester.pump();
    expect(find.textContaining('不要推送到远程仓库', findRichText: true), findsNothing);

    // 輪次導覽顯示各系統訊息標題，不顯示原始【Tap-Code …】全文。
    await _shortView(tester);
    expect(find.semantics.byLabel(RegExp('^第 1 轮：角色说明已更新')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 2 轮：团队规则已更新')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 3 轮：资源提醒')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 4 轮：验证结果 · 后端测试 · 失败')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 5 轮：附加内容（续）')), findsOne);

    await _unmount(tester, space);
  });

  testWidgets('成员会话前言加派工：保留派工正文气泡，前言收在气球下方并可展开查看原文', (tester) async {
    final events = <Map<String, Object?>>[
      {
        'kind': 'user',
        'uuid': 'u1',
        'at': _now - 30000,
        'text': '$_rulesHead\n- 不要推送到远程仓库\n\n$teamRoleHead\n负责前端开发\n\n$_memberLine\n[团队任务 T10] 补齐成员系统消息卡片',
      },
      {'kind': 'assistant', 'uuid': 'a1', 'at': _now - 29000, 'text': '收到任务 T10，开始处理。'},
      {
        'kind': 'user',
        'uuid': 'u2',
        'at': _now - 10000,
        'text': '$teamBriefingHead你是团队「核心组」的成员。\n\n$teamUserLine\n请先检查构建脚本',
      },
      {'kind': 'assistant', 'uuid': 'a2', 'at': _now - 9000, 'text': '正在检查构建脚本。'},
    ];
    final space = _FakeMemberSpace(_FakeMemberApi(events));
    await _mountSession(tester, space: space, session: _session());

    // 正文照常顯示，前言不混入氣泡。
    expect(find.textContaining('[团队任务 T10] 补齐成员系统消息卡片', findRichText: true), findsOneWidget);
    expect(find.textContaining('请先检查构建脚本', findRichText: true), findsOneWidget);
    expect(find.textContaining('不要推送到远程仓库', findRichText: true), findsNothing);
    expect(find.textContaining('你是团队「核心组」的成员', findRichText: true), findsNothing);

    final notes = tester.widgetList<TeamPrefaceNote>(find.byType(TeamPrefaceNote)).toList();
    expect(notes.length, 2);
    expect(notes.map((n) => n.label).toSet(), {'附带团队规则与角色说明', '附带团队说明'});
    expect(notes.every((n) => n.source == '团队随你的消息发送'), isTrue);

    // 點擊「展开团队附带：团队规则与角色说明」展開卡片，內部規則與角色列預設收起，點擊各列展開查看內容。
    await tester.tap(find.bySemanticsLabel('展开团队附带：团队规则与角色说明'));
    await tester.pump();
    expect(find.textContaining('团队随你的消息发送', findRichText: true), findsOneWidget);
    expect(find.textContaining('Tap-Code', findRichText: true), findsNothing);
    expect(find.textContaining('不要推送到远程仓库', findRichText: true), findsNothing);
    expect(find.textContaining('负责前端开发', findRichText: true), findsNothing);
    final rulesRow = find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.button == true && w.properties.label == '团队规则',
    );
    final roleRow = find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.button == true && w.properties.label == '角色说明',
    );
    expect(tester.widget<Semantics>(rulesRow).properties.expanded, isFalse);
    await tester.tap(rulesRow);
    await tester.pump();
    expect(tester.widget<Semantics>(rulesRow).properties.expanded, isTrue);
    expect(find.textContaining('不要推送到远程仓库', findRichText: true), findsOneWidget);
    expect(tester.widget<Semantics>(roleRow).properties.expanded, isFalse);
    await tester.tap(roleRow);
    await tester.pump();
    expect(tester.widget<Semantics>(roleRow).properties.expanded, isTrue);
    expect(find.textContaining('负责前端开发', findRichText: true), findsOneWidget);

    // 輪次導覽顯示派工正文而非前言。
    await _shortView(tester);
    expect(find.semantics.byLabel(RegExp('^第 1 轮：\\[团队任务 T10\\] 补齐成员系统消息卡片')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 2 轮：请先检查构建脚本')), findsOne);

    await _unmount(tester, space);
  });

  testWidgets('连在一起的两种系统消息：小标沿用「附带角色说明更新与 2 条成员进展」等写法', (tester) async {
    const notice =
        '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
        '1. 「后端开发」完成了 T01 的一轮工作\n'
        '2. 「测试」完成了 T02 的一轮工作\n'
        '接下来：\n- 检查结果';
    final events = <Map<String, Object?>>[
      {'kind': 'user', 'uuid': 'u1', 'at': _now - 40000, 'text': '$teamRoleUpdatedHead\n负责前端\n\n$notice'},
      {'kind': 'assistant', 'uuid': 'a1', 'at': _now - 39000, 'text': '收到更新与通知。'},
      {
        'kind': 'user',
        'uuid': 'u2',
        'at': _now - 25000,
        'text': '$teamRoleUpdatedHead\n负责前端\n\n$notice\n\n$_memberLine\n请继续跟进',
      },
      {'kind': 'assistant', 'uuid': 'a2', 'at': _now - 24000, 'text': '好的，继续跟进。'},
      {
        'kind': 'user',
        'uuid': 'u3',
        'at': _now - 10000,
        'text': '$_rulesUpdatedHead\n- 严禁强制推送\n\n$teamRoleUpdatedHead\n负责前端与测试\n\n$_memberLine',
      },
      {'kind': 'assistant', 'uuid': 'a3', 'at': _now - 9000, 'text': '已同步规则与角色。'},
    ];
    final space = _FakeMemberSpace(_FakeMemberApi(events));
    await _mountSession(tester, space: space, session: _session());

    final cards = tester.widgetList<TeamNoticeCard>(find.byType(TeamNoticeCard)).toList();
    expect(cards.length, 2);
    expect(cards.any((c) => c.title == '团队通知' && c.label == '团队通知 · 2 条成员进展 · 附带角色说明更新'), isTrue);
    expect(cards.any((c) => c.title == '团队规则已更新与角色说明已更新' && c.label == '团队规则已更新与角色说明已更新'), isTrue);

    final note = tester.widget<TeamPrefaceNote>(find.byType(TeamPrefaceNote));
    expect(note.label, '附带角色说明更新与 2 条成员进展');
    expect(find.textContaining('请继续跟进', findRichText: true), findsOneWidget);

    await _unmount(tester, space);
  });

  testWidgets('你自己打的以「【Tap-Code 」开头的字仍照原样显示为气泡；一般会话的系统消息同样分离显示', (tester) async {
    const typedDirect = '$teamRoleUpdatedHead\n这句话是什么意思？';
    const typedAtMember = '$teamNoticeHead我贴了一条原文想问细节';
    const middleMention = '请看$_rulesHead这一段说明';

    final memberEvents = <Map<String, Object?>>[
      // 紀錄裡換行可能變成空白，仍應比對成功照原樣畫成氣泡。
      {'kind': 'user', 'uuid': 'u1', 'at': _now - 30000, 'text': typedDirect.replaceAll('\n', ' ')},
      {'kind': 'assistant', 'uuid': 'a1', 'at': _now - 29000, 'text': '这是角色说明更新的标题。'},
      {'kind': 'user', 'uuid': 'u2', 'at': _now - 20000, 'text': typedAtMember},
      {'kind': 'assistant', 'uuid': 'a2', 'at': _now - 19000, 'text': '好的，我来解释。'},
      {'kind': 'user', 'uuid': 'u3', 'at': _now - 10000, 'text': middleMention},
      {'kind': 'assistant', 'uuid': 'a3', 'at': _now - 9000, 'text': '已阅读该段说明。'},
    ];
    final space = _FakeMemberSpace(_FakeMemberApi(memberEvents));
    space.composerHistory('s_member').value = const HistoryState(entries: [typedDirect]);
    space.composerHistory('team:team_1').value = const HistoryState(entries: ['@前端开发 $typedAtMember']);
    await _mountSession(tester, space: space, session: _session());

    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(find.byType(TeamPrefaceNote), findsNothing);
    expect(find.textContaining('这句话是什么意思？', findRichText: true), findsOneWidget);
    expect(find.textContaining('我贴了一条原文想问细节', findRichText: true), findsOneWidget);
    expect(find.textContaining('请看$_rulesHead这一段说明', findRichText: true), findsOneWidget);
    await _shortView(tester);
    expect(find.semantics.byLabel(RegExp('^第 1 轮：${RegExp.escape(teamRoleUpdatedHead)}')), findsOne);
    await _unmount(tester, space);

    // 一般會話（非團隊成員）收到以「【Tap-Code 」開頭的系統訊息亦畫成系統卡片。
    final plainSpace = _FakeMemberSpace(
      _FakeMemberApi([
        {'kind': 'user', 'uuid': 'p1', 'at': _now - 10000, 'text': '$teamVerifyHead前端测试 · 通过 · 用时 2 分钟'},
        {'kind': 'assistant', 'uuid': 'pa1', 'at': _now - 9000, 'text': '验证已通过。'},
      ]),
    );
    await _mountSession(
      tester,
      space: plainSpace,
      session: _session(id: 's_plain', teamId: null),
    );
    final verifyCard = tester.widget<TeamNoticeCard>(find.byType(TeamNoticeCard));
    expect(verifyCard.title, '验证结果');
    expect(verifyCard.label, '验证结果 · 前端测试 · 通过');
    await _unmount(tester, plainSpace);
  });

  testWidgets('唯读查看过程（TranscriptPeek）同样将成员系统消息与派工正文分开显示', (tester) async {
    final feed = Fixed([
      TranscriptEvent.fromJson({
        'kind': 'user',
        'uuid': 'u1',
        'at': _now - 20000,
        'text': '$_rulesHead\n- 不要推送\n\n$teamRoleHead\n负责前端\n\n$_memberLine\n[团队任务 T1] 实现功能',
      })!,
      TranscriptEvent.fromJson({'kind': 'assistant', 'uuid': 'a1', 'at': _now - 19000, 'text': '开始实现功能。'})!,
      TranscriptEvent.fromJson({
        'kind': 'user',
        'uuid': 'u2',
        'at': _now - 10000,
        'text': '$teamRoleUpdatedHead\n更新后的角色说明\n\n$_memberLine',
      })!,
      TranscriptEvent.fromJson({'kind': 'assistant', 'uuid': 'a2', 'at': _now - 9000, 'text': '收到新角色说明。'})!,
    ]);
    await tester.pumpWidget(
      _host(
        TranscriptPeek(
          feed: feed,
          cli: 'claude',
          running: false,
          onMissing: (_) {},
          onSubagent: null,
          onPreview: (_, _, _) {},
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('[团队任务 T1] 实现功能', findRichText: true), findsOneWidget);
    expect(find.byType(TeamPrefaceNote), findsOneWidget);
    expect(tester.widget<TeamPrefaceNote>(find.byType(TeamPrefaceNote)).label, '附带团队规则与角色说明');
    final card = tester.widget<TeamNoticeCard>(find.byType(TeamNoticeCard));
    expect(card.title, '角色说明已更新');
    expect(find.textContaining('更新后的角色说明', findRichText: true), findsNothing);
  });

  testWidgets('重新载入后送出历史为空：用户自己打的【Tap-Code 提问与团队时间线 user_msg 均照原样显示，不误收成卡片', (tester) async {
    const exactVerifyTypedFromTeam = '$teamVerifyHead后端测试 · 通过 · 用时 4 分钟';
    final space = _FakeMemberSpace(
      _FakeMemberApi(
        [
          {'kind': 'user', 'uuid': 'u1', 'at': _now - 30000, 'text': '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟\n这条是什么意思？'},
          {'kind': 'assistant', 'uuid': 'a1', 'at': _now - 29000, 'text': '这是验证结果。'},
          {'kind': 'user', 'uuid': 'u2', 'at': _now - 20000, 'text': '$teamRoleUpdatedHead这个标题是怎么来的？'},
          {'kind': 'assistant', 'uuid': 'a2', 'at': _now - 19000, 'text': '后端送的。'},
          {'kind': 'user', 'uuid': 'u3', 'at': _now - 10000, 'text': exactVerifyTypedFromTeam},
          {'kind': 'assistant', 'uuid': 'a3', 'at': _now - 9000, 'text': '收到你贴的这行。'},
        ],
        teamEvents: [
          {
            'seq': 1,
            'kind': 'user_msg',
            'createdAt': _now - 10000,
            'payload': {'targetSessionId': 's_member', 'text': exactVerifyTypedFromTeam},
          },
        ],
      ),
    );
    // 送出歷史完全為空（模擬網頁重載、換裝置或 App 重啟）。
    await _mountSession(tester, space: space, session: _session());

    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(find.byType(TeamPrefaceNote), findsNothing);
    expect(find.textContaining('这条是什么意思？', findRichText: true), findsOneWidget);
    expect(find.textContaining('这个标题是怎么来的？', findRichText: true), findsOneWidget);
    expect(find.textContaining(exactVerifyTypedFromTeam, findRichText: true), findsOneWidget);
    await _unmount(tester, space);
  });

  testWidgets('成员会话待发送清单剥除附带前言，仅显示正文且编辑只带入正文', (tester) async {
    const queued = '$teamRoleHead\n负责前端开发\n\n$_memberLine\n请处理登录页';
    final space = _FakeMemberSpace(_FakeMemberApi(const []));
    await _mountSession(
      tester,
      space: space,
      session: Session(
        id: 's_member',
        agent: 'claude',
        projectId: 'p1',
        title: '开发组-前端开发',
        status: 'running',
        createdAt: _now - 600000,
        teamId: 'team_1',
        cli: CliState(state: 'busy', since: _now - 5000),
        queue: [QueuedMessage(id: 'q1', text: queued, at: _now - 1000, state: 'pending', source: 'user')],
      ),
    );

    final panel = find.byType(QueuePanel);
    expect(panel, findsOneWidget);
    expect(find.descendant(of: panel, matching: find.textContaining('请处理登录页', findRichText: true)), findsOneWidget);
    expect(find.descendant(of: panel, matching: find.textContaining('负责前端开发', findRichText: true)), findsNothing);
    await _unmount(tester, space);
  });

  testWidgets('贴上资源、续段、私人评价、交接包与带日志验证结果再追问时，重载后均照原样显示为气泡', (tester) async {
    final space = _FakeMemberSpace(
      _FakeMemberApi([
        {
          'kind': 'user',
          'uuid': 'q1',
          'at': _now - 50000,
          'text': '$_resourceHead本会话有 2 个进程超过内存上限（2 GB），已被系统结束。编译、测试与预览请放到编译机执行。\n这是什么意思？',
        },
        {'kind': 'assistant', 'uuid': 'r1', 'at': _now - 49000, 'text': '说明超限了。'},
        {'kind': 'user', 'uuid': 'q2', 'at': _now - 40000, 'text': '$teamContinuedHead这个开头是什么意思？'},
        {'kind': 'assistant', 'uuid': 'r2', 'at': _now - 39000, 'text': '这是续段开头。'},
        {'kind': 'user', 'uuid': 'q3', 'at': _now - 30000, 'text': '$teamPrivateReviewHead\n这是谁发的？'},
        {'kind': 'assistant', 'uuid': 'r3', 'at': _now - 29000, 'text': '这是评价标头。'},
        {'kind': 'user', 'uuid': 'q4', 'at': _now - 20000, 'text': '$teamHandoffHead团队：甲]这是什么？'},
        {'kind': 'assistant', 'uuid': 'r4', 'at': _now - 19000, 'text': '这是交接包开头。'},
        {
          'kind': 'user',
          'uuid': 'q5',
          'at': _now - 10000,
          'text': '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟\n请看日志：/var/lib/tap-code/verify/x.log',
        },
        {'kind': 'assistant', 'uuid': 'r5', 'at': _now - 9000, 'text': '我来查看日志。'},
      ]),
    );
    await _mountSession(tester, space: space, session: _session());

    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(find.byType(TeamPrefaceNote), findsNothing);
    expect(find.textContaining('这是什么意思？', findRichText: true), findsOneWidget);
    expect(find.textContaining('这个开头是什么意思？', findRichText: true), findsOneWidget);
    expect(find.textContaining('这是谁发的？', findRichText: true), findsOneWidget);
    expect(find.textContaining('这是什么？', findRichText: true), findsOneWidget);
    expect(find.textContaining('请看日志：/var/lib/tap-code/verify/x.log', findRichText: true), findsOneWidget);
    // 沒有通過嚴格系統檢查的候選訊息時，完全不拉取團隊時間線。
    expect(space.fake.teamCalls, isEmpty);
    await _unmount(tester, space);
  });

  testWidgets('成员读取团队时间线：无候选或不可见时不请求；失败时退避、落后 lastSeq 不重复请求', (tester) async {
    const candidate = '$teamVerifyHead后端测试 · 通过 · 用时 4 分钟';

    // 1) 畫面不可見時，即使對話有系統候選訊息也不拉取團隊時間線。
    final hiddenApi = _FakeMemberApi([
      {'kind': 'user', 'uuid': 'u1', 'at': _now - 10000, 'text': candidate},
      {'kind': 'assistant', 'uuid': 'a1', 'at': _now - 9000, 'text': '好的。'},
    ], onTeamGet: (_) => <String, Object?>{'lastSeq': 10, 'events': const <Object?>[], 'tasks': const <Object?>[]});
    final hiddenSpace = _FakeMemberSpace(hiddenApi);
    hiddenSpace.teams = [
      TeamSummary.fromJson({'id': 'team_1', 'name': '开发组', 'projectId': 'p1', 'lastSeq': 10}),
    ];
    await _mountSession(tester, space: hiddenSpace, session: _session(), visible: false);
    expect(hiddenApi.teamCalls, isEmpty);
    await _unmount(tester, hiddenSpace);

    // 2) 團隊詳情回 500 失敗時退避：連續 20 次空間通知不會連續重送請求。
    final failApi = _FakeMemberApi([
      {'kind': 'user', 'uuid': 'u1', 'at': _now - 10000, 'text': candidate},
      {'kind': 'assistant', 'uuid': 'a1', 'at': _now - 9000, 'text': '好的。'},
    ], onTeamGet: (_) => const ApiError('服务器错误', 500));
    final failSpace = _FakeMemberSpace(failApi);
    failSpace.teams = [
      TeamSummary.fromJson({'id': 'team_1', 'name': '开发组', 'projectId': 'p1', 'lastSeq': 10}),
    ];
    await _mountSession(tester, space: failSpace, session: _session());
    expect(failApi.teamCalls, hasLength(1));
    for (var i = 0; i < 20; i++) {
      failSpace.putTeam(TeamSummary.fromJson({'id': 'team_1', 'name': '开发组', 'projectId': 'p1', 'lastSeq': 10}));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(failApi.teamCalls, hasLength(1));
    await _unmount(tester, failSpace);

    // 3) 伺服器回傳較舊 lastSeq 時，同一摘要序號不再重複請求；新序號進來只發一次增量請求。
    final lagApi = _FakeMemberApi([
      {'kind': 'user', 'uuid': 'u1', 'at': _now - 10000, 'text': candidate},
      {'kind': 'assistant', 'uuid': 'a1', 'at': _now - 9000, 'text': '好的。'},
    ], onTeamGet: (_) => <String, Object?>{'lastSeq': 10, 'events': const <Object?>[], 'tasks': const <Object?>[]});
    final lagSpace = _FakeMemberSpace(lagApi);
    lagSpace.teams = [
      TeamSummary.fromJson({'id': 'team_1', 'name': '开发组', 'projectId': 'p1', 'lastSeq': 10}),
    ];
    await _mountSession(tester, space: lagSpace, session: _session());
    expect(lagApi.teamCalls, ['/teams/team_1?eventsOnly=1&kind=user_msg']);
    for (var i = 0; i < 10; i++) {
      lagSpace.putTeam(TeamSummary.fromJson({'id': 'team_1', 'name': '开发组', 'projectId': 'p1', 'lastSeq': 11}));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(lagApi.teamCalls, [
      '/teams/team_1?eventsOnly=1&kind=user_msg',
      '/teams/team_1?eventsOnly=1&kind=user_msg&afterSeq=10',
    ]);
    await _unmount(tester, lagSpace);
  });

  testWidgets('成员会话：origin.sections 拆出的独立团队规则卡片与气泡下方附带规则均默认收起、点击展开、界面不含 Tap-Code', (tester) async {
    const standaloneRules = '【团队规则已更新】\n- 提交前跑齐受影响测试\n- 不得合并到 main';
    const prefRules = '【团队规则】\n- 优先在编译机运行重活';
    const prefRole = '【角色说明】\n负责前端界面与交互。';
    const dispatchBody = '[团队任务 T88] 实现规则折叠';
    final fullDispatch = '$prefRules\n\n$prefRole\n\n$_memberLine\n$dispatchBody';
    final roleStart = fullDispatch.indexOf(prefRole);
    final bodyStart = fullDispatch.indexOf(dispatchBody);

    final events = <Map<String, Object?>>[
      {
        'kind': 'user',
        'uuid': 'u1',
        'at': _now - 20000,
        'text': standaloneRules,
        'origin': {
          'source': 'tapcode',
          'kind': 'rules_update',
          'sections': [
            {'kind': 'rules_update', 'start': 0, 'end': standaloneRules.length},
          ],
        },
      },
      {'kind': 'assistant', 'uuid': 'a1', 'at': _now - 19000, 'text': '已收到规则更新。'},
      {
        'kind': 'user',
        'uuid': 'u2',
        'at': _now - 10000,
        'text': fullDispatch,
        'origin': {
          'source': 'tapcode',
          'kind': 'dispatch',
          'dispatchKind': 'task',
          'preface': {
            'kinds': ['rules', 'role'],
            'bodyStart': bodyStart,
            'body': dispatchBody,
          },
          'sections': [
            {'kind': 'rules', 'start': 0, 'end': prefRules.length},
            {'kind': 'role', 'start': roleStart, 'end': roleStart + prefRole.length},
          ],
        },
      },
      {'kind': 'assistant', 'uuid': 'a2', 'at': _now - 9000, 'text': '开始处理 T88。'},
    ];

    final space = _FakeMemberSpace(_FakeMemberApi(events));
    await _mountSession(tester, space: space, session: _session());

    // 整個頁面都不出現產品名「Tap-Code」。
    expect(find.textContaining('Tap-Code', findRichText: true), findsNothing);

    // 1) 獨立的「团队规则已更新」卡片預設收起，點擊該列可展開與收起逐條規則。
    expect(find.textContaining('提交前跑齐受影响测试', findRichText: true), findsNothing);
    final standaloneToggle = find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.button == true && w.properties.label == '团队规则已更新',
    );
    expect(standaloneToggle, findsOneWidget);
    expect(tester.widget<Semantics>(standaloneToggle).properties.expanded, isFalse);
    expect(tester.widget<Semantics>(standaloneToggle).properties.hint, '展开内容');
    await tester.ensureVisible(standaloneToggle);
    await tester.tap(standaloneToggle);
    await tester.pump();
    expect(tester.widget<Semantics>(standaloneToggle).properties.expanded, isTrue);
    expect(tester.widget<Semantics>(standaloneToggle).properties.hint, '收起内容');
    expect(find.textContaining('提交前跑齐受影响测试', findRichText: true), findsOneWidget);
    expect(find.textContaining('不得合并到 main', findRichText: true), findsOneWidget);
    await tester.tap(standaloneToggle);
    await tester.pump();
    expect(tester.widget<Semantics>(standaloneToggle).properties.expanded, isFalse);
    expect(find.textContaining('提交前跑齐受影响测试', findRichText: true), findsNothing);

    // 2) 派工氣泡下方的「团队附带：团队规则与角色说明」預設收起，展開卡片後各列再預設收起，點擊展開看內容。
    expect(find.textContaining(dispatchBody, findRichText: true), findsOneWidget);
    expect(find.textContaining('优先在编译机运行重活', findRichText: true), findsNothing);
    final prefaceTrigger = find.bySemanticsLabel('展开团队附带：团队规则与角色说明');
    expect(prefaceTrigger, findsOneWidget);
    await tester.ensureVisible(prefaceTrigger);
    await tester.tap(prefaceTrigger);
    await tester.pump();
    expect(find.textContaining('优先在编译机运行重活', findRichText: true), findsNothing);
    final rulesRow = find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.button == true && w.properties.label == '团队规则',
    );
    expect(tester.widget<Semantics>(rulesRow).properties.expanded, isFalse);
    await tester.ensureVisible(rulesRow);
    await tester.tap(rulesRow);
    await tester.pump();
    expect(tester.widget<Semantics>(rulesRow).properties.expanded, isTrue);
    expect(find.textContaining('优先在编译机运行重活', findRichText: true), findsOneWidget);

    await _unmount(tester, space);
  });
}
