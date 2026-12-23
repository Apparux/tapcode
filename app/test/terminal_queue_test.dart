// 看終端時的排隊提示（pages/session/terminal_queue.dart）與終端大小回報：
// - CLI 工作中送出的訊息在執行內核的佇列裡等這一輪結束；看終端時狀態列多一顆「排队 N 条」，點開列出每一則，工作中給
//   「插入当前回合」，佇列清空後收起。不改終端的列數：佇列從空到 1 則再清空，回報給後端的終端大小（`view`）不變。
// - 欄數改變（側欄、右側面板開合）立即回報；只有列數改變時等穩定 1.5 秒（每次變化重新計時）才回報。
import 'dart:async' show Completer;
import 'dart:io' show HttpOverrides;

import 'package:flutter/widgets.dart' show Alignment, Align, EditableText, Size, SizedBox, Text, Widget;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/steer.dart' show pendingSteer;
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/terminal_queue.dart';
import 'package:tap_code/pages/session/terminal_view.dart' show TerminalStage;
import 'package:tap_code/theme/theme.dart' show TapTheme;

import 'takeover_layout_test.dart' show TakeoverHarness;

Session _session(List<Json> queue, {String state = 'busy'}) => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '排队的消息',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': state, 'since': 1},
  'queue': queue,
});

/// 讓真的 WebSocket 與計時器各走一點時間。
Future<void> _settle(WidgetTester tester, int frames, {int ms = 100}) async {
  for (var i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(Duration(milliseconds: ms));
  }
}

Future<TakeoverHarness> _terminal(WidgetTester tester, {required bool touch, Session? session, double? width}) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final harness = await TakeoverHarness.start(tester);
  harness.echoSize = true;
  await tester.pumpWidget(_sized(harness.app(touch: touch, session: session ?? _session(const [])), width));
  await harness.waitForControl(tester, true);
  await tester.tap(find.bySemanticsLabel('终端'));
  await _settle(tester, 20);
  return harness;
}

/// 視窗大小不變、只把頁面放進較窄的一塊（像電腦開合側欄、右側面板）。
Widget _sized(Widget app, double? width) => width == null
    ? app
    : Align(
        alignment: Alignment.topLeft,
        child: SizedBox(width: width, height: 860, child: app),
      );

void main() {
  // 測試框架預設擋掉真的網路連線；這裡的會話串流接本機的假後端（[TakeoverHarness]）。
  setUpAll(() => HttpOverrides.global = null);

  test('小框的标题与摘要：几条、何时发送；第一条发送失败时写明后面的暂不发送；摘要最多 40 字', () {
    QueuedMessage item(String id, String text, [String? state]) =>
        QueuedMessage(id: id, text: text, at: 1, state: state);
    expect(
      terminalQueueHead(queue: [item('a', '整理测试'), item('b', '再跑一次')], working: true, waiting: false),
      '排队 2 条 · 本轮结束后依次发送',
    );
    expect(terminalQueueHead(queue: [item('a', '整理测试')], working: false, waiting: true), '排队 1 条 · 回应后发送');
    expect(terminalQueueHead(queue: [item('a', '整理测试')], working: false, waiting: false), '排队 1 条 · 即将发送');
    expect(
      terminalQueueHead(queue: [item('a', '整理测试', 'failed'), item('b', '再跑')], working: true, waiting: false),
      '排队 2 条 · 第 1 条发送失败，后面的消息暂不发送',
    );
    expect(
      terminalQueueHead(queue: const [], inserts: [pendingSteer('马上补日志', const [])], working: true, waiting: false),
      '排队 1 条 · 插入当前回合',
    );
    expect(
      terminalQueueHead(
        queue: [item('a', '整理测试')],
        inserts: [pendingSteer('马上补日志', const [])],
        working: true,
        waiting: false,
      ),
      '排队 2 条 · 本轮结束后依次发送',
    );
    expect(
      terminalQueueHead(
        queue: [
          QueuedMessage.fromJson({'id': 't1', 'text': '成员进展', 'at': 1, 'source': 'team', 'teamKind': 'notice'}),
          QueuedMessage.fromJson({'id': 't2', 'text': '验证完成', 'at': 2, 'source': 'team', 'teamKind': 'notice'}),
        ],
        working: true,
        waiting: false,
      ),
      '团队通知 2 条 · 待送达',
    );
    expect(
      terminalQueueHead(
        queue: [
          QueuedMessage.fromJson({
            'id': 't1',
            'text': '成员进展',
            'at': 1,
            'source': 'team',
            'teamKind': 'notice',
            'state': 'failed',
          }),
        ],
        working: true,
        waiting: false,
      ),
      '团队通知 1 条 · 发送失败',
    );
    expect(
      terminalQueueHead(
        queue: [
          QueuedMessage.fromJson({'id': 'k1', 'text': '修复测试', 'at': 1, 'source': 'team', 'teamKind': 'task'}),
        ],
        working: true,
        waiting: false,
      ),
      '团队任务 1 条 · 待送达',
    );
    expect(
      terminalQueueHead(
        queue: [
          QueuedMessage.fromJson({'id': 't1', 'text': '成员进展', 'at': 1, 'source': 'team', 'teamKind': 'notice'}),
          QueuedMessage.fromJson({'id': 'k1', 'text': '修复测试', 'at': 2, 'source': 'team', 'teamKind': 'task'}),
        ],
        working: true,
        waiting: false,
      ),
      '团队通知 1 条、团队任务 1 条 · 待送达',
    );
    // 已由待插入接管（fromQueueId 相同）的排隊項目去重，不得算成兩條。
    final promoted = pendingSteer('整理测试', const [], fromQueueId: 'a');
    expect(terminalUserQueue([item('a', '整理测试', 'sending')], [promoted]), isEmpty);
    expect(
      terminalQueueHead(queue: [item('a', '整理测试', 'sending')], inserts: [promoted], working: true, waiting: false),
      '排队 1 条 · 插入当前回合',
    );
    // 自動來源硬失敗擋住全部時，標題比照 QueuePanel 寫明處理後再發。
    expect(
      terminalQueueHead(
        queue: [
          QueuedMessage.fromJson({
            'id': 't1',
            'text': '成员进展',
            'at': 1,
            'source': 'team',
            'teamKind': 'notice',
            'state': 'failed',
            'partial': true,
          }),
          QueuedMessage.fromJson({'id': 'u1', 'text': '继续', 'at': 2, 'source': 'user', 'state': 'pending'}),
        ],
        working: true,
        waiting: false,
      ),
      '排队 1 条 · 团队通知发送失败，处理后再发',
    );
    expect(
      teamQueueChipLabel([
        QueuedMessage.fromJson({'id': 'k1', 'text': '派工', 'at': 1, 'source': 'team', 'teamKind': 'task'}),
      ]),
      '团队任务 1 条',
    );
    expect(
      teamQueueChipLabel([
        QueuedMessage.fromJson({'id': 't1', 'text': '通知', 'at': 1, 'source': 'team', 'teamKind': 'notice'}),
        QueuedMessage.fromJson({'id': 'k1', 'text': '派工', 'at': 2, 'source': 'team', 'teamKind': 'task'}),
      ]),
      '团队消息 2 条',
    );
    expect(queueBrief('整理\n  测试'), '整理 测试');
    expect(queueBrief('长' * 60), '${'长' * 40}…');
  });

  // 電腦點進終端即直接鍵入（輸入卡收起）；觸控螢幕看終端時輸入卡還在。
  for (final touch in [false, true]) {
    testWidgets('看终端时（${touch ? '触屏，输入卡在' : '电脑，直接键入'}）：状态栏显示「排队 N 条」，点开列出与插入；送出后收起；终端大小不变', (tester) async {
      final harness = await _terminal(tester, touch: touch);
      expect(harness.views, isNotEmpty, reason: '看终端时回报大小');
      final before = harness.views.last;
      final sent = harness.views.length;
      expect(find.text('排队 1 条'), findsNothing);

      // 工作中送出一則：進了執行內核的佇列。
      await tester.pumpWidget(
        harness.app(
          touch: touch,
          session: _session(const [
            {'id': 'q1', 'text': '把测试也跑一遍', 'at': 2},
          ]),
        ),
      );
      await _settle(tester, 30);
      expect(find.text('排队 1 条'), findsOneWidget);
      expect(harness.views.length, sent, reason: '排队的消息不改变终端的大小');
      await tester.tap(find.text('排队 1 条'));
      // 等待超過 1.5 秒列數回報穩定延遲，確認小框展開亦不改變終端大小。
      await _settle(tester, 20);
      expect(find.text('排队 1 条 · 本轮结束后依次发送'), findsOneWidget);
      expect(find.text('把测试也跑一遍'), findsOneWidget);
      expect(find.bySemanticsLabel('插入当前回合'), findsWidgets);
      expect(harness.views.length, sent, reason: '小框打开不改变终端的大小');

      // 這一輪結束、送出：膠囊與小框收起，終端大小仍不變。
      await tester.pumpWidget(
        harness.app(
          touch: touch,
          session: _session(const [], state: 'idle'),
        ),
      );
      await _settle(tester, 30);
      expect(find.text('排队 1 条'), findsNothing);
      expect(find.text('把测试也跑一遍'), findsNothing);
      expect(harness.views.length, sent);
      expect(harness.views.last, before);
      await harness.close(tester);
    });
  }

  testWidgets('视窗大小不变、终端区变窄（侧栏或右侧面板开合）：栏数改变立即回报', (tester) async {
    final harness = await _terminal(tester, touch: false, width: 1280);
    final sent = harness.views.length;
    final before = harness.views.last;
    await tester.pumpWidget(_sized(harness.app(touch: false, session: _session(const [])), 900));
    await _settle(tester, 6);
    expect(harness.views.length, sent + 1, reason: '600 ms 内回报');
    expect(harness.views.last.cols, lessThan(before.cols));
    await harness.close(tester);
  });

  testWidgets('只有行数改变（输入卡逐行变高、提示行）：每次变化重新计时，停止变化 1.5 秒后才回报一次；一直变化时最长 5 秒', (tester) async {
    final harness = await _terminal(tester, touch: true);
    final sent = harness.views.length;
    final before = harness.views.last;
    // 直接照終端區量到的大小通知頁面（跟輸入卡每長一行、提示列出現時一樣，只改列數）。
    void fit(int rows) => tester.widget<TerminalStage>(find.byType(TerminalStage)).onFit(before.cols, rows);
    for (final rows in [before.rows - 1, before.rows - 2, before.rows - 3]) {
      fit(rows);
      await _settle(tester, 5);
    }
    // 第一次變化後已過 1.5 秒，但最後一次變化後才 0.5 秒：不回報。
    await _settle(tester, 5);
    expect(harness.views.length, sent, reason: '还在变化、未稳定 1.5 秒不回报');
    await _settle(tester, 8);
    expect(harness.views.length, sent + 1, reason: '稳定后回报一次：${harness.views}');
    expect(harness.views.last, (cols: before.cols, rows: before.rows - 3));

    // 一直變化（每 400 ms 一次，不回到已回報的大小）：從第一次變化起最多 5 秒就回報。
    final again = harness.views.length;
    var rows = before.rows - 3;
    for (var i = 0; i < 15; i++) {
      fit(rows = rows == before.rows - 4 ? before.rows - 5 : before.rows - 4);
      await _settle(tester, 4);
    }
    expect(harness.views.length, greaterThan(again), reason: '最长 5 秒内回报');
    await harness.close(tester);
  });

  testWidgets('看终端时只有团队通知：状态栏仍显示胶囊，点开提示团队通知待送达，清空后收起且终端大小不变', (tester) async {
    final harness = await _terminal(tester, touch: false);
    final before = harness.views.last;
    final sent = harness.views.length;
    expect(find.text('团队通知 2 条'), findsNothing);

    await tester.pumpWidget(
      harness.app(
        touch: false,
        session: _session(const [
          {'id': 't1', 'text': '后端开发已完成', 'at': 2, 'source': 'team', 'teamKind': 'notice'},
          {'id': 't2', 'text': '前端验证通过', 'at': 3, 'source': 'team', 'teamKind': 'notice'},
        ]),
      ),
    );
    await _settle(tester, 30);
    expect(find.text('团队通知 2 条'), findsOneWidget);
    expect(harness.views.length, sent, reason: '团队通知胶囊不改变终端大小');

    await tester.tap(find.text('团队通知 2 条'));
    // 等待超過 1.5 秒穩定延遲，確認小框展開不觸發終端尺寸回報。
    await _settle(tester, 20);
    expect(find.text('团队通知 2 条 · 待送达'), findsOneWidget);
    expect(find.text('详情与重发请在对话中处理'), findsOneWidget);
    expect(find.textContaining('团队通知 2 条待送达'), findsNothing);
    expect(harness.views.length, sent);

    // 清空后膠囊與小框一併收起，終端大小仍不變。
    await tester.pumpWidget(harness.app(touch: false, session: _session(const [], state: 'idle')));
    await _settle(tester, 30);
    expect(find.text('团队通知 2 条'), findsNothing);
    expect(find.text('团队通知 2 条 · 待送达'), findsNothing);
    expect(harness.views.length, sent);
    expect(harness.views.last, before);
    await harness.close(tester);
  });

  testWidgets('看终端时计入 ⚡ 待插入并与排队、团队通知共存：小框标示与对话气泡一致且终端大小不变', (tester) async {
    final harness = await _terminal(tester, touch: true);
    harness.ackSubmits = true;
    final before = harness.views.last;
    final sent = harness.views.length;

    // 1. 只有 ⚡ 待插入：在輸入框輸入後點「插入当前回合」，狀態列計入條數顯示「排队 1 条」。
    final field = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));
    await tester.tap(field);
    await tester.enterText(field, '优先排查登录超时');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('插入当前回合'));
    await _settle(tester, 10);

    expect(find.text('排队 1 条'), findsOneWidget);
    expect(harness.views.length, sent, reason: '待插入胶囊不改变终端大小');
    await tester.tap(find.text('排队 1 条'));
    await _settle(tester, 20);
    expect(find.text('排队 1 条 · 插入当前回合'), findsOneWidget);
    expect(find.textContaining('插入当前回合', findRichText: true), findsWidgets);
    expect(find.textContaining('优先排查登录超时', findRichText: true), findsOneWidget);
    // 只有待插入、沒有排隊與團隊通知時，不顯示團隊通知說明。
    expect(find.textContaining('另有团队通知'), findsNothing);
    expect(harness.views.length, sent, reason: '待插入小框打开不改变终端大小');

    // 2. 再推入 1 則個人排隊與 2 則團隊通知：膠囊計入為「排队 2 条」，小框同時列出待插入、排隊與底部團隊通知行。
    await tester.pumpWidget(
      harness.app(
        touch: true,
        session: _session(const [
          {'id': 'q1', 'text': '下一轮补测试', 'at': 4},
          {'id': 't1', 'text': '成员进展 1', 'at': 5, 'source': 'team', 'teamKind': 'notice'},
          {'id': 't2', 'text': '成员进展 2', 'at': 6, 'source': 'team', 'teamKind': 'notice'},
        ]),
      ),
    );
    await _settle(tester, 20);
    expect(find.text('排队 2 条'), findsOneWidget);
    expect(find.text('排队 2 条 · 本轮结束后依次发送'), findsOneWidget);
    expect(find.textContaining('优先排查登录超时', findRichText: true), findsOneWidget);
    expect(find.textContaining('下一轮补测试', findRichText: true), findsOneWidget);
    expect(find.text('另有团队通知 2 条待送达'), findsOneWidget);
    expect(find.text('编辑、删除与重发请在对话中处理'), findsOneWidget);
    expect(harness.views.length, sent);
    expect(harness.views.last, before);
    await harness.close(tester);
  });

  testWidgets('在小框点「插入当前回合」后，sending 期间与队列移除后都只计 1 条、只列 1 次，失败回滚后恢复排队列', (tester) async {
    final harness = await _terminal(tester, touch: false);
    await tester.pumpWidget(
      harness.app(
        touch: false,
        session: _session(const [
          {'id': 'q1', 'text': '把测试也跑一遍', 'at': 2, 'state': 'pending'},
        ]),
      ),
    );
    await _settle(tester, 10);
    await tester.tap(find.text('排队 1 条'));
    await _settle(tester, 5);
    expect(find.text('排队 1 条 · 本轮结束后依次发送'), findsOneWidget);

    // 1. 擋住 /send 回應，點擊小框裡的「插入当前回合」，接著模擬後端推送 q1 為 sending：必須始終維持 1 條且只列 1 次。
    final hold = Completer<void>();
    harness.api.hold = hold;
    await tester.tap(find.bySemanticsLabel('插入当前回合'));
    await _settle(tester, 3);
    await tester.pumpWidget(
      harness.app(
        touch: false,
        session: _session(const [
          {'id': 'q1', 'text': '把测试也跑一遍', 'at': 2, 'state': 'sending'},
        ]),
      ),
    );
    await _settle(tester, 3);
    expect(find.text('排队 1 条'), findsOneWidget);
    expect(find.text('排队 2 条'), findsNothing);
    expect(find.text('排队 1 条 · 插入当前回合'), findsOneWidget);
    expect(find.textContaining('把测试也跑一遍', findRichText: true), findsOneWidget);
    expect(find.textContaining('发送中', findRichText: true), findsNothing);

    // 2. 後端將 q1 移出佇列並回應 /send 後，仍維持「排队 1 条」且只列 1 次。
    await tester.pumpWidget(harness.app(touch: false, session: _session(const [])));
    hold.complete();
    harness.api.hold = null;
    await _settle(tester, 5);
    expect(find.text('排队 1 条'), findsOneWidget);
    expect(find.text('排队 2 条'), findsNothing);
    expect(find.textContaining('把测试也跑一遍', findRichText: true), findsOneWidget);

    // 3. 若 /send 失敗：回滾後排隊那一列自然恢復，仍不重複。
    await tester.pumpWidget(
      harness.app(
        touch: false,
        session: _session(const [
          {'id': 'q2', 'text': '失败回滚这条', 'at': 3, 'state': 'pending'},
        ]),
      ),
    );
    await _settle(tester, 5);
    final failHold = Completer<void>();
    harness.api.hold = failHold;
    harness.api.answer = (method, path) => path.endsWith('/send') ? const ApiError('busy', 409) : const {'ok': true};
    await tester.tap(find.bySemanticsLabel('插入当前回合'));
    await _settle(tester, 3);
    expect(find.text('排队 2 条'), findsOneWidget);
    expect(find.textContaining('失败回滚这条', findRichText: true), findsOneWidget);
    failHold.complete();
    harness.api.hold = null;
    await _settle(tester, 5);
    expect(find.text('排队 2 条'), findsOneWidget);
    expect(find.textContaining('失败回滚这条', findRichText: true), findsOneWidget);
    expect(find.bySemanticsLabel('插入当前回合'), findsOneWidget);
    await harness.close(tester);
  });

  testWidgets('团队通知发送失败时小框明确写明失败原因与处理位置；硬失败挡住全部时标题同步写明', (tester) async {
    final harness = await _terminal(tester, touch: false);
    // 1. 非硬失敗：使用者訊息照常排隊，底部危險紅寫明團隊通知發送失敗並在對話中處理。
    await tester.pumpWidget(
      harness.app(
        touch: false,
        session: _session(const [
          {'id': 'q1', 'text': '我的排队消息', 'at': 2, 'source': 'user', 'state': 'pending'},
          {'id': 't1', 'text': '成员进展', 'at': 3, 'source': 'team', 'teamKind': 'notice', 'state': 'failed'},
        ]),
      ),
    );
    await _settle(tester, 10);
    expect(find.bySemanticsLabel('排队 1 条，有发送失败，查看'), findsOneWidget);
    await tester.tap(find.text('排队 1 条'));
    await _settle(tester, 5);
    expect(find.text('排队 1 条 · 本轮结束后依次发送'), findsOneWidget);
    final failNoteFinder = find.text('另有团队通知 1 条发送失败，请在对话中处理');
    expect(failNoteFinder, findsOneWidget);
    final failText = tester.widget<Text>(failNoteFinder);
    final ctx = tester.element(failNoteFinder);
    expect(failText.style?.color, TapTheme.colorsOf(ctx).destructive);

    // 2. 硬失敗（partial: true 擋住全部）：標題亦改為「团队通知发送失败，处理后再发」。
    await tester.pumpWidget(
      harness.app(
        touch: false,
        session: _session(const [
          {'id': 'q1', 'text': '我的排队消息', 'at': 2, 'source': 'user', 'state': 'pending'},
          {
            'id': 't1',
            'text': '成员进展',
            'at': 3,
            'source': 'team',
            'teamKind': 'notice',
            'state': 'failed',
            'partial': true,
          },
          {'id': 't2', 'text': '后续进展', 'at': 4, 'source': 'team', 'teamKind': 'notice', 'state': 'pending'},
        ]),
      ),
    );
    await _settle(tester, 5);
    expect(find.text('排队 1 条 · 团队通知发送失败，处理后再发'), findsOneWidget);
    expect(find.text('另有团队通知 2 条（其中 1 条发送失败），请在对话中处理'), findsOneWidget);
    await harness.close(tester);
  });

  testWidgets('成员会话的团队任务显示为「团队任务」，与通知混合时胶囊写「团队消息」，失败与底部说明不矛盾', (tester) async {
    final harness = await _terminal(tester, touch: false);
    // 1. 僅有派工（teamKind: task）。
    await tester.pumpWidget(
      harness.app(
        touch: false,
        session: _session(const [
          {'id': 'k1', 'text': '请处理接口重构', 'at': 2, 'source': 'team', 'teamKind': 'task', 'state': 'pending'},
        ]),
      ),
    );
    await _settle(tester, 10);
    expect(find.text('团队任务 1 条'), findsOneWidget);
    expect(find.text('团队通知 1 条'), findsNothing);
    await tester.tap(find.text('团队任务 1 条'));
    await _settle(tester, 5);
    expect(find.text('团队任务 1 条 · 待送达'), findsOneWidget);
    expect(find.text('详情与重发请在对话中处理'), findsOneWidget);

    // 2. 僅有派工且發送失敗：標題寫「发送失败」，底部不出現矛盾的「待送达」。
    await tester.pumpWidget(
      harness.app(
        touch: false,
        session: _session(const [
          {'id': 'k1', 'text': '请处理接口重构', 'at': 2, 'source': 'team', 'teamKind': 'task', 'state': 'failed'},
        ]),
      ),
    );
    await _settle(tester, 5);
    expect(find.bySemanticsLabel('团队任务 1 条，有发送失败，查看'), findsOneWidget);
    expect(find.text('团队任务 1 条 · 发送失败'), findsOneWidget);
    expect(find.text('详情与重发请在对话中处理'), findsOneWidget);
    expect(find.textContaining('待送达'), findsNothing);

    // 3. 通知與任務混合：膠囊寫「团队消息 2 条」，標題分段寫「团队通知 1 条、团队任务 1 条 · 待送达」。
    await tester.pumpWidget(
      harness.app(
        touch: false,
        session: _session(const [
          {'id': 't1', 'text': '进展通知', 'at': 2, 'source': 'team', 'teamKind': 'notice', 'state': 'pending'},
          {'id': 'k1', 'text': '派工任务', 'at': 3, 'source': 'team', 'teamKind': 'task', 'state': 'pending'},
        ]),
      ),
    );
    await _settle(tester, 5);
    expect(find.text('团队消息 2 条'), findsOneWidget);
    expect(find.text('团队通知 1 条、团队任务 1 条 · 待送达'), findsOneWidget);
    await harness.close(tester);
  });
}
