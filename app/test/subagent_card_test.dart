// 對話裡開子代理的那一步（pages/session/conversation.dart 的 _SubagentCard，網頁端 Conversation.tsx 的 SubagentCard）：
// 類型、狀態（進行中、完成、中断）、說明、用了幾次工具與跑了多久、「查看过程」；對不上紀錄的寫「子代理」、不能點；
// 步驟收起來時卡片照樣列出。截圖跟網頁端量到的（measure.mjs 的 subagents 情境）比。
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_trace.dart' show TraceHead;
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show traceButton;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;

class _Feed extends ChangeNotifier implements TranscriptSource {
  _Feed(List<TranscriptEvent> list, this.subagents) : events = EventLog.of(list), timeline = buildTimeline(list);

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => false;
  @override
  bool get older => false;
  @override
  final EventLog events;
  @override
  final Timeline timeline;
  @override
  final List<Subagent> subagents;
  @override
  Future<void> loadOlder() async {}
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('沒有圖'));
}

ToolEvent _agentCall(String id, String summary, int at) =>
    ToolEvent(uuid: 'u$id', at: at, id: id, name: 'Agent', summary: summary, description: summary);

/// 這一輪開了四個子代理：第一個還在跑、第二個做完、第三個中斷，第四個對不上紀錄（舊的會話）。
List<TranscriptEvent> _events({bool earlier = false}) => [
  if (earlier) ...[
    UserEvent(uuid: 'e0', at: 100, text: '先查一遍'),
    _agentCall('toolu_old', '查旧的部分', 200),
    ResultEvent(uuid: 'e1', at: 900, id: 'toolu_old', ok: true, text: '查完了'),
    AssistantEvent(uuid: 'e2', at: 950, text: '查完了。'),
    TurnEvent(at: 960, ms: 860),
  ],
  UserEvent(uuid: 'u0', at: 1000, text: '开子代理慢慢查'),
  _agentCall('toolu_a', '查第 1 部分', 1100),
  _agentCall('toolu_b', '查第 2 部分', 1100),
  _agentCall('toolu_c', '查第 3 部分', 1100),
  _agentCall('toolu_d', '查第 4 部分', 1100),
  ResultEvent(uuid: 'r1', at: 5000, id: 'toolu_b', ok: true, text: '第 2 部分查完了。'),
  ResultEvent(uuid: 'r2', at: 6000, id: 'toolu_c', ok: false, text: '已停止。'),
];

List<Subagent> _agents(int now) => [
  Subagent.fromJson({
    'id': 'a',
    'toolUseId': 'toolu_a',
    'agentType': 'Explore',
    'description': '查第 1 部分',
    'tools': 10,
    'state': 'running',
    'startedAt': now - 9000,
    'updatedAt': now - 500,
  }),
  Subagent.fromJson({
    'id': 'b',
    'toolUseId': 'toolu_b',
    'agentType': 'Explore',
    'description': '查第 2 部分',
    'tools': 4,
    'state': 'done',
    'startedAt': 1100,
    'updatedAt': 5000,
  }),
  Subagent.fromJson({
    'id': 'c',
    'toolUseId': 'toolu_c',
    'agentType': 'general-purpose',
    'description': '查第 3 部分',
    'tools': 2,
    'state': 'stopped',
    'startedAt': 1100,
    'updatedAt': 1500,
  }),
  Subagent.fromJson({
    'id': 'old',
    'toolUseId': 'toolu_old',
    'agentType': 'Plan',
    'description': '查旧的部分',
    'tools': 1,
    'state': 'done',
    'startedAt': 200,
    'updatedAt': 900,
  }),
];

Widget _view(TranscriptSource feed, List<String> missing, {bool live = true}) => Builder(
  builder: (context) => ColoredBox(
    color: TapTheme.colorsOf(context).bg,
    child: Conversation(feed: feed, agent: 'claude', live: live, running: live, onMissing: missing.add),
  ),
);

void main() {
  for (final brightness in lightOnly) {
    testWidgets('子代理卡片（${brightness.name}）', (tester) async {
      await phone(tester);
      final now = clock.now().millisecondsSinceEpoch;
      // 截圖不放工作中的膠囊（它的用時照真的時間算，每次跑都不一樣）：會話當成已經停了；對不上紀錄的那張照
      // 「對話停了」算成中断。
      await tester.pumpWidget(wrap(_view(_Feed(_events(), _agents(now)), [], live: false), brightness));
      await tester.pump(const Duration(milliseconds: 100));
      await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/subagents_${brightness.name}.png'));
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('類型、狀態、說明、用了幾次工具；對不上紀錄的寫「子代理」、不能點；點卡片先提示', (tester) async {
    await phone(tester);
    final missing = <String>[];
    final now = clock.now().millisecondsSinceEpoch;
    await tester.pumpWidget(wrap(_view(_Feed(_events(), _agents(now)), missing), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Explore'), findsNWidgets(2));
    expect(find.text('通用'), findsOneWidget);
    expect(find.text('子代理'), findsOneWidget);
    expect(find.text('进行中'), findsNWidgets(2));
    expect(find.text('完成'), findsOneWidget);
    expect(find.text('中断'), findsOneWidget);
    expect(find.textContaining('10 次工具 · '), findsOneWidget);
    expect(find.textContaining('4 次工具 · '), findsOneWidget);
    // 對上紀錄的三張有「查看过程」，第四張沒有。
    expect(find.text('查看过程'), findsNWidgets(3));
    await tester.tap(find.bySemanticsLabel('查看子代理的过程：查第 2 部分'));
    expect(missing, ['子代理的过程']);
    await tester.tap(find.text('查第 4 部分'));
    expect(missing, ['子代理的过程']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('步驟後面插入說明仍維持展開；手動收起步驟時，開子代理的那幾步照樣列出卡片', (tester) async {
    await phone(tester);
    final now = clock.now().millisecondsSinceEpoch;
    final events = [..._events(), AssistantEvent(uuid: 'a9', at: 7000, text: '等子代理回来。')];
    await tester.pumpWidget(wrap(_view(_Feed(events, _agents(now)), []), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    // 工作中步驟後面接著一則說明文字時，最新這一段步驟維持自動展開，卡片在步驟裡只有一份。
    expect(tester.widget<TraceHead>(find.byType(TraceHead)).open, isTrue);
    expect(find.text('查看过程'), findsNWidgets(3));
    expect(find.text('子代理'), findsOneWidget);
    // 手動收起步驟：開子代理的那幾步照樣列出卡片。
    await tester.tap(traceButton());
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<TraceHead>(find.byType(TraceHead)).open, isFalse);
    expect(find.text('查看过程'), findsNWidgets(3));
    await tester.pumpWidget(const SizedBox());
  });
}
