// 對話視圖：固定的一段對話畫出來的樣子（淺色、深色截圖），做完的一輪收起過程、點了展開，長訊息收起與展開，
// 空的與還沒讀到時的說明，以及最後的等你卡片。命令組：收著時寫每一條的說明、工作中最新的一組展開、展開後的結果
// （一般的底，失敗時框淡紅、字紅，長的收成 10 行）。
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/usage.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_outcome.dart' show TrailingWrap;
import 'package:tap_code/pages/session/turn_trace.dart' show TraceHead;
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/theme/theme_sizes.dart' show ThemeMetrics, ThemeMetricsScope;
import 'package:tap_code/ui/code_tones.dart' show codeTones;
import 'package:tap_code/ui/controls.dart' show Spinner, mix;
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/key_focus.dart' show FocusTap;
import 'package:tap_code/ui/markdown.dart' show MarkdownView;
import 'package:tap_code/logic/view_prefs.dart' show ViewPrefsData;
import 'package:tap_code/logic/yarn.dart' show WeaveDyes;
import 'package:tap_code/ui/view_prefs.dart' show ViewPrefs;

import 'approval_test.dart' show lineOf, styleIn;
import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;
import 'test_now.dart';

/// 固定的對話紀錄（不連後端）。
class Fixed extends ChangeNotifier implements TranscriptSource {
  Fixed(List<TranscriptEvent> list, {this.loaded = true, this.reason})
    : events = EventLog.of(list),
      timeline = buildTimeline(list);

  @override
  final bool loaded;
  @override
  final String? reason;
  @override
  bool get more => false;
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

final conversation = [
  UserEvent(uuid: 'u1', at: 1000, text: '跑一下测试，看看哪里有问题'),
  ToolEvent(uuid: 'a1', at: 1200, id: 't1', name: 'Bash', summary: 'npm test', description: '运行测试'),
  ResultEvent(uuid: 'r1', at: 2600, id: 't1', ok: true, text: '12 passed, 1 failed'),
  AssistantEvent(uuid: 'a2', at: 3000, text: '测试结果：12 项通过，1 项失败。需要我修复吗？', model: 'claude-opus-5-5'),
  TurnEvent(at: 3100, ms: 2100, cost: 0.0088),
  UserEvent(uuid: 'u2', at: 5000, text: List.filled(14, '很长的一行').join('\n')),
  AssistantEvent(uuid: 'a3', at: 5500, text: '收到。'),
];

/// 步驟那一行（做完收起的過程、還在進行的步驟）；給 [text] 時只要寫著它的那一行，例如用時。
Finder traceHead([String? text]) => text == null ? find.byType(TraceHead) : find.widgetWithText(TraceHead, text);

/// 那一行點得到的地方：只有字那麼寬，不是一整列。
Finder traceButton([String? text]) => find.descendant(of: traceHead(text), matching: find.byType(FocusTap));

/// 計算對話讀取，確認捲動時只更新浮動控件。
class CountingFixed extends Fixed {
  CountingFixed(super.list);

  var reads = 0;

  @override
  Timeline get timeline {
    reads++;
    return super.timeline;
  }
}

class _ReadingFeed extends Fixed {
  _ReadingFeed(super.list) : _events = EventLog.of(list);
  EventLog _events;
  @override
  EventLog get events => _events;
  @override
  Timeline get timeline => buildTimeline(logEvents(_events));

  void add(TranscriptEvent event, int cursor) {
    _events = mergePage(
      (events: events, start: 0, cursor: cursor - 1),
      TranscriptPage(available: true, start: cursor - 1, size: cursor, cursor: cursor, more: false, events: [event]),
      PageDirection.newer,
    ).events;
    notifyListeners();
  }
}

Widget view(
  TranscriptSource feed, {
  Widget? footer,
  bool live = false,
  bool markdown = false,
  String agent = 'claude',
  WeaveDyes? weave,
}) => Builder(
  // 底色照主題（會話畫面給的），截圖才看得出深色的樣子。
  builder: (context) => ColoredBox(
    color: TapTheme.colorsOf(context).bg,
    child: Conversation(
      feed: feed,
      agent: agent,
      live: live,
      onMissing: (_) {},
      footer: footer,
      weave: weave,
      reply: markdown ? (text, image) => MarkdownView(text, image: image) : null,
    ),
  ),
);

const _lint = '> web-app@0.1.0 lint\n> eslint src\n\n✔ 0 problems';
const _test =
    'Exit code 1\n'
    '> web-app@0.1.0 test\n'
    '> vitest run\n'
    '\n'
    ' FAIL  src/login.test.ts > login > returns a token\n'
    'AssertionError: expected undefined to be defined\n'
    ' ❯ src/login.test.ts:8:26\n'
    "      7|     const result = login('ann', 'secret');\n"
    '      8|     expect(result.token).toBeDefined();\n'
    '       |                          ^\n'
    '      9|   });\n'
    '\n'
    ' Test Files  1 failed | 2 passed (3)\n'
    '      Tests  1 failed | 12 passed (13)';
const _build = '> web-app@0.1.0 build\n> vite build\n\n✓ 42 modules transformed.\n✓ built in 1.24s';

/// 連續執行的三條命令（跟 app/tool/preview/commands-round.mjs 同一份，後端讀出來的樣子）：检查代码风格、运行单元测试（失敗，
/// 輸出 14 行）、构建前端，一行隔 1.5 秒。[live] 時第三條還沒有結果（還在跑）；[at] 是這一輪開始的時間。
List<TranscriptEvent> commandRound({bool live = false, int at = 1000}) => [
  UserEvent(uuid: 'cu', at: at, text: '检查一下代码，再构建前端'),
  ToolEvent(uuid: 'c1', at: at + 1500, id: 'lint', name: 'Bash', summary: 'npm run lint', description: '检查代码风格'),
  ResultEvent(uuid: 'c2', at: at + 3000, id: 'lint', ok: true, text: _lint),
  ToolEvent(uuid: 'c3', at: at + 4500, id: 'test', name: 'Bash', summary: 'npm test', description: '运行单元测试'),
  ResultEvent(uuid: 'c4', at: at + 6000, id: 'test', ok: false, text: _test),
  ToolEvent(uuid: 'c5', at: at + 7500, id: 'build', name: 'Bash', summary: 'npm run build', description: '构建前端'),
  if (!live) ...[
    ResultEvent(uuid: 'c6', at: at + 9000, id: 'build', ok: true, text: _build),
    AssistantEvent(
      uuid: 'c7',
      at: at + 10500,
      text: '检查完了：\n\n- 代码风格没有问题\n- 单元测试 1 项失败：`login.test.ts` 断言返回 token\n- 前端构建成功\n\n需要我修复这项测试吗？',
      model: 'claude-opus-5-5',
    ),
    TurnEvent(at: at + 11000, ms: 9400, cost: 0.03),
  ],
];

/// 工作中那一輪的時間放在以後：工作中膠囊的用時照真的時鐘算，開始時間還沒到時先藏著（剛開始的一秒多不寫用時），截圖才
/// 不會每次不一樣。
final _later = DateTime(2100).millisecondsSinceEpoch;

/// 顏色寫成 #rrggbb（跟網頁端量到的比）。
String _hex(Color color) =>
    '#${[color.r, color.g, color.b].map((v) => (v * 255).round().toRadixString(16).padLeft(2, '0')).join()}';

/// 顏色跟網頁端量到的（#rrggbb）每個分量差不到 1。
void _near(Color color, String hex) {
  final want = int.parse(hex.substring(1), radix: 16);
  final channels = [color.r, color.g, color.b].map((v) => (v * 255).round()).toList();
  final expected = [want >> 16 & 0xff, want >> 8 & 0xff, want & 0xff];
  for (var i = 0; i < 3; i++) {
    expect((channels[i] - expected[i]).abs(), lessThanOrEqualTo(1), reason: '${_hex(color)} 與 $hex');
  }
}

/// 「运行了 3 条命令」那一列裡的圖示（命令的圖示、轉圈裡的圖示、小箭頭）。
Iterable<TapIconView> _groupIcons(WidgetTester tester) => tester.widgetList<TapIconView>(
  find.descendant(
    of: find.ancestor(of: find.text('运行了 3 条命令'), matching: find.byType(Row)).first,
    matching: find.byType(TapIconView),
  ),
);

/// 命令組右邊的小箭頭。
TapIconView _caret(WidgetTester tester) => _groupIcons(tester).singleWhere((icon) => icon.icon == TapIcon.chevronRight);

void main() {
  testWidgets('翻閱時收到回覆標記回到最新；純狀態無標記，回到底部即清除', (tester) async {
    await phone(tester);
    final feed = _ReadingFeed([
      for (var index = 0; index < 15; index++) ...[
        UserEvent(uuid: 'u$index', text: '问题编号 $index'),
        AssistantEvent(uuid: 'a$index', text: '回答编号 $index'),
        TurnEvent(ms: 1000),
      ],
    ]);
    await tester.pumpWidget(wrap(view(feed), Brightness.light));
    await tester.pumpAndSettle();
    final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
    scroll.jumpTo(440);
    await tester.pumpAndSettle();
    final unread = find.bySemanticsLabel('回到最新（有新内容）');
    final anchor = find.text('问题编号 10');
    final before = tester.getTopLeft(anchor).dy;
    feed.add(TitleEvent(text: '新标题'), 1);
    await tester.pumpAndSettle();
    expect(unread, findsNothing);
    feed.add(AssistantEvent(uuid: 'new', text: List.filled(10, '新的回复').join('\n\n')), 2);
    await tester.pumpAndSettle();
    expect(unread, findsOneWidget);
    expect(tester.getTopLeft(anchor).dy, closeTo(before, 1));
    await tester.tap(unread);
    await tester.pumpAndSettle();
    expect(scroll.offset, closeTo(0, 1));
    scroll.jumpTo(440);
    await tester.pumpAndSettle();
    expect(unread, findsNothing);
    feed.add(AssistantEvent(uuid: 'new2', text: '另一则回复'), 3);
    await tester.pumpAndSettle();
    expect(unread, findsOneWidget);
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    expect(unread, findsNothing);
  });
  testWidgets('起拖、跨過最新位置門檻與停止不重建整段對話，回到最新仍可操作', (tester) async {
    await phone(tester);
    final feed = CountingFixed([
      for (var index = 0; index < 8; index++) ...[
        UserEvent(uuid: 'u$index', at: 1000 + index * 1000, text: '第 $index 个问题'),
        AssistantEvent(uuid: 'a$index', at: 1300 + index * 1000, text: List.filled(6, '一段比较长的回答').join('\n\n')),
        TurnEvent(at: 1400 + index * 1000, ms: 300),
      ],
    ]);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(wrap(view(feed), Brightness.light));
    await tester.pumpAndSettle();
    final reads = feed.reads;
    final list = find.byType(CustomScrollView);
    final scroll = tester.widget<CustomScrollView>(list).controller!;
    final gesture = await tester.startGesture(tester.getCenter(list));
    await gesture.moveBy(const Offset(0, 30));
    await tester.pump();
    await gesture.moveBy(const Offset(0, 180));
    await tester.pump(const Duration(milliseconds: 32));
    expect(scroll.offset, greaterThan(48));
    expect(feed.reads, reads);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(feed.reads, reads);
    await tester.tap(find.bySemanticsLabel('回到最新').last);
    await tester.pumpAndSettle();
    expect(scroll.offset, closeTo(0, 0.1));
    expect(feed.reads, reads);
    semantics.dispose();
  });
  for (final brightness in Brightness.values) {
    testWidgets('一段對話（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(view(Fixed(conversation)), brightness));
      await tester.pumpAndSettle();
      await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/conversation_${brightness.name}.png'));
    });
  }

  testWidgets('做完的一輪收成一行「运行 1　2s」；點一次就看到逐條記錄，模型名稱在展開後與滑過的說明裡', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(view(Fixed(conversation)), Brightness.light));
    await tester.pumpAndSettle();
    expect(traceHead(), findsOneWidget);
    expect(traceHead('运行 1'), findsOneWidget);
    expect(traceHead('2s'), findsOneWidget);
    expect(find.text('Opus 5.5'), findsNothing);
    expect(tester.widget<TraceHead>(traceHead()).tip, 'Opus 5.5　1 个步骤');
    expect(find.text('运行测试'), findsNothing);
    await tester.tap(traceButton());
    await tester.pumpAndSettle();
    expect(traceHead('Opus 5.5'), findsOneWidget);
    expect(find.text('运行了 1 条命令'), findsOneWidget);
    expect(find.text('运行测试'), findsOneWidget);
    expect(find.text('运行'), findsNothing);
    await tester.tap(find.text('运行了 1 条命令'));
    await tester.pumpAndSettle();
    expect(find.text('运行'), findsOneWidget);
    expect(find.text('运行测试'), findsOneWidget);
    expect(find.text('npm test'), findsOneWidget);
  });

  testWidgets('Codex 思考用 Markdown；長段預覽保留粗體與行內程式碼，點擊可以展開及收起', (tester) async {
    await phone(tester);
    final body = List.filled(62, '核對目前的設定與紀錄。').join();
    final thought = '**核對方式**\n\n- 先檢查 `config.toml`。\n- $body\n\n思考的最後一句';
    await tester.pumpWidget(
      wrap(
        view(
          Fixed([
            UserEvent(uuid: 'u1', at: 1000, text: '核對設定'),
            ThinkingEvent(uuid: 'think', at: 1400, ms: 1500, text: thought),
          ]),
          agent: 'codex',
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    final heading = find.text('核對方式', findRichText: true);
    final tail = find.text('思考的最後一句', findRichText: true);
    expect(heading, findsOneWidget);
    expect(find.text('**核對方式**', findRichText: true), findsNothing);
    expect(find.textContaining('config.toml', findRichText: true), findsOneWidget);
    final collapsedHeight = tester.getSize(find.byType(MarkdownView)).height;
    expect(tester.getTopLeft(tail).dy, greaterThanOrEqualTo(tester.getRect(find.byType(MarkdownView)).bottom - 1));
    await tester.tap(find.text('展开'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(MarkdownView)).height, greaterThan(collapsedHeight));
    expect(tester.getBottomLeft(tail).dy, lessThanOrEqualTo(tester.getRect(find.byType(MarkdownView)).bottom + 1));
    await tester.tap(find.text('收起'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(MarkdownView)).height, closeTo(collapsedHeight, 0.5));
  });

  testWidgets('長工具參數按字數省略，原本的命令不被 Markdown 重新解讀', (tester) async {
    await phone(tester);
    final detail = '${List.filled(100, 'value=*literal* ').join()}tool-ending';
    await tester.pumpWidget(
      wrap(
        view(
          Fixed([
            UserEvent(uuid: 'u', at: 1000, text: '檢視輸出'),
            ToolEvent(uuid: 't', at: 1400, id: 'read', name: 'Read', summary: 'file.txt', detail: detail),
            ResultEvent(uuid: 'r', at: 1500, id: 'read', ok: true),
          ]),
        ),
        Brightness.dark,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(traceButton());
    await tester.pumpAndSettle();
    await tester.tap(find.text('file.txt', findRichText: true));
    await tester.pumpAndSettle();
    expect(find.textContaining('value=*literal*', findRichText: true), findsOneWidget);
    expect(find.textContaining('tool-ending', findRichText: true), findsNothing);
    await tester.tap(find.text('展开'));
    await tester.pumpAndSettle();
    expect(find.text(detail), findsOneWidget);
  });

  testWidgets('展開的命令：前面一個「\$ 」（次要灰），命令照主題語法上色', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(view(Fixed(conversation)), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(traceButton());
    await tester.pumpAndSettle();
    await tester.tap(find.text('运行了 1 条命令'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('运行测试'));
    await tester.pumpAndSettle();
    // 官方配色用淡底的一組（ui/code_tones.dart）：`$ ` 為 hlMeta，`npm` 為 codeFg 加粗。
    final code = codeTones(TapColors.light, dark: false, bg: TapColors.light.bg);
    final block = lineOf(tester, r'$ npm test');
    expect(styleIn(block, r'$ ')?.color, code.hlMeta);
    expect(styleIn(block, 'npm')?.color, code.codeFg);
    expect(styleIn(block, 'npm')?.fontWeight, FontWeight.w600);
    expect(styleIn(block, ' test'), isNull);
  });

  testWidgets('還在跑的幾條命令收著時寫最後一條：CLI 寫的說明，沒有就寫命令（照語法上色）', (tester) async {
    await phone(tester);
    List<TranscriptEvent> run({String? description}) => [
      UserEvent(uuid: 'u1', at: 1000, text: '装好依赖再跑测试'),
      ToolEvent(uuid: 'a1', at: 1200, id: 't1', name: 'Bash', summary: 'npm ci'),
      ResultEvent(uuid: 'r1', at: 1400, id: 't1', ok: true, text: 'added 12 packages'),
      ToolEvent(uuid: 'a2', at: 1500, id: 't2', name: 'Bash', summary: 'npm test --silent', description: description),
    ];
    Widget live(List<TranscriptEvent> events) =>
        Conversation(feed: Fixed(events), agent: 'claude', live: true, onMissing: (_) {}, search: false);
    await tester.pumpWidget(wrap(live(run()), Brightness.light));
    await tester.pump(const Duration(milliseconds: 500));
    // 工作中最新的一段步驟預設自動展開，最新的一組命令也預設展開（一條一列，標題寫「正在执行 N 条命令」）。
    expect(traceHead('运行 2'), findsOneWidget);
    expect(find.text('正在执行 2 条命令'), findsOneWidget);
    expect(find.text('npm ci'), findsOneWidget);
    // 手動收起步驟時，標題行寫目前的動作；再點開恢復展開。
    await tester.tap(traceButton());
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('正在执行 2 条命令'), findsNothing);
    expect(find.descendant(of: traceHead(), matching: find.textContaining('npm test --silent')), findsOneWidget);
    await tester.tap(traceButton());
    await tester.pump(const Duration(milliseconds: 500));
    // 點命令組收起，那一列才寫最後一條。
    await tester.tap(find.text('正在执行 2 条命令'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('npm ci'), findsNothing);
    final line = lineOf(tester, 'npm test --silent');
    expect(styleIn(line, 'npm')?.fontWeight, FontWeight.w600);
    expect(styleIn(line, '--silent')?.color, TapColors.light.brand);
    await tester.pumpWidget(wrap(live(run(description: '跑单元测试')), Brightness.light));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('跑单元测试'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  // 截圖跟網頁端量的比（measure.mjs 的 step-group、step-output、step-latest 情境，資料是 commands-round.mjs 接上的同一輪）。
  for (final brightness in Brightness.values) {
    testWidgets('命令組收著、展開看結果（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(view(Fixed(commandRound()), markdown: true), brightness));
      await tester.pumpAndSettle();
      await tester.tap(traceButton());
      await tester.pumpAndSettle();
      if (brightness == Brightness.light) {
        await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/steps_group_${brightness.name}.png'));
      }
      await tester.tap(find.text('运行了 3 条命令'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('检查代码风格'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('运行单元测试'));
      await tester.pumpAndSettle();
      await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/steps_output_${brightness.name}.png'));
    });

    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('工作中最新的一組命令展開（${brightness.name}）', (tester) async {
        await phone(tester);
        await tester.pumpWidget(wrap(view(Fixed(commandRound(live: true, at: _later)), live: true), brightness));
        await tester.pump(const Duration(milliseconds: 500));
        await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/steps_latest_${brightness.name}.png'));
        await tester.pumpWidget(const SizedBox());
      });
    }
  }

  testWidgets('收著的「运行了 3 条命令」：後面寫每一條的說明，有失敗時寫「1 条失败」、小箭頭照舊是說明灰', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(view(Fixed(commandRound())), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(traceButton());
    await tester.pumpAndSettle();
    // 做完的一組照預設收著：一條一條不列出來，那一列寫每一條的說明（`.step-desc.is-list`，放不下就省略）。
    expect(find.text('检查代码风格'), findsNothing);
    final list = tester.widget<Text>(find.text('检查代码风格、运行单元测试、构建前端'));
    expect(list.style?.fontSize, 10.6786);
    expect(list.style?.color, TapColors.light.mutedFg);
    expect(list.maxLines, 1);
    expect(list.overflow, TextOverflow.ellipsis);
    final failed = tester.widget<Text>(find.text('1 条失败'));
    expect(failed.style?.color, TapColors.light.destructive);
    // 收著時小箭頭朝右。
    // 組裡有一條失敗時小箭頭不跟著變紅，只有失敗那一條自己的圖示為紅色。
    expect(_caret(tester).color, TapColors.light.mutedFg);
    expect(
      tester
          .widget<AnimatedRotation>(
            find.ancestor(of: find.byWidget(_caret(tester)), matching: find.byType(AnimatedRotation)),
          )
          .turns,
      0,
    );
    await tester.tap(find.text('运行了 3 条命令'));
    await tester.pumpAndSettle();
    // 展開：一條一列，那一列不再寫說明，小箭頭朝下。
    expect(find.text('检查代码风格'), findsOneWidget);
    expect(find.text('检查代码风格、运行单元测试、构建前端'), findsNothing);
    expect(
      tester
          .widget<AnimatedRotation>(
            find.ancestor(of: find.byWidget(_caret(tester)), matching: find.byType(AnimatedRotation)),
          )
          .turns,
      0.25,
    );
  });

  testWidgets('步驟、命令組那一列是按鈕（網頁端的 button.step-row）：寫展開與否，照語意點得開；不能展開的停用', (tester) async {
    await phone(tester);
    final semantics = tester.ensureSemantics();
    final events = [
      UserEvent(uuid: 'u1', at: 1000, text: '看一下配置，再跑测试'),
      // 沒有結果的字、不是命令、沒有參數：不能展開。
      ToolEvent(uuid: 'a1', at: 1200, id: 't1', name: 'Read', summary: 'package.json'),
      ResultEvent(uuid: 'r1', at: 1300, id: 't1', ok: true, text: ''),
      ...commandRound(at: 1400).skip(1),
    ];
    await tester.pumpWidget(wrap(view(Fixed(events)), Brightness.light));
    await tester.pumpAndSettle();
    SemanticsNode node(Pattern label) => find.semantics.byLabel(label).evaluate().single;
    // 步驟那一行、命令組：都是按鈕，照語意點（網頁版的語意層、VoiceOver 都是送這個動作）。
    final head = RegExp('^步骤：读 1、运行 3，1 项失败，用时 9s，Opus 5.5\$');
    expect(node(head), isSemantics(isButton: true, hasExpandedState: true, isExpanded: false));
    tester.semantics.tap(find.semantics.byLabel(head));
    await tester.pumpAndSettle();
    expect(node(head), isSemantics(isExpanded: true));
    final group = RegExp('^运行了 3 条命令');
    expect(node(group), isSemantics(isButton: true, hasExpandedState: true, isExpanded: false, hasTapAction: true));
    tester.semantics.tap(find.semantics.byLabel(group));
    await tester.pumpAndSettle();
    expect(node(group), isSemantics(isExpanded: true));
    // 一個工具步驟一列：自己一個節點，名稱是這一列的字。
    final lint = RegExp(r'检查代码风格\nnpm run lint$');
    expect(
      node(lint),
      isSemantics(isButton: true, hasEnabledState: true, isEnabled: true, hasExpandedState: true, isExpanded: false),
    );
    expect(find.textContaining('✔ 0 problems', findRichText: true), findsNothing);
    tester.semantics.tap(find.semantics.byLabel(lint));
    await tester.pumpAndSettle();
    expect(node(lint), isSemantics(isExpanded: true));
    expect(find.textContaining('✔ 0 problems', findRichText: true), findsOneWidget);
    // 不能展開的：停用的按鈕，不寫展開與否。
    expect(
      node(RegExp(r'package\.json$')),
      isSemantics(isButton: true, hasEnabledState: true, isEnabled: false, hasExpandedState: false),
    );
    semantics.dispose();
  });

  testWidgets('沒有失敗的一組：小箭頭是說明灰；都沒寫說明時那一列只有「运行了 N 条命令」', (tester) async {
    await phone(tester);
    final events = [
      UserEvent(uuid: 'u1', at: 1000, text: '装好依赖再跑测试'),
      ToolEvent(uuid: 'a1', at: 1200, id: 't1', name: 'Bash', summary: 'npm ci'),
      ResultEvent(uuid: 'r1', at: 1400, id: 't1', ok: true, text: 'added 12 packages'),
      ToolEvent(uuid: 'a2', at: 1500, id: 't2', name: 'Bash', summary: 'npm test'),
      ResultEvent(uuid: 'r2', at: 1700, id: 't2', ok: true, text: '13 passed'),
      AssistantEvent(uuid: 'a3', at: 1800, text: '都通过了。'),
    ];
    await tester.pumpWidget(wrap(view(Fixed(events)), Brightness.light));
    await tester.pumpAndSettle();
    // 不到一秒，那一行不寫用時。
    expect(tester.widget<TraceHead>(traceHead()).label, '步骤：运行 2');
    await tester.tap(traceButton());
    await tester.pumpAndSettle();
    expect(find.text('运行了 2 条命令'), findsOneWidget);
    expect(find.textContaining('条失败'), findsNothing);
    final caret = tester
        .widgetList<TapIconView>(
          find.descendant(
            of: find.ancestor(of: find.text('运行了 2 条命令'), matching: find.byType(Row)).first,
            matching: find.byType(TapIconView),
          ),
        )
        .singleWhere((icon) => icon.icon == TapIcon.chevronRight);
    expect(caret.color, TapColors.light.mutedFg);
    // 那一列只有命令的圖示、「运行了 2 条命令」與小箭頭。
    final row = tester.widget<Row>(find.ancestor(of: find.text('运行了 2 条命令'), matching: find.byType(Row)).first);
    expect(row.children.whereType<Expanded>(), isEmpty);
  });

  testWidgets('展開的結果：一般的底與字；失敗的框淡紅、字紅；超過 10 行收成 10 行，點「展开」看全部', (tester) async {
    await phone(tester);
    for (final brightness in Brightness.values) {
      final c = brightness == Brightness.light ? TapColors.light : TapColors.dark;
      await tester.pumpWidget(wrap(view(Fixed(commandRound())), brightness));
      await tester.pumpAndSettle();
      await tester.tap(traceButton());
      await tester.pumpAndSettle();
      await tester.tap(find.text('运行了 3 条命令'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('检查代码风格'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('运行单元测试'));
      await tester.pumpAndSettle();
      BoxDecoration box(String text) => tester
          .widgetList<Container>(find.ancestor(of: find.text(text), matching: find.byType(Container)))
          .map((container) => container.decoration)
          .whereType<BoxDecoration>()
          .first;
      // 成功的（`.code.is-output`）：記錄已經是一塊淡底，結果用頁面的底色加細邊才分得開。
      final ok = tester.widget<Text>(find.text(_lint));
      expect(ok.style?.color, c.fg2);
      expect(ok.style?.fontSize, 11.1429);
      expect(ok.maxLines, isNull);
      expect(box(_lint).color, c.bg);
      expect((box(_lint).border as Border).top.color, c.border);
      // 失敗的（`.is-error`）：字是 destructive，框是 destructive 30% 混 border（淺色量到 #d4b3e0，深色 #553c60）；14 行先收成 10 行。
      final bad = tester.widget<Text>(find.text(_test));
      expect(bad.style?.color, c.destructive);
      expect(bad.maxLines, 10);
      expect(box(_test).color, c.bg);
      final edge = (box(_test).border as Border).top.color;
      expect(edge, mix(c.destructive, 0.3, c.border));
      // oklch 混出來的跟這台 Chromium 的差在捨入（深色的紅差 1）。
      _near(edge, brightness == Brightness.light ? '#d4b3e0' : '#553c60');
      final more = tester.widget<Text>(find.text('展开'));
      expect(more.style?.color, c.brand);
      await tester.tap(find.text('展开'));
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(find.text(_test)).maxLines, isNull);
      expect(find.text('收起'), findsOneWidget);
      // 命令（`$ npm test`）照舊是終端的底，整條照原樣。
      expect(lineOf(tester, r'$ npm test'), isNotNull);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('工作中最新的一組命令預設展開，這一輪做完就收起；點過的照你點的', (tester) async {
    await phone(tester);
    Widget live(List<TranscriptEvent> events, {bool working = true}) => view(Fixed(events), live: working);
    await tester.pumpWidget(wrap(live(commandRound(live: true, at: _later)), Brightness.light));
    await tester.pump(const Duration(milliseconds: 500));
    // 工作中步驟與最新的那一組命令皆自動展開：一條一列，還在跑的那一條轉圈。
    expect(find.text('检查代码风格'), findsOneWidget);
    expect(find.text('构建前端'), findsOneWidget);
    expect(find.text('检查代码风格、运行单元测试、构建前端'), findsNothing);
    // 做完了（同一個對話視圖）：那一輪收成一行，展開之後那一組照預設收著。
    await tester.pumpWidget(wrap(live(commandRound(at: _later), working: false), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(traceButton());
    await tester.pumpAndSettle();
    expect(find.text('检查代码风格'), findsNothing);
    expect(find.text('检查代码风格、运行单元测试、构建前端'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());

    // 工作中點了收起命令組：照你點的收著，那一列寫還在跑的那一條（CLI 寫的說明）。
    await tester.pumpWidget(wrap(live(commandRound(live: true, at: _later)), Brightness.light));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('正在执行 3 条命令'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('检查代码风格'), findsNothing);
    expect(find.text('构建前端'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('检查代码风格'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('命令之後緊接讀檔併入同一組並補寫統計；往下做編輯時斷開並將前組收起', (tester) async {
    await phone(tester);
    final withTrailingRead = [
      ...commandRound(at: _later).take(7),
      ToolEvent(uuid: 'c8', at: _later + 9500, id: 'read', name: 'Read', summary: 'src/login.ts'),
    ];
    await tester.pumpWidget(wrap(view(Fixed(withTrailingRead), live: true), Brightness.light));
    await tester.pump(const Duration(milliseconds: 500));
    // 緊接讀檔收進同一組（仍是最新一組，預設展開，標題後補寫「读 1」）。
    expect(find.text('正在执行 3 条命令'), findsOneWidget);
    expect(find.text('读 1'), findsOneWidget);
    expect(find.text('检查代码风格'), findsOneWidget);
    expect(find.text('读取'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());

    // 往下做了編輯（Edit）：命令組斷開，前面那一組不再是最新，照預設收著（且組裡有一條失敗時仍顯示「1 条失败」）。
    final afterEdit = [
      ...withTrailingRead,
      ResultEvent(uuid: 'r8', at: _later + 9800, id: 'read', ok: true, text: 'export const ok = true;'),
      ToolEvent(uuid: 'c9', at: _later + 10000, id: 'edit', name: 'Edit', summary: 'src/login.ts'),
    ];
    await tester.pumpWidget(wrap(view(Fixed(afterEdit), live: true), Brightness.light));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('运行了 3 条命令'), findsOneWidget);
    expect(find.text('读 1'), findsOneWidget);
    expect(find.text('1 条失败'), findsOneWidget);
    expect(find.text('检查代码风格'), findsNothing);
    expect(find.text('编辑'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('還在跑的那一條：動詞與轉圈是強調色；組裡有一條失敗時也一樣（只有失敗那一條自己的圖示是紅的）', (tester) async {
    await phone(tester);
    const c = TapColors.light;
    // 只看對話清單裡的（工作膠囊另有自己的動畫）。
    Iterable<Spinner> spinners() =>
        tester.widgetList<Spinner>(find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Spinner)));
    await tester.pumpWidget(wrap(view(Fixed(commandRound(live: true, at: _later)), live: true), Brightness.light));
    await tester.pump(const Duration(milliseconds: 500));
    // 「构建前端」那一條的動詞「运行」（前兩條做完了，照常是 --fg-2）。
    final verbs = tester.widgetList<Text>(find.text('运行')).map((text) => text.style?.color).toList();
    expect(verbs, [c.fg2, c.fg2, c.brand]);
    // 展開時只有「构建前端」那一條轉圈，是強調色：組裡有一條失敗也不跟著變紅，那一列只寫進度，不重複轉。
    expect(spinners().map((spinner) => spinner.color), [c.brand]);
    expect(find.text('2/3'), findsOneWidget);
    // 收起後底下的命令看不到了，改由那一列轉圈，照字色（--fg-2）。
    await tester.tap(find.text('正在执行 3 条命令'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(spinners().map((spinner) => spinner.color), [c.fg2]);
    await tester.pumpWidget(const SizedBox());
    // 沒有失敗時也一樣。
    final passing = [
      for (final event in commandRound(live: true, at: _later))
        event is ResultEvent && !event.ok
            ? ResultEvent(uuid: event.uuid, at: event.at, id: event.id, ok: true, text: '13 passed')
            : event,
    ];
    await tester.pumpWidget(wrap(view(Fixed(passing), live: true), Brightness.light));
    await tester.pump(const Duration(milliseconds: 500));
    expect(spinners().map((spinner) => spinner.color), [c.brand]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('超過 12 行的訊息收起來，點「展开」看全部', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(view(Fixed(conversation)), Brightness.light));
    await tester.pumpAndSettle();
    final long = find.textContaining('很长的一行');
    expect(tester.widget<Text>(long).maxLines, 12);
    await tester.tap(find.text('展开'));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(long).maxLines, isNull);
    expect(find.text('收起'), findsOneWidget);
  });

  testWidgets('你的訊息收起時：半透明氣泡把「展开」放在下一行且不畫淡出，不透明氣泡維持末行疊放', (tester) async {
    await phone(tester);

    bool hasFadeGradient() => tester
        .widgetList<DecoratedBox>(find.ancestor(of: find.text('展开'), matching: find.byType(DecoratedBox)))
        .any((box) => box.decoration is BoxDecoration && (box.decoration as BoxDecoration).gradient is LinearGradient);

    // 1) 不透明氣泡：「展开」疊在末行右側，且外層包有橫向漸層淡出。
    await tester.pumpWidget(wrap(view(Fixed(conversation)), Brightness.light));
    await tester.pumpAndSettle();
    final opaqueText = tester.getRect(find.textContaining('很长的一行'));
    final opaqueToggle = tester.getRect(find.text('展开'));
    expect(opaqueToggle.top, lessThan(opaqueText.bottom));
    expect(opaqueToggle.bottom, lessThanOrEqualTo(opaqueText.bottom + 1));
    expect(hasFadeGradient(), isTrue);

    // 2) 半透明氣泡（如液態玻璃 alpha < 1）：「展开」置於末行下方、不與末行同一列，不畫淡出，點擊仍可展開。
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) {
            final theme = TapTheme.of(context);
            return theme.copyWith(
              colors: theme.colors.copyWith(bubble: theme.colors.bubble.withValues(alpha: 0.62)),
              child: view(Fixed(conversation)),
            );
          },
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    final translucentText = tester.getRect(find.textContaining('很长的一行'));
    final translucentToggle = tester.getRect(find.text('展开'));
    expect(translucentToggle.top, greaterThanOrEqualTo(translucentText.bottom));
    expect(hasFadeGradient(), isFalse);
    await tester.tap(find.text('展开'));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.textContaining('很长的一行')).maxLines, isNull);
    expect(find.text('收起'), findsOneWidget);
  });

  testWidgets('你的訊息氣泡圓角：四角一樣，照主題的 radiusLg（官方 12）', (tester) async {
    await phone(tester);
    addTearDown(() => ThemeMetrics.use(ThemeMetrics.official));

    ThemeMetrics metricsWithRadius(double lg) => ThemeMetrics(
      lengths: TapLengths.official.copyWith(radiusLg: lg),
      buttonWeight: ThemeMetrics.official.buttonWeight,
      headingWeight: ThemeMetrics.official.headingWeight,
      buttonCase: ThemeMetrics.official.buttonCase,
      ease: ThemeMetrics.official.ease,
      fast: ThemeMetrics.official.fast,
      normal: ThemeMetrics.official.normal,
      panel: ThemeMetrics.official.panel,
    );

    BorderRadiusGeometry? bubbleRadiusOf() {
      final container = tester.widget<Container>(
        find.ancestor(of: find.textContaining('跑一下测试'), matching: find.byType(Container)).first,
      );
      return switch (container.decoration) {
        final BoxDecoration box => box.borderRadius,
        final InsetDecoration inset => inset.box.borderRadius,
        _ => null,
      };
    }

    // 1) 預設主題：四角 12。
    await tester.pumpWidget(wrap(view(Fixed(conversation)), Brightness.light));
    await tester.pumpAndSettle();
    expect(bubbleRadiusOf(), BorderRadius.circular(12));

    // 2) 圓角為 0 的主題（如構成主題）：氣泡四角全是 0。
    await tester.pumpWidget(
      wrap(ThemeMetricsScope(metrics: metricsWithRadius(0), child: view(Fixed(conversation))), Brightness.light),
    );
    await tester.pumpAndSettle();
    expect(bubbleRadiusOf(), BorderRadius.zero);

    // 3) 大圓角主題（如量測主題 --radius-lg: 20px）：四角 20。
    await tester.pumpWidget(
      wrap(ThemeMetricsScope(metrics: metricsWithRadius(20), child: view(Fixed(conversation))), Brightness.light),
    );
    await tester.pumpAndSettle();
    expect(bubbleRadiusOf(), BorderRadius.circular(20));

    // 4) 小圓角主題：四角 2。
    await tester.pumpWidget(
      wrap(ThemeMetricsScope(metrics: metricsWithRadius(2), child: view(Fixed(conversation))), Brightness.light),
    );
    await tester.pumpAndSettle();
    expect(bubbleRadiusOf(), BorderRadius.circular(2));

    // 5) 半透明氣泡同時套用 0 圓角主題：四角為 0，且收起時「展开」仍在下一行、不畫淡出。
    await tester.pumpWidget(
      wrap(
        ThemeMetricsScope(
          metrics: metricsWithRadius(0),
          child: Builder(
            builder: (context) {
              final theme = TapTheme.of(context);
              return theme.copyWith(
                colors: theme.colors.copyWith(bubble: theme.colors.bubble.withValues(alpha: 0.62)),
                child: view(Fixed(conversation)),
              );
            },
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(bubbleRadiusOf(), BorderRadius.zero);
    final textRect = tester.getRect(find.textContaining('很长的一行'));
    final toggleRect = tester.getRect(find.text('展开'));
    expect(toggleRect.top, greaterThanOrEqualTo(textRect.bottom));
    final hasFade = tester
        .widgetList<DecoratedBox>(find.ancestor(of: find.text('展开'), matching: find.byType(DecoratedBox)))
        .any((box) => box.decoration is BoxDecoration && (box.decoration as BoxDecoration).gradient is LinearGradient);
    expect(hasFade, isFalse);
  });

  testWidgets('收尾列：複製這一輪的回覆、用時與花費', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(view(Fixed(conversation)), Brightness.light));
    await tester.pumpAndSettle();
    // 第二輪的紀錄沒寫一輪結束、CLI 也不在工作：補上的收尾列一樣能複製（見 turn_footer_test.dart）。
    expect(find.bySemanticsLabel('复制这一轮的回复'), findsNWidgets(2));
    // 用時在步驟那一行與收尾列各寫一次。
    Finder coda(String text) => find.descendant(of: find.byType(TrailingWrap), matching: find.text(text));
    expect(coda('2s'), findsOneWidget);
    expect(coda('<\$0.01'), findsOneWidget);
  });

  testWidgets('還沒讀到、沒有對話、還沒對上紀錄時的說明；等你的卡片照樣在下面', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(view(Fixed(const [], loaded: false)), Brightness.light));
    expect(find.text('正在读取对话记录…'), findsOneWidget);
    await tester.pumpWidget(wrap(view(Fixed(const [])), Brightness.light));
    expect(find.text('还没有对话。在下面输入第一条消息，Claude Code 的回复会显示在这里。'), findsOneWidget);
    await tester.pumpWidget(wrap(view(Fixed(const [], reason: 'unbound'), footer: const Text('卡片')), Brightness.light));
    expect(find.textContaining('要到第一轮开始才会写下对话记录'), findsOneWidget);
    expect(find.text('卡片'), findsOneWidget);
  });

  testWidgets('還沒有對話時等你的卡片緊接著說明：說明的下外距 48 跟卡片的上外距合併，不再多隔 14', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(view(Fixed(const []), footer: const SizedBox(key: ValueKey('card'), height: 40)), Brightness.light),
    );
    await tester.pump();
    final text = tester.getRect(find.text('还没有对话。在下面输入第一条消息，Claude Code 的回复会显示在这里。'));
    expect(tester.getRect(find.byKey(const ValueKey('card'))).top - text.bottom, closeTo(48, 0.01));
  });

  // 空白處的浮水印（網頁端 `.chat.has-room .chat-pane::before`）：內容的底到對話區底還剩 160 以上、捲不起來時，右下角
  // （離右 16、離底 64，手機 104×65）淡淡地畫一隻吉祥物；內容滿了、或設定關掉「像素小图」時不畫。
  testWidgets('空白處的浮水印：右下角還空著才畫', (tester) async {
    await phone(tester);
    Finder mark() => find.descendant(of: find.byType(Conversation), matching: find.byType(MascotView));
    await tester.pumpWidget(wrap(view(Fixed(conversation)), Brightness.light));
    await tester.pumpAndSettle();
    expect(mark(), findsOneWidget);
    final rect = tester.getRect(mark());
    expect(rect.size, const Size(104, 65));
    expect(rect.right, closeTo(402 - 16, 0.01));
    expect(rect.bottom, closeTo(874 - 64, 0.01));
    expect(tester.widget<Opacity>(find.ancestor(of: mark(), matching: find.byType(Opacity)).first).opacity, 0.1);
    // 內容滿了（捲得起來）：不畫。
    final long = [
      for (var index = 0; index < 8; index++) ...[
        UserEvent(uuid: 'u$index', at: 1000 + index * 100, text: '第 $index 个问题'),
        AssistantEvent(uuid: 'a$index', at: 1050 + index * 100, text: List.filled(4, '一段比较长的回答').join('\n\n')),
        TurnEvent(at: 1060 + index * 100, ms: 10),
      ],
    ];
    await tester.pumpWidget(wrap(view(Fixed(long)), Brightness.light));
    await tester.pumpAndSettle();
    expect(mark(), findsNothing);
    // 設定關掉「像素小图」：不畫。
    await tester.pumpWidget(
      wrap(
        ViewPrefs(
          data: const ViewPrefsData(uiSize: 13, chatSize: 14, enterSends: false, keybar: true, mascots: false),
          child: view(Fixed(conversation)),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(mark(), findsNothing);
  });

  testWidgets('展開一段過程：無論停在底部或往上翻閱，點的那一列標題都留在原處不跳走', (tester) async {
    await phone(tester);
    final events = [
      for (var index = 0; index < 4; index++) ...[
        UserEvent(uuid: 'u$index', at: 1000 + index * 1000, text: '第 $index 个问题'),
        ToolEvent(uuid: 't$index', at: 1100 + index * 1000, id: 'x$index', name: 'Bash', summary: 'npm test'),
        ResultEvent(uuid: 'r$index', at: 1200 + index * 1000, id: 'x$index', ok: true, text: 'ok'),
        AssistantEvent(uuid: 'a$index', at: 1300 + index * 1000, text: List.filled(5, '一段比较长的回答').join('\n\n')),
        TurnEvent(at: 1400 + index * 1000, ms: 300),
      ],
    ];
    await tester.pumpWidget(wrap(view(Fixed(events)), Brightness.light));
    await tester.pumpAndSettle();
    // 最後一輪的過程（清單從底部排起，`.first` 是最下面那一輪的）：展開後標題留在原處，步驟往下長出，不被踢出屏頂。
    final firstFoldEl = traceButton().first.evaluate().single;
    final firstFold = find.byElementPredicate((element) => identical(element, firstFoldEl));
    final beforeBottom = tester.getRect(firstFold).top;
    await tester.tap(firstFold);
    await tester.pumpAndSettle();
    expect(find.text('运行了 1 条命令'), findsOneWidget);
    expect(tester.getRect(firstFold).top, closeTo(beforeBottom, 0.5));
    // 往上翻閱（離底部 48 以上）再展開：點的那一列同樣留在原處。
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
    await tester.pumpAndSettle();
    // 每一輪的那一列寫的一樣：認同一個元件。
    final fold = traceButton().hitTestable().evaluate().first;
    final same = find.byElementPredicate((element) => identical(element, fold));
    final before = tester.getRect(same).top;
    await tester.tap(same);
    await tester.pumpAndSettle();
    expect(tester.getRect(same).top, closeTo(before, 0.5));
  });

  testWidgets('CLI 在工作：底部浮著工作膠囊，第 0 秒起顯示用時且不寫「工作中」；等待與壓縮顯示對應狀態；點了回到最新', (tester) async {
    await phone(tester);
    var taps = 0;
    await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(testNow)), () async {
      await tester.pumpWidget(
        wrap(
          Center(
            child: LivePill(agent: 'claude', model: 'Opus 5.5', since: testNow, onTap: () => taps++),
          ),
          Brightness.light,
        ),
      );
      expect(find.text('Opus 5.5'), findsWidgets);
      expect(find.text('工作中'), findsNothing);
      expect(find.text('0s'), findsWidgets);
      await tester.tap(find.byType(LivePill));
      expect(taps, 1);
      // 停下來等子代理：寫「等待中」與用時。
      await tester.pumpWidget(
        wrap(
          Center(
            child: LivePill(agent: 'claude', model: 'Opus 5.5', status: '等待中', since: testNow - 5000, onTap: () {}),
          ),
          Brightness.light,
        ),
      );
      expect(find.text('等待中'), findsWidgets);
      expect(find.text('5s'), findsWidgets);
      await tester.pumpWidget(const SizedBox());
    });
  });

  test('金額照網頁端的寫法', () {
    expect(formatUsd(0), r'$0');
    expect(formatUsd(0.004), r'<$0.01');
    expect(formatUsd(1.5), r'$1.50');
    expect(formatUsd(1234.4), r'$1,234');
  });
}
