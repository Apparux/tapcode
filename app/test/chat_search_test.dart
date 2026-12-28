// 對話內搜尋（pages/session/chat_search.dart 接在 conversation.dart）：點右上角的圓鈕打開搜尋列，送出後數已讀進來的
// 紀錄裡有幾處（你的訊息、步驟的說明、回覆），收起來的過程與步驟有符合處就展開，從最新的一處開始；上下移動、到底
// 繞回；沒有符合時寫「无结果」；Esc 關閉後標示消失、過程收回去。符合處在畫面外時捲過去。大小照網頁端量到的
// （measure.mjs 的 find 情境）。
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import 'dart:async';

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/chat_find.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/chat_search.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_trace.dart' show TraceHead;
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/state/search_folding.dart';
import 'package:tap_code/ui/markdown.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed, conversation, traceHead;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;

Widget _view(TranscriptSource feed) => Builder(
  builder: (context) => ColoredBox(
    color: TapTheme.colorsOf(context).bg,
    child: Conversation(
      feed: feed,
      agent: 'claude',
      live: false,
      onMissing: (_) {},
      reply: (text, image) => MarkdownView(text, image: image),
    ),
  ),
);

/// 有「全部记录」的對話：一開始只讀進後半段（前面還有），往前讀到某處時整段讀進來。後端的搜尋結果照 [results]。
class _Paged extends ChangeNotifier implements TranscriptSource, TranscriptSearch {
  _Paged(this.all, this.recent, this.results);

  final List<TranscriptEvent> all;
  final List<TranscriptEvent> recent;
  final Future<RemoteResults> Function(String query) results;
  var _full = false;
  final reached = <int>[];

  /// 每次搜尋交給後端的字形對照。
  final folds = <String>[];

  List<TranscriptEvent> get _list => _full ? all : recent;

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => !_full;
  @override
  var older = false;
  @override
  EventLog get events => EventLog.of(_list);
  @override
  Timeline get timeline => buildTimeline(_list);
  @override
  List<Subagent> get subagents => const [];
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('沒有圖'));

  /// 一般的往前讀（畫面沒填滿時自動讀、「读取更早的内容」）：只記次數、不讀進來。這些測試要的是前面還沒讀進來的
  /// 紀錄；往前讀到某一處由「全部记录」的 [loadOlderTo] 做。
  var olders = 0;
  @override
  Future<void> loadOlder() async => olders++;

  @override
  String? conversation = 'c1';
  @override
  int? get start => _full ? 0 : 5000;
  @override
  Future<RemoteResults> searchAll(String query, {String folds = ''}) {
    this.folds.add(folds);
    return results(query);
  }

  @override
  Future<void> loadOlderTo(int offset) async {
    reached.add(offset);
    older = true;
    notifyListeners();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    _full = true;
    older = false;
    notifyListeners();
  }
}

/// 最早的提問在前半段（還沒讀進來），後半段有一則回覆提到同一個字，中間隔很多輪。
final _older = [
  UserEvent(uuid: 'u0', at: 100, text: '最早的那一句：找到我'),
  for (var i = 1; i <= 30; i++) ...[
    UserEvent(uuid: 'u$i', at: 1000 + i * 100, text: '第 $i 个问题'),
    AssistantEvent(uuid: 'a$i', at: 1050 + i * 100, text: '第 $i 个回答'),
  ],
];
final _newer = [
  UserEvent(uuid: 'n1', at: 9000, text: '后来的问题'),
  AssistantEvent(uuid: 'n2', at: 9100, text: '这里也提到：找到我'),
];
RemoteResults _twoHits(String query) => RemoteResults(
  agentSessionId: 'c1',
  hits: [
    (prompt: false, snippet: '这里也提到：找到我', start: 6, length: 3, at: 9100, uuid: 'n2', offset: 6000),
    (prompt: true, snippet: '最早的那一句：找到我', start: 7, length: 3, at: 100, uuid: 'u0', offset: 10),
  ],
  total: 2,
);

/// 換到「全部记录」、輸入 [text] 送出。
Future<void> _searchAll(WidgetTester tester, String text) async {
  if (find.byType(ChatSearchBar).evaluate().isEmpty) {
    await tester.tap(_named('搜索对话').first);
    await tester.pumpAndSettle();
  }
  await tester.tap(_named('全部记录'));
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(CupertinoTextField), text);
  await tester.pump();
  await tester.testTextInput.receiveAction(TextInputAction.search);
  await tester.pumpAndSettle();
}

/// 有名稱的那一顆（語意的名稱）。
Finder _named(String label) =>
    find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == label);

/// 打開搜尋列、輸入 [text]、以搜尋動作送出。
Future<void> _search(WidgetTester tester, String text) async {
  if (find.byType(ChatSearchBar).evaluate().isEmpty) {
    await tester.tap(_named('搜索对话').first);
    await tester.pumpAndSettle();
  }
  await tester.enterText(find.byType(CupertinoTextField), text);
  await tester.pump();
  await tester.testTextInput.receiveAction(TextInputAction.search);
  await tester.pumpAndSettle();
}

String _count() {
  final texts = find
      .descendant(of: find.byType(ChatSearchBar), matching: find.byType(Text))
      .evaluate()
      .map((element) => (element.widget as Text).data ?? '')
      .where((text) => text.contains(' / ') || text == '无结果' || RegExp(r'^\d+ 处$').hasMatch(text));
  return texts.isEmpty ? '' : texts.first;
}

/// 目前這一處畫在哪一段字（實心的那一處跟它的字一起換成深色）。
List<String> _hitTexts(WidgetTester tester) => [
  for (final element in find.byType(FindText).evaluate()) (element.widget as FindText).text,
];

void main() {
  testWidgets('搜尋能找到省略的回顧尾端，並按畫出的 Markdown 文字計數', (tester) async {
    await phone(tester);
    final recap = '**回顧重點**\n\n${List.filled(8, '- 已完成這個檢查').join('\n')}\n\n回顧最後一句';
    final feed = Fixed([
      UserEvent(uuid: 'u1', at: 1000, text: '驗證這段對話'),
      AssistantEvent(uuid: 'a1', at: 2000, text: '已完成。'),
      TurnEvent(at: 2100, ms: 1100),
      RecapEvent(at: 2400, text: recap),
    ]);
    await tester.pumpWidget(wrap(_view(feed), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.text('回顧重點', findRichText: true), findsOneWidget);
    expect(find.text('展开'), findsOneWidget);
    final recapView = find.ancestor(of: find.text('回顧重點', findRichText: true), matching: find.byType(MarkdownView));
    final collapsedHeight = tester.getSize(recapView).height;
    final tail = find.descendant(of: recapView, matching: find.text('回顧最後一句', findRichText: true));
    // 收起狀態下，尾端被折疊裁切在可見框之下。
    expect(tester.getTopLeft(tail).dy, greaterThanOrEqualTo(tester.getRect(recapView).bottom - 1));
    await _search(tester, '回顧最後一句');
    expect(find.text('展开'), findsNothing);
    expect(tester.getSize(recapView).height, greaterThan(collapsedHeight));
    expect(tester.getBottomLeft(tail).dy, lessThanOrEqualTo(tester.getRect(recapView).bottom + 1));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('展开'), findsOneWidget);
    expect(tester.getSize(recapView).height, closeTo(collapsedHeight, 0.5));
  });

  testWidgets('搜尋命中思考預覽以外的字時展開全文，離開搜尋後恢復收起', (tester) async {
    await phone(tester);
    final feed = Fixed([
      UserEvent(uuid: 'u', text: '检查配置'),
      ThinkingEvent(uuid: 't', text: '${List.filled(121, '查').join()}\n\n尾端标记'),
    ]);
    await tester.pumpWidget(wrap(_view(feed), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.text('展开'), findsOneWidget);
    final collapsedHeight = tester.getSize(find.byType(MarkdownView)).height;
    final tail = find.descendant(of: find.byType(MarkdownView), matching: find.text('尾端标记', findRichText: true));
    expect(tester.getTopLeft(tail).dy, greaterThanOrEqualTo(tester.getRect(find.byType(MarkdownView)).bottom - 1));
    await _search(tester, '尾端标记');
    expect(find.text('展开'), findsNothing);
    expect(tester.getSize(find.byType(MarkdownView)).height, greaterThan(collapsedHeight));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('展开'), findsOneWidget);
    expect(tester.getSize(find.byType(MarkdownView)).height, closeTo(collapsedHeight, 0.5));
  });

  testWidgets('簡繁不分：關鍵字有中文時才載入插件的對照表，載好了重找；「全部记录」交給後端用得到的那幾組', (tester) async {
    await phone(tester);
    var loads = 0;
    searchFolding.set(() async {
      loads++;
      return {'記': '记', '錄': '录', '這': '这', '裡': '里'};
    });
    addTearDown(() => searchFolding.set(null));
    final feed = _Paged(
      [..._older, ..._newer],
      [UserEvent(uuid: 'n0', at: 8900, text: '看看记录'), ..._newer],
      (q) async => _twoHits(q),
    );
    await tester.pumpWidget(wrap(_view(feed), Brightness.light));
    await tester.pumpAndSettle();
    // 沒有中文：不載入。
    await _search(tester, 'zzz');
    expect(loads, 0);
    // 打繁體也找得到簡體寫的。
    await _search(tester, '記錄');
    expect(loads, 1);
    expect(_count(), '1 / 1');
    await _searchAll(tester, '這裡');
    expect(loads, 1);
    expect(feed.folds.last, '這这裡里');
  });

  for (final brightness in Brightness.values) {
    testWidgets('搜尋列與符合處的標示（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(_view(Fixed(conversation)), brightness));
      await tester.pumpAndSettle();
      await _search(tester, '测试');
      await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/chat_search_${brightness.name}.png'));
    });
  }

  testWidgets('搜尋列的大小與位置跟網頁端一樣（手機 402 寬）', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_view(Fixed(conversation)), Brightness.light));
    await tester.pumpAndSettle();
    // 圓鈕在右上角：離上 8、離右 10，32 見方。
    expect(tester.getRect(_named('搜索对话').first), const Rect.fromLTWH(402 - 10 - 32, 8, 32, 32));
    await _search(tester, '测试');
    // `.chat-find`：上下 6、左右 10 的內距；觸控輸入列高 40，移除冗餘「搜索」按鈕改以防抖與鍵盤搜尋提交。
    final bar = tester.getRect(find.byType(ChatSearchBar));
    expect(bar.top, 0);
    expect(bar.height, closeTo(6 + 40 + 6 + 1, 0.2));
    // 按鈕各自是語意樹裡的節點（螢幕閱讀器、網頁版的語意層照它點）。
    final semantics = tester.ensureSemantics();
    expect(_named('搜索'), findsNothing);
    for (final label in ['更早的一处', '更新的一处', '关闭搜索']) {
      expect(find.bySemanticsLabel(label), findsOneWidget, reason: label);
    }
    semantics.dispose();
    final close = tester.getRect(_named('关闭搜索'));
    // 觸控端關閉鍵擴至 36 見方，右緣仍在 388（402 − 10 − 1 − 3）。
    expect(close.size, const Size(36, 36));
    expect(close.right, closeTo(388, 0.5));
  });

  testWidgets('送出後數已讀進來的紀錄、展開過程與步驟，從最新的一處開始；上下移動、到底繞回', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_view(Fixed(conversation)), Brightness.light));
    await tester.pumpAndSettle();
    // 打字不搜：還沒送出前沒有計數，過程照樣收著。
    await tester.tap(_named('搜索对话').first);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(CupertinoTextField), '测试');
    await tester.pump();
    expect(_count(), '');
    expect(traceHead('2s'), findsOneWidget);
    expect(find.text('运行测试'), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    // 你的訊息、步驟的說明「运行测试」、回覆各一處；收起來的過程展開了。
    expect(_count(), '1 / 3');
    expect(tester.widget<TraceHead>(traceHead()).open, isTrue);
    expect(_hitTexts(tester), containsAll(['跑一下测试，看看哪里有问题', '运行测试']));
    await tester.tap(_named('更早的一处'));
    await tester.pumpAndSettle();
    expect(_count(), '2 / 3');
    await tester.tap(_named('更早的一处'));
    await tester.pumpAndSettle();
    expect(_count(), '3 / 3');
    await tester.tap(_named('更早的一处'));
    await tester.pumpAndSettle();
    expect(_count(), '1 / 3');
    await tester.tap(_named('更新的一处'));
    await tester.pumpAndSettle();
    expect(_count(), '3 / 3');
    // Enter：字沒改過就往更早的一處。
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(_count(), '1 / 3');
  });

  testWidgets('沒有符合時寫「无结果」；Esc 關閉後標示消失、過程收回去', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_view(Fixed(conversation)), Brightness.light));
    await tester.pumpAndSettle();
    await _search(tester, 'xyz');
    expect(_count(), '无结果');
    await _search(tester, 'PASSED');
    // 不分大小寫：步驟的結果「12 passed」展開了。
    expect(_count(), '1 / 1');
    expect(_hitTexts(tester), ['12 passed, 1 failed']);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(ChatSearchBar), findsNothing);
    expect(find.byType(FindText), findsNothing);
    expect(tester.widget<TraceHead>(traceHead('2s')).open, isFalse);
    expect(find.text('运行测试'), findsNothing);
  });

  testWidgets('符合處在畫面外：捲過去（還沒畫出來的先往那邊捲，畫好再捲到它）', (tester) async {
    await phone(tester);
    final events = <TranscriptEvent>[
      UserEvent(uuid: 'u0', at: 100, text: '最早的那一句：找到我'),
      for (var i = 1; i <= 60; i++) ...[
        UserEvent(uuid: 'u$i', at: 1000 + i * 100, text: '第 $i 个问题'),
        AssistantEvent(uuid: 'a$i', at: 1050 + i * 100, text: '第 $i 个回答\n\n${List.filled(4, '一段说明文字。').join()}'),
      ],
    ];
    await tester.pumpWidget(wrap(_view(Fixed(events)), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.textContaining('找到我'), findsNothing);
    await _search(tester, '找到我');
    expect(_count(), '1 / 1');
    final hit = find.byType(FindText);
    expect(hit, findsOneWidget);
    final rect = tester.getRect(hit);
    // 在畫面裡（搜尋列下面、畫面底部以上）。
    expect(rect.top, greaterThan(tester.getRect(find.byType(ChatSearchBar)).bottom));
    expect(rect.bottom, lessThan(874));
  });

  testWidgets('回覆裡的符合處：Markdown 照畫出來的字標示，目前這一處那一行捲進畫面', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        _view(
          Fixed([
            UserEvent(uuid: 'u1', at: 1000, text: '列一下'),
            AssistantEvent(
              uuid: 'a1',
              at: 1100,
              text: '- 第一项 **重点**\n- 第二项 重点\n\n| 列 | 值 |\n| --- | --- |\n| 重点 | 1 |',
            ),
          ]),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await _search(tester, '重点');
    expect(_count(), '1 / 3');
    await tester.tap(_named('更早的一处'));
    await tester.pumpAndSettle();
    expect(_count(), '2 / 3');
  });

  testWidgets('符合處在表格畫面外的那一欄：表格左右捲到整段看得到；下一次搜尋在第一欄時捲回來', (tester) async {
    await phone(tester);
    const pros = '断网时仍可使用，打开速度快，数据留在自己的设备上';
    const cons = '多台设备之间需要处理冲突，首次同步耗时较长';
    await tester.pumpWidget(
      wrap(
        _view(
          Fixed([
            UserEvent(uuid: 'u1', at: 1000, text: '比较一下'),
            AssistantEvent(
              uuid: 'a1',
              at: 1100,
              text: '| 方案 | 优点 | 缺点 |\n| --- | --- | --- |\n| 数据保存在本机，联网后再同步 | $pros | $cons |',
            ),
          ]),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    final table = tester.getRect(
      find.byWidgetPredicate((widget) => widget is SingleChildScrollView && widget.scrollDirection == Axis.horizontal),
    );
    // [text] 在畫面上的範圍（折行時含每一行）。
    Rect place(String text) {
      final cell = find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().contains(text));
      final paragraph = tester.renderObject<RenderParagraph>(cell.first);
      final at = paragraph.text.toPlainText().indexOf(text);
      final boxes = paragraph.getBoxesForSelection(TextSelection(baseOffset: at, extentOffset: at + text.length));
      final rect = boxes.map((box) => box.toRect()).reduce((all, box) => all.expandToInclude(box));
      return rect.shift(paragraph.localToGlobal(Offset.zero));
    }

    // 右緣 24 寬有漸隱，還能往右捲時要避開。
    expect(place('打开速度快').right, greaterThan(table.right - 24));
    await _search(tester, '打开速度快');
    expect(_count(), '1 / 1');
    expect(place('打开速度快').left, greaterThanOrEqualTo(table.left));
    expect(place('打开速度快').right, lessThanOrEqualTo(table.right - 24));

    expect(place('首次同步').right, greaterThan(table.right));
    await _search(tester, '首次同步');
    expect(place('首次同步').left, greaterThanOrEqualTo(table.left));
    expect(place('首次同步').right, lessThanOrEqualTo(table.right));

    await _search(tester, '数据保存');
    expect(place('数据保存').left, greaterThanOrEqualTo(table.left));
  });

  for (final brightness in lightOnly) {
    testWidgets('「全部记录」的結果清單（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(
        wrap(_view(_Paged([..._older, ..._newer], _newer, (q) async => _twoHits(q))), brightness),
      );
      await tester.pumpAndSettle();
      await _searchAll(tester, '找到我');
      await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/chat_search_all_${brightness.name}.png'));
    });
  }

  testWidgets('「全部记录」：列出每一處；點了讀進來的那一處捲過去，點了還沒讀進來的先往前讀到那裡', (tester) async {
    await phone(tester);
    final feed = _Paged([..._older, ..._newer], _newer, (q) async => _twoHits(q));
    await tester.pumpWidget(wrap(_view(feed), Brightness.light));
    await tester.pumpAndSettle();
    // 已加载裡只有一處，還有更早的紀錄：提示可以改搜全部記錄。
    await _search(tester, '找到我');
    expect(_count(), '1 / 1');
    expect(find.text('只搜索了已加载的记录'), findsOneWidget);
    expect(find.text('在全部记录中搜索'), findsOneWidget);
    await tester.tap(_named('在全部记录中搜索'));
    await tester.pumpAndSettle();
    // 送出時不捲動、沒有目前這一處：計數寫一共幾處。
    expect(_count(), '2 处');
    expect(find.text('只搜索提问与回复'), findsOneWidget);
    expect(find.text('回复'), findsOneWidget);
    expect(find.text('提问'), findsOneWidget);
    // 點最早的提問：往前讀到它那一行的位置，讀進來後捲過去、標示。
    await tester.tap(find.text('提问'));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pumpAndSettle();
    expect(feed.reached, [10]);
    expect(_count(), '2 / 2');
    final hit = find.byWidgetPredicate((widget) => widget is FindText && widget.text.startsWith('最早的那一句'));
    expect(hit, findsOneWidget);
    final rect = tester.getRect(hit);
    expect(rect.top, greaterThan(tester.getRect(find.byType(ChatSearchBar)).bottom));
    expect(rect.bottom, lessThan(874));
    // 往更新的一處：回到清單的第一個（回覆）。
    await tester.tap(_named('更新的一处'));
    await tester.pumpAndSettle();
    expect(_count(), '1 / 2');
  });

  testWidgets('分頁的對話（團隊頁）照樣能搜「全部记录」；找到的那一處在另一頁時交給 onElsewhere，在這一頁的照常捲過去', (tester) async {
    await phone(tester);
    final feed = _Paged([..._older, ..._newer], _newer, (q) async => _twoHits(q));
    final elsewhere = <String>[];
    // 這一頁只放後來的那一輪（時間 9000 起），最早的提問在另一頁。
    List<Item> select(List<Item> items) => [
      for (final item in items)
        if ((item.at ?? 0) >= 9000) item,
    ];
    Widget paged({ValueChanged<String>? onElsewhere}) => wrap(
      Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Conversation(
            feed: feed,
            agent: 'claude',
            live: false,
            onMissing: (_) {},
            select: select,
            onElsewhere: onElsewhere,
            reply: (text, image) => MarkdownView(text, image: image),
          ),
        ),
      ),
      Brightness.light,
    );
    // 沒有 onElsewhere 時不給「全部记录」（點了可能跳到另一頁的內容）。
    await tester.pumpWidget(paged());
    await tester.pumpAndSettle();
    await tester.tap(_named('搜索对话').first);
    await tester.pumpAndSettle();
    expect(_named('全部记录'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(paged(onElsewhere: elsewhere.add));
    await tester.pumpAndSettle();
    await _searchAll(tester, '找到我');
    expect(_count(), '2 处');
    // 最早的提問：往前讀到那裡，不在這一頁，交出去；不寫「未能定位到这一处」。
    await tester.tap(find.text('提问'));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pumpAndSettle();
    expect(feed.reached, [10]);
    final first = buildTimeline([..._older, ..._newer]).items.whereType<UserItem>().first;
    expect(first.text, startsWith('最早的那一句'));
    expect(elsewhere, [first.key]);
    expect(find.text('未能定位到这一处'), findsNothing);
    // 手機端點擊命中項後結果清單折攏為單行提示條，展開後可點選其他結果。
    expect(find.text('展开全部 2 条匹配结果'), findsOneWidget);
    await tester.tap(find.text('展开全部 2 条匹配结果'));
    await tester.pumpAndSettle();
    // 這一頁的回覆：照常捲過去、標示，不交出去。
    await tester.tap(find.text('回复'));
    await tester.pumpAndSettle();
    expect(_count(), '1 / 2');
    expect(elsewhere, hasLength(1));
  });

  testWidgets('「全部记录」：搜尋中、沒有找到、索引正在建立、失敗、對話已更換', (tester) async {
    await phone(tester);
    var answer = (String q) async => const RemoteResults();
    final feed = _Paged(_newer, _newer, (q) => answer(q));
    await tester.pumpWidget(wrap(_view(feed), Brightness.light));
    await tester.pumpAndSettle();
    await _searchAll(tester, 'xyz');
    expect(find.text('全部记录中没有找到「xyz」'), findsOneWidget);
    answer = (q) async => const RemoteResults(busy: true);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.text('搜索索引正在建立，请稍后再试'), findsOneWidget);
    answer = (q) async => throw const ApiError('后端请求失败（500）', 500);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.text('后端请求失败（500）'), findsOneWidget);
    // 搜尋中轉圈，重複按搜尋不重送。
    final pending = Completer<RemoteResults>();
    answer = (q) => pending.future;
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    expect(find.text('正在搜索全部记录…'), findsOneWidget);
    pending.complete(_twoHits('找到我'));
    await tester.pumpAndSettle();
    // 結果是另一份對話的（中間換了對話）：點了說要重新搜尋。
    feed.conversation = 'c2';
    await tester.tap(find.text('回复'));
    await tester.pumpAndSettle();
    expect(find.text('对话已更换，请重新搜索'), findsOneWidget);
  });
}
