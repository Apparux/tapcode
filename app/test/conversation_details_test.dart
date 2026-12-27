// 對話視圖的細節核對（對應網頁端 web/src/styles.css）：
// - 排第一的那一項也照它的負上外距往上挪（`.chat-list > .chat-work` 的 margin-block -5、`.chat-turn` 的 -6／-4；以前第一項的
//   間距固定是 0）：挪進清單上面的留白，上面有「读取更早的内容」時挪進它下面的 8。
// - 「还没有对话」的上下 48 是固定的 CSS 像素：電腦上乘 desktopPx（以前畫成 48 × 14/13）。
// - 下半部露出小終端時，工作膠囊那一列離對話區底邊 8（`.stage.is-peek .chat-live-bar`；以前照手機的 -4）。
// - 展開等你卡片的「拒绝并说明…」：停在最新的地方時貼著底部（followGrowth：說明欄與「拒绝并发送」
//   不被輸入卡蓋住）；往上翻閱著時卡片留在原處、說明欄往下長。這兩種捲動都不算往上翻閱，右下角不出現「回到最新」。
// - 「回到最新」的位置（`.jump-button`）：電腦離對話區右 26、底 12，手機版 16、10，34 見方（網頁端量的：電腦
//   [1220,641.2 34×34]、對話區 [272,46 1008×641.2]；手機 [352,683.6]）；固定的 CSS 像素，電腦上乘 desktopPx。
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/approval.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'approval_test.dart' show install;
import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'login_test.dart' show wrap;

/// 前面還有更早的內容（「读取更早的内容」那一列在最上面）的紀錄。
class _More extends ChangeNotifier implements TranscriptSource {
  _More(List<TranscriptEvent> list) : events = EventLog.of(list), timeline = buildTimeline(list);

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => true;
  @override
  bool get older => false;
  @override
  final EventLog events;
  @override
  final Timeline timeline;
  @override
  Future<void> loadOlder() async {}
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('沒有圖'));
  @override
  List<Subagent> get subagents => const [];
}

/// 只讀進來一輪的後半段：第一項是收起來的過程（步驟那一行）。
final _tail = [
  ToolEvent(uuid: 't1', at: 1200, id: 'x1', name: 'Bash', summary: 'npm test', description: '运行测试'),
  ResultEvent(uuid: 'r1', at: 2600, id: 'x1', ok: true, text: '12 passed'),
  AssistantEvent(uuid: 'a1', at: 3000, text: '测试都通过了。', model: 'claude-opus-5-5'),
  TurnEvent(at: 3100, ms: 2100, cost: 0.0088),
];

Widget _chat(TranscriptSource feed, {bool desk = false, bool live = false, bool peek = false, Widget? footer}) =>
    Builder(
      builder: (context) {
        final view = ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Conversation(
            key: const ValueKey('chat'),
            feed: feed,
            agent: 'claude',
            live: live,
            peek: peek,
            footer: footer,
            onMissing: (_) {},
          ),
        );
        return desk ? UiScale(touch: false, child: view) : view;
      },
    );

void main() {
  group('排第一的那一項的負上外距', () {
    testWidgets('手機：收起來的過程排第一時往上挪 5（清單上面留 46，它從 41 開始）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(_chat(Fixed(_tail)), Brightness.light));
      await tester.pumpAndSettle();
      final chat = tester.getRect(find.byKey(const ValueKey('chat')));
      final fold = tester.getRect(find.bySemanticsLabel(RegExp('^步骤：')).first);
      expect(fold.top - chat.top, closeTo(46 - 5, 0.1));
    });

    testWidgets('上面有「读取更早的内容」：第一項挪進它下面的 8（剩 3），那一列不動', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(_chat(_More(_tail)), Brightness.light));
      await tester.pumpAndSettle();
      final chat = tester.getRect(find.byKey(const ValueKey('chat')));
      final older = tester.getRect(find.text('读取更早的内容'));
      final fold = tester.getRect(find.bySemanticsLabel(RegExp('^步骤：')).first);
      // 那一列 32 高、字置中，從清單上面的 46 開始。
      expect(older.center.dy - chat.top, closeTo(46 + 16, 0.5));
      expect(fold.top - chat.top, closeTo(46 + 32 + 8 - 5, 0.1));
    });

    testWidgets('電腦：清單上面留 14，收起來的過程從 9 開始（固定的 CSS 像素，乘 desktopPx）', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(wrap(_chat(Fixed(_tail), desk: true), Brightness.light));
      await tester.pumpAndSettle();
      final chat = tester.getRect(find.byKey(const ValueKey('chat')));
      final fold = tester.getRect(find.bySemanticsLabel(RegExp('^步骤：')).first);
      expect(fold.top - chat.top, closeTo(14 - 5, 0.1));
    });
  });

  testWidgets('電腦上「还没有对话」的上下 48 是 CSS 像素：字從清單上面的 14 加 48 開始', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrap(_chat(Fixed(const []), desk: true), Brightness.light));
    await tester.pumpAndSettle();
    final chat = tester.getRect(find.byKey(const ValueKey('chat')));
    final text = tester.getRect(find.textContaining('还没有对话'));
    expect(text.top - chat.top, closeTo(14 + 48, 0.5));
  });

  testWidgets('露出小終端時工作膠囊那一列離對話區底邊 8；沒有時手機往下 4（膠囊底邊離輸入卡上緣 2）', (tester) async {
    await phone(tester);
    final busy = [UserEvent(uuid: 'u1', at: DateTime(2100).millisecondsSinceEpoch, text: '跑一下测试')];
    Future<double> gap({required bool peek}) async {
      await tester.pumpWidget(wrap(_chat(Fixed(busy), live: true, peek: peek), Brightness.light));
      await tester.pump(const Duration(milliseconds: 300));
      final chat = tester.getRect(find.byKey(const ValueKey('chat')));
      final pill = tester.getRect(find.byType(LivePill));
      return chat.bottom - pill.bottom;
    }

    expect(await gap(peek: true), closeTo(8, 0.1));
    expect(await gap(peek: false), closeTo(-4, 0.1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('展開「拒绝并说明…」：停在最新的地方時貼著底部，右下角不出現「回到最新」；之後自己往上捲才出現', (tester) async {
    await phone(tester);
    // 夠長的對話：清單捲得起來，停在最下面（等你的卡片在最下面）。
    final long = [
      for (var index = 0; index < 8; index++) ...[
        UserEvent(uuid: 'u$index', at: 1000 + index * 10, text: '第 ${index + 1} 轮的提问'),
        AssistantEvent(uuid: 'a$index', at: 1005 + index * 10, text: List.filled(6, '第 ${index + 1} 轮的回复').join('\n')),
      ],
    ];
    final card = WaitingCard(
      agent: 'claude',
      approval: install,
      onDecide: (_, {message, answers, option, persist = false}) {},
      onTerminal: () {},
    );
    await tester.pumpWidget(wrap(_chat(Fixed(long), footer: card), Brightness.light));
    await tester.pumpAndSettle();
    Finder jump() => find.bySemanticsLabel('回到最新').hitTestable();
    expect(jump(), findsNothing);
    final before = tester.getRect(find.byType(WaitingCard));
    await tester.tap(find.bySemanticsLabel('拒绝并说明…'));
    await tester.pumpAndSettle();
    // 卡片的下緣貼著底部（說明欄往上長，整張看得到），頂端往上移。
    final after = tester.getRect(find.byType(WaitingCard));
    expect(after.bottom, closeTo(before.bottom, 0.5));
    expect(after.top, lessThan(before.top - 20));
    expect(jump(), findsNothing);
    // 自己往上捲（離最新的地方超過 48）：同樣出現。
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 120));
    await tester.pumpAndSettle();
    expect(jump(), findsOneWidget);
  });

  testWidgets('往上翻閱著時展開、收起「拒绝并说明…」：卡片的頂端留在原處', (tester) async {
    await phone(tester);
    final long = [
      for (var index = 0; index < 8; index++) ...[
        UserEvent(uuid: 'u$index', at: 1000 + index * 10, text: '第 ${index + 1} 轮的提问'),
        AssistantEvent(uuid: 'a$index', at: 1005 + index * 10, text: List.filled(6, '第 ${index + 1} 轮的回复').join('\n')),
      ],
    ];
    final card = WaitingCard(
      agent: 'claude',
      approval: install,
      onDecide: (_, {message, answers, option, persist = false}) {},
      onTerminal: () {},
    );
    await tester.pumpWidget(wrap(_chat(Fixed(long), footer: card), Brightness.light));
    await tester.pumpAndSettle();
    // 往上捲 80（離最新的地方超過 48），卡片的按鈕仍然看得到。
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 80));
    await tester.pumpAndSettle();
    final top = tester.getRect(find.byType(WaitingCard)).top;
    await tester.tap(find.bySemanticsLabel('拒绝并说明…'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(WaitingCard)).top, closeTo(top, 0.5));
    await tester.tap(find.bySemanticsLabel('拒绝并说明…'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(WaitingCard)).top, closeTo(top, 0.5));
  });

  for (final desk in [true, false]) {
    testWidgets('「回到最新」的位置（${desk ? '電腦：離右 26、底 12' : '手機：離右 16、底 10'}），34 見方', (tester) async {
      if (desk) {
        tester.view.physicalSize = const Size(1280, 860);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
      } else {
        await phone(tester);
      }
      final long = [
        for (var index = 0; index < 10; index++) ...[
          UserEvent(uuid: 'u$index', at: 1000 + index * 10, text: '第 ${index + 1} 轮的提问'),
          AssistantEvent(
            uuid: 'a$index',
            at: 1005 + index * 10,
            text: List.filled(8, '第 ${index + 1} 轮的回复').join('\n'),
          ),
        ],
      ];
      await tester.pumpWidget(wrap(_chat(Fixed(long), desk: desk), Brightness.light));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
      await tester.pumpAndSettle();
      final chat = tester.getRect(find.byKey(const ValueKey('chat')));
      final jump = tester.getRect(find.bySemanticsLabel('回到最新'));
      expect(jump.width, closeTo(34, 0.01));
      expect(chat.right - jump.right, closeTo(desk ? 26 : 16, 0.01));
      expect(chat.bottom - jump.bottom, closeTo(desk ? 12 : 10, 0.01));
    });
  }
}
