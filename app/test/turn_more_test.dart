// 收尾列的「更多」與用量小框（pages/session/conversation.dart 的 _TurnFooter、turn_stats.dart），與回到這一輪之前從「⋯」
// 旁彈出的 CLI 動作選單（rewind_menu.dart）：
// - 「更多」照網頁端列出（web/src/Conversation.tsx 的 actions）：電腦上是从这里分叉（最新一則回覆）與回到这一轮之前（CLI
//   能回退），右邊淡色的等寬小字；手機上前面多回到提问（後面一條分隔線）。從按鈕左緣、下面 4 拉出，打開時按鈕淡灰底。
//   CLI 不能回退、會話不能分叉時不列；什麼都沒有就沒有這顆按鈕。
// - 頁首那一輪的提問還沒讀進來（cut）：照樣有「回到这一轮的提问」，點了先往前讀到那一輪再捲過去。
// - 用量小框（TurnStats.tsx）：左緣對齊用量那一顆、底邊在它上面 6；這一輪、完成時刻、花費與 token、用時與回覆次數與快取
//   命中、各類 token 與花費、一句說明。
// - 回到這一輪之前（MenuSheet.tsx 的 MenuPopover）：標題、那一輪的提問、CLI 的動作（中文）、說明、在终端里操作。
// 數字是網頁端量的（measure.mjs 的 turn 情境 STEP=more|stats|rewind）：電腦
// 「⋯」[456.9,608.6 26×26] → 選單 [456.9,638.6 227.3×74]，一列 32；手機選單 220 寬、一列 44、分隔 9；用量那一顆
// [484.9,609.6] → 小框 [484.9,354.3 280×249.3]；手機小框 260 寬；回退的選單電腦 300 寬、一項 32，手機 278.6 寬、一項 38，
// 都在「⋯」上面 6。
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/cli_menu.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/view_prefs.dart' show chatColumn;
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/rewind_menu.dart';
import 'package:tap_code/pages/session/turn_stats.dart';
import 'package:tap_code/state/cli_menu_controller.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show Spinner;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ChatColumn;

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;
import 'turn_footer_test.dart' show at, desktop, label, round, today;

/// 包成 App：主題與字包在 Navigator 外面，浮在最上層的選單與小框（Navigator 的 Overlay）也拿得到，跟 main.dart 一樣。
/// 電腦（滑鼠操作）整個 App 放大 14/13，連選單與小框。
Widget app(Widget page, {required bool desk, Brightness brightness = Brightness.light}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) {
    final themed = TapThemeScope(
      brightness: brightness,
      child: DefaultTextStyle.merge(
        style: const TextStyle(fontFamily: testSans),
        child: child!,
      ),
    );
    return desk ? UiScale(touch: false, child: themed) : themed;
  },
  home: page,
);

/// 對話（電腦：1280×860，對話區在會話欄 272 右邊、頂欄 46 下面、輸入區 172.8 上面，跟網頁端量的同一個位置）。
Widget chat(
  TranscriptSource feed, {
  required bool desk,
  String agent = 'claude',
  Future<void> Function()? onFork,
  void Function(String prompt, String turn)? onRewind,
  Widget Function(String turn, Widget button)? rewindMenu,
  ({String from, String to})? rewound,
}) => Builder(
  builder: (context) {
    final view = ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Conversation(
        feed: feed,
        agent: agent,
        live: false,
        onMissing: (_) {},
        onResult: (_) {},
        onTurnChanges: (_) {},
        onFork: onFork,
        onRewind: onRewind,
        rewindMenu: rewindMenu,
        rewound: rewound,
      ),
    );
    if (!desk) return view;
    return ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(272 * desktopPx, 46 * desktopPx, 0, 172.8 * desktopPx),
        child: ChatColumn(
          width: chatColumn(1008 * desktopPx, 'full', px: desktopPx),
          child: view,
        ),
      ),
    );
  },
);

/// 一輪有花費與 token 的（跟網頁端量的 share-round 那一輪同樣的數字）：用時 1m 23s、$0.24，7 次回覆。回覆很長：收尾列
/// 在畫面最下面（網頁端量的時候也是），小框放得下上方。
List<TranscriptEvent> priced({required int from}) => [
  UserEvent(uuid: 'up', at: from, text: '修好登录的测试，再截图看看页面'),
  AssistantEvent(
    uuid: 'ap',
    at: from + 80000,
    text: List.generate(40, (index) => '第 ${index + 1} 行的说明').join('\n\n'),
    model: 'claude-opus-5-5',
  ),
  TurnEvent(
    at: from + 83400,
    ms: 83400,
    cost: 0.24,
    tokens: TurnTokens(
      input: 10500,
      output: 1400,
      cacheRead: 294000,
      cacheWrite: 22400,
      replies: 7,
      costs: (input: 0.04, output: 0.03, cacheRead: 0.06, cacheWrite: 0.11),
    ),
  ),
];

/// 分頁讀進來的紀錄：一開始只有後面 [first] 筆（頁首那一輪的提問在前面），往前讀一次就全部讀進來。
class Paged extends ChangeNotifier implements TranscriptSource {
  Paged(this.all, {required int first}) : _from = all.length - first;

  final List<TranscriptEvent> all;
  int _from;
  var loads = 0;

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => _from > 0;
  @override
  bool get older => false;
  @override
  EventLog get events => EventLog.of(all.sublist(_from));
  @override
  Timeline get timeline => buildTimeline(all.sublist(_from));
  @override
  Future<void> loadOlder() async {
    loads++;
    _from = 0;
    notifyListeners();
  }

  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('沒有圖'));
  @override
  List<Subagent> get subagents => const [];
}

/// 選單裡的一列（名稱）：在 Overlay 裡，照名稱找它的按鈕。
Finder row(String text) => find.bySemanticsLabel(text);

/// 回退的動作選單（預覽用的假 Claude Code 畫的那一份，照網頁端量的時候一樣）。
CliMenu actions() => parseMenu([
  '▔' * 60,
  '   Rewind',
  '',
  '   Restore the code and/or conversation to the point before 跑一下测试，看看哪里有问题',
  '',
  '   ❯ 1. Restore code and conversation',
  '     2. Restore conversation',
  '     3. Restore code',
  '     4. Summarize from here',
  '     5. Never mind',
  '',
  '   Enter to continue · Esc to go back',
])!;

void main() {
  group('「更多」', () {
    testWidgets('電腦：最新一則回覆列出从这里分叉、回到这一轮之前（右邊淡色小字）；從「⋯」下面 4 拉出、不超出視窗，一列 32', (tester) async {
      await desktop(tester);
      final forked = <int>[];
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(
          app(
            chat(
              Fixed([...round('1', from: at(3, 20)), ...round('2', from: at(3, 25))]),
              desk: true,
              onFork: () async => forked.add(1),
              onRewind: (_, _) {},
            ),
            desk: true,
          ),
        );
        await tester.pumpAndSettle();
      });
      final more = label('更多操作：从这里分叉、回到这一轮之前');
      final button = tester.getRect(more);
      await tester.tap(more);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final fork = tester.getRect(row('从这里分叉'));
      final rewind = tester.getRect(row('回到这一轮之前'));
      // 「⋯」在收尾列的右端：選單從它的左緣拉出會超出視窗，改為離右邊 8。外框 1、內距 3.5，第一列在按鈕下面 4 再往下 4.5。
      expect(button.left + 192, greaterThan(1280 - 8));
      expect(fork.right + 4.5, closeTo(1280 - 8, 0.1));
      expect(fork.top - button.bottom, closeTo(4 + 4.5, 0.1));
      expect(fork.height, closeTo(30, 0.1));
      expect(rewind.top, closeTo(fork.bottom, 0.1));
      // 電腦版右鍵選單最窄 192。
      expect(fork.width + 9, greaterThanOrEqualTo(192));
      expect(find.text('另开会话'), findsOneWidget);
      expect(find.text('/rewind'), findsOneWidget);
      // 小字靠右，離列的右緣 9。
      expect(tester.getRect(find.text('/rewind')).right, closeTo(rewind.right - 9, 0.5));
      // 打開時「⋯」是淡灰底（`.turn-more.is-on`）。
      final on = tester.widget<Container>(find.descendant(of: more, matching: find.byType(Container)).first);
      expect((on.decoration as BoxDecoration?)?.color, TapColors.light.muted);
      // 分叉：開好了才收起選單。
      await tester.tap(row('从这里分叉'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(forked, [1]);
      expect(row('从这里分叉'), findsNothing);
      // 前面那一輪的「⋯」只有回到这一轮之前（分叉只放在最新一則回覆）。
      expect(label('更多操作：回到这一轮之前'), findsOneWidget);
    });

    testWidgets('手機：回到提问、从这里分叉（上面一條分隔線，隔 9）、回到这一轮之前；一列 44、最窄 220', (tester) async {
      await phone(tester);
      final rewinds = <(String, String)>[];
      final events = [...round('1', from: at(3, 20)), ...round('2', from: at(3, 25))];
      await tester.pumpWidget(
        app(
          chat(
            Fixed(events),
            desk: false,
            onFork: () async {},
            onRewind: (prompt, turn) => rewinds.add((prompt, turn)),
          ),
          desk: false,
        ),
      );
      await tester.pumpAndSettle();
      final more = label('更多操作：回到提问、从这里分叉、回到这一轮之前');
      final button = tester.getRect(more);
      await tester.tap(more);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final prompt = tester.getRect(row('回到提问'));
      final fork = tester.getRect(row('从这里分叉'));
      final rewind = tester.getRect(row('回到这一轮之前'));
      expect(prompt.right + 4.5, closeTo(402 - 8, 0.1));
      expect(prompt.top - button.bottom, closeTo(4 + 4.5, 0.1));
      expect(prompt.height, closeTo(42, 0.1));
      expect(prompt.width, closeTo(178.95, 0.5));
      // 分叉跟回到提问之間一條分隔線（上面隔 7）；回到这一轮之前緊接在分叉後面。
      expect(fork.top - prompt.bottom, closeTo(7, 0.1));
      expect(rewind.top, closeTo(fork.bottom, 0.1));
      // 回到这一轮之前：交出那一輪提問的 key 與收尾列的 key。
      await tester.tap(row('回到这一轮之前'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final items = buildTimeline(events).items;
      expect(rewinds, [(items.whereType<UserItem>().last.key, items.whereType<TurnItem>().last.key)]);
    });

    testWidgets('不能回退的 CLI、不能分叉的會話：不列；電腦上什麼都沒有就沒有「⋯」，手機上照樣有回到提问', (tester) async {
      await desktop(tester);
      final events = round('1', from: at(3, 20));
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(app(chat(Fixed(events), desk: true, agent: 'codex'), desk: true));
        await tester.pumpAndSettle();
      });
      expect(find.bySemanticsLabel(RegExp('^更多操作')), findsNothing);
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(app(chat(Fixed(events), desk: true, agent: 'codex', onFork: () async {}), desk: true));
        await tester.pumpAndSettle();
      });
      expect(label('更多操作：从这里分叉'), findsOneWidget);
      // 手機：Codex 沒有回到这一轮之前。
      await tester.pumpWidget(const SizedBox());
      tester.view.reset();
      await phone(tester);
      await tester.pumpWidget(app(chat(Fixed(events), desk: false, agent: 'codex'), desk: false));
      await tester.pumpAndSettle();
      expect(label('更多操作：回到提问'), findsOneWidget);
    });

    testWidgets('手機的「回到提问」：捲到這一輪的提問', (tester) async {
      await phone(tester);
      final long = List.generate(60, (index) => '第 ${index + 1} 行的说明').join('\n\n');
      await tester.pumpWidget(
        app(
          chat(Fixed([...round('1', from: at(3, 20)), ...round('2', from: at(3, 25), reply: long)]), desk: false),
          desk: false,
        ),
      );
      await tester.pumpAndSettle();
      // 停在頁頂的那一份不算。
      final asked = find.descendant(of: find.byType(CustomScrollView), matching: find.text('跑一下测试，看看哪里有问题'));
      expect(asked.hitTestable(), findsNothing);
      await tester.tap(label('更多操作：回到提问').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(row('回到提问'));
      await tester.pumpAndSettle();
      expect(asked.hitTestable(), findsOneWidget);
    });
  });

  // 跟網頁端的參考圖並排看（measure.mjs 的 turn 情境 STEP=more）。
  for (final desk in [true, false]) {
    testWidgets('「更多」打開的選單（${desk ? '電腦' : '手機'}）', (tester) async {
      // 1 倍截整個畫面（選單畫在 Navigator 的 Overlay 裡）：手機 402×874、電腦 1280×860。
      tester.view.physicalSize = desk ? const Size(1280, 860) : const Size(402, 874);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(
          app(
            chat(
              Fixed([...round('1', from: at(3, 20)), ...round('2', from: at(3, 25))]),
              desk: desk,
              onFork: () async {},
              onRewind: (_, _) {},
            ),
            desk: desk,
          ),
        );
        await tester.pumpAndSettle();
        // 打開選單時收尾列重畫（「⋯」照打開的樣子）：時刻照樣照固定的這一天寫。
        await tester.tap(find.bySemanticsLabel(RegExp('^更多操作：')).first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      });
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/turn_more_${desk ? 'desk' : 'phone'}_light.png'),
      );
    });
  }

  group('頁首那一輪的提問還沒讀進來（cut）', () {
    testWidgets('電腦上照樣有「回到这一轮的提问」：點了先往前讀到那一輪，再捲過去', (tester) async {
      await desktop(tester);
      final long = List.generate(60, (index) => '第 ${index + 1} 行的说明').join('\n\n');
      // 只讀進來最後兩筆（回覆與一輪結束）：提問還在前面。
      final feed = Paged(round('1', from: at(3, 20), reply: long), first: 2);
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(app(chat(feed, desk: true, onRewind: (_, _) {}), desk: true));
        await tester.pumpAndSettle();
      });
      expect(find.text('跑一下测试，看看哪里有问题'), findsNothing);
      // 沒有提問的一輪也有「回到这一轮的提问」與「回到这一轮之前」（網頁端的 asked 含 cut）。
      expect(label('回到这一轮的提问'), findsOneWidget);
      expect(label('更多操作：回到这一轮之前'), findsOneWidget);
      await tester.tap(label('回到这一轮的提问'));
      await tester.pumpAndSettle();
      expect(feed.loads, 1);
      expect(find.text('跑一下测试，看看哪里有问题').hitTestable(), findsOneWidget);
    });

    testWidgets('前面已經沒有了（不是 cut）：沒有提問的一輪不給「回到这一轮的提问」', (tester) async {
      await desktop(tester);
      final events = round('1', from: at(3, 20)).skip(3).toList();
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(app(chat(Fixed(events), desk: true, onRewind: (_, _) {}), desk: true));
        await tester.pumpAndSettle();
      });
      expect(label('回到这一轮的提问'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('^更多操作')), findsNothing);
    });
  });

  group('用量小框', () {
    testWidgets('電腦：左緣對齊用量那一顆、底邊在它上面 6，280 寬；這一輪、完成時刻、花費、token、各類一列', (tester) async {
      await desktop(tester);
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(app(chat(Fixed(priced(from: at(17, 32, 41))), desk: true), desk: true));
        await tester.pumpAndSettle();
      });
      final stats = find.bySemanticsLabel('这一轮的用量：用时 1m 23s，花费 \$0.24，查看 token 与缓存');
      final button = tester.getRect(stats);
      await withClock(Clock.fixed(today), () async {
        await tester.tap(stats);
        // 打開的那一格之後才開始淡入（rise-in 從下面 6 浮上來）：多推一格再推時間。
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      });
      final box = tester.getRect(find.byType(TurnStatsBox));
      expect(box.left, closeTo(button.left, 0.1));
      expect(box.bottom, closeTo(button.top - 6, 0.1));
      expect(box.width, closeTo(272, 0.1));
      // Bento 排法：元資訊膠囊、細隙分段條與四列明細，比網頁端的 249.3 略矮。
      expect(box.height, inInclusiveRange(200, 260));
      expect(find.text('这一轮'), findsOneWidget);
      expect(find.text('17:34 完成'), findsOneWidget);
      expect(find.text('\$0.24'), findsWidgets);
      expect(find.text('328k tokens'), findsOneWidget);
      for (final text in ['用时 1m 23s', '7 次回复', '缓存命中 89.94%', '10,500', '294,000', '22,400', '1,400']) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      for (final text in ['\$0.04', '\$0.06', '\$0.11', '\$0.03']) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      expect(find.text('按 API 标价估算，不含子代理；订阅额度不按这个计费。'), findsOneWidget);
      // 「这一轮」在框裡（外框 1、內距 12）；時刻靠右。
      expect(tester.getRect(find.text('这一轮')).left, closeTo(box.left + 13, 0.1));
      expect(tester.getRect(find.text('17:34 完成')).right, closeTo(box.right - 13, 0.1));
      // 四列一樣高（24）。
      final rows = ['10,500', '294,000', '22,400', '1,400'].map((text) => tester.getRect(find.text(text))).toList();
      for (var index = 2; index < rows.length; index++) {
        expect(rows[index].top - rows[index - 1].top, closeTo(24, 0.1));
      }
      // 點外面收起（收起的那一格之後才拿掉）。
      await tester.tapAt(const Offset(1200, 100));
      await tester.pump();
      await tester.pump();
      expect(find.byType(TurnStatsBox), findsNothing);
    });

    testWidgets('手機：260 寬，從用量的左緣拉出、不超出畫面；再點一次收起', (tester) async {
      await phone(tester);
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(app(chat(Fixed(priced(from: at(17, 32, 41))), desk: false), desk: false));
        await tester.pumpAndSettle();
      });
      final stats = find.bySemanticsLabel('这一轮的用量：用时 1m 23s，花费 \$0.24，查看 token 与缓存');
      final button = tester.getRect(stats);
      await withClock(Clock.fixed(today), () async {
        await tester.tap(stats);
        // 打開的那一格之後才開始淡入（rise-in 從下面 6 浮上來）：多推一格再推時間。
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      });
      final box = tester.getRect(find.byType(TurnStatsBox));
      expect(box.width, closeTo(250 * 13 / 14, 0.1));
      expect(box.left, closeTo(button.left, 0.1));
      expect(box.right, lessThanOrEqualTo(402 - 8));
      expect(box.bottom, closeTo(button.top - 6, 0.1));
      await tester.tap(stats);
      await tester.pump();
      await tester.pump();
      expect(find.byType(TurnStatsBox), findsNothing);
    });

    testWidgets('沒有價格時寫 token 總數與「tokens」；沒有記錄到用量時只寫一句', (tester) async {
      await phone(tester);
      Widget box(TurnItem item) => wrap(
        Center(
          child: SizedBox(width: 260, child: TurnStatsBox(item: item)),
        ),
        Brightness.light,
      );
      await tester.pumpWidget(
        box(
          TurnItem(
            key: 't',
            ms: 4000,
            tokens: TurnTokens(input: 1200, output: 300, cacheRead: 0, cacheWrite: 0, replies: 1),
          ),
        ),
      );
      expect(find.text('1.5k'), findsOneWidget);
      expect(find.text('tokens'), findsOneWidget);
      expect(find.text('这一轮用到的模型不在价格表里，没有估算花费。'), findsOneWidget);
      // 沒有的類別不列。
      expect(find.text('缓存读取'), findsNothing);
      await tester.pumpWidget(box(TurnItem(key: 't', ms: 0)));
      expect(find.text('这一轮没有记录到用量。'), findsOneWidget);
      expect(find.text('tokens'), findsNothing);
    });

    for (final brightness in lightOnly) {
      testWidgets('用量小框（${brightness.name}）', (tester) async {
        await phone(tester);
        await withClock(Clock.fixed(today), () async {
          await tester.pumpWidget(
            wrap(
              Align(
                alignment: Alignment.topLeft,
                child: RepaintBoundary(
                  key: const ValueKey('stats-shot'),
                  child: Builder(
                    builder: (context) => ColoredBox(
                      color: TapTheme.colorsOf(context).bg,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: SizedBox(
                          width: 260,
                          child: TurnStatsBox(item: buildTimeline(priced(from: at(17, 32, 41))).items.last as TurnItem),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              brightness,
            ),
          );
          await tester.pump();
        });
        await expectLater(
          find.byKey(const ValueKey('stats-shot')),
          matchesGoldenFile('goldens/turn_stats_${brightness.name}.png'),
        );
      });
    }
  });

  group('回到这一轮之前（CLI 的動作選單）', () {
    /// 一顆按鈕（電腦 26 見方，手機 40），回退的選單從它旁邊彈出。
    Widget anchored(MenuState? state, {required bool desk, List<String>? log}) => Align(
      alignment: const Alignment(-0.5, 0.6),
      child: RewindMenu(
        state: state,
        agent: 'claude',
        onChoose: (item) => log?.add('choose ${item.label}'),
        onCancel: () => log?.add('cancel'),
        onTerminal: () => log?.add('terminal'),
        child: SizedBox(
          key: const ValueKey('more'),
          width: desk ? 26 * desktopPx : 40,
          height: desk ? 26 * desktopPx : 40,
        ),
      ),
    );

    final open = MenuOpen(
      rewindCommand,
      menu: actions(),
      path: [const MenuStep(title: 'Rewind', label: '跑一下测试，\n看看哪里有问题')],
      session: false,
    );

    testWidgets('電腦：300 寬、在按鈕上方 6、左緣對齊；標題、那一輪的提問、動作（中文）一項 32、說明、在终端里操作', (tester) async {
      await desktop(tester);
      final log = <String>[];
      await tester.pumpWidget(app(anchored(open, desk: true, log: log), desk: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final button = tester.getRect(find.byKey(const ValueKey('more')));
      final panel = tester.getRect(find.byKey(rewindMenuKey));
      expect(panel.width, closeTo(284, 0.1));
      expect(panel.left, closeTo(button.left, 0.1));
      expect(panel.bottom, closeTo(button.top - 6, 0.1));
      // 提問的換行收成空白。
      expect(find.text('「跑一下测试， 看看哪里有问题」'), findsOneWidget);
      for (final text in ['恢复代码和对话', '恢复对话', '恢复代码', '从这里开始总结', '算了']) {
        expect(find.bySemanticsLabel(text), findsOneWidget, reason: text);
      }
      expect(tester.getRect(find.bySemanticsLabel('恢复对话')).height, closeTo(30, 0.1));
      expect(find.text('恢复代码仅还原 Claude 通过编辑工具修改的文件，通过命令或手动修改的文件不会还原。'), findsOneWidget);
      expect(tester.getRect(find.bySemanticsLabel('在终端里操作')).height, closeTo(30, 0.1));
      await tester.tap(find.bySemanticsLabel('恢复对话'));
      await tester.tap(find.bySemanticsLabel('在终端里操作'));
      expect(log, ['choose Restore conversation', 'terminal']);
      // Esc、點外面都是收起。
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.tapAt(const Offset(10, 10));
      expect(log, ['choose Restore conversation', 'terminal', 'cancel', 'cancel']);
    });

    testWidgets('手機：264 × 13/14 寬、一項 40；正在選的那一項轉圈，其他的淡一點、按不了', (tester) async {
      await phone(tester);
      final log = <String>[];
      await tester.pumpWidget(app(anchored(open.copyWith(busy: () => 2), desk: false, log: log), desk: false));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final panel = tester.getRect(find.byKey(rewindMenuKey));
      expect(panel.width, closeTo(264 * 13 / 14, 0.1));
      expect(tester.getRect(find.bySemanticsLabel('恢复对话')).height, closeTo(40, 0.1));
      await tester.tap(find.bySemanticsLabel('恢复代码'), warnIfMissed: false);
      expect(log, isEmpty);
      expect(find.descendant(of: find.bySemanticsLabel('恢复对话'), matching: find.byType(Spinner)), findsOneWidget);
      expect(
        tester
            .widget<Opacity>(find.ancestor(of: find.bySemanticsLabel('恢复代码'), matching: find.byType(Opacity)).first)
            .opacity,
        0.55,
      );
    });

    testWidgets('還在 CLI 的清單裡找那一輪：寫「正在 /rewind 的列表中查找这一轮…」，沒有提問與說明', (tester) async {
      await phone(tester);
      await tester.pumpWidget(app(anchored(const MenuOpening(rewindCommand), desk: false), desk: false));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('正在 /rewind 的列表中查找这一轮…'), findsOneWidget);
      expect(find.bySemanticsLabel('在终端里操作'), findsOneWidget);
      expect(find.textContaining('恢复代码仅还原'), findsNothing);
    });

    for (final brightness in lightOnly) {
      testWidgets('回到这一轮之前的選單（電腦，${brightness.name}）', (tester) async {
        await desktop(tester);
        await tester.pumpWidget(
          app(
            Builder(
              builder: (context) => ColoredBox(color: TapTheme.colorsOf(context).bg, child: anchored(open, desk: true)),
            ),
            desk: true,
            brightness: brightness,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/rewind_menu_${brightness.name}.png'));
      });
    }
  });

  group('回到某一輪之前藏起被丟掉的那一段', () {
    testWidgets('從那一輪的提問到當時最後一項都不畫；兩端找不到時照原樣', (tester) async {
      await phone(tester);
      final events = [...round('1', from: at(3, 20)), ...round('2', from: at(3, 25), reply: '第二轮的回复。')];
      final items = buildTimeline(events).items;
      final second = items.whereType<UserItem>().last.key;
      await tester.pumpWidget(
        wrap(chat(Fixed(events), desk: false, rewound: (from: second, to: items.last.key)), Brightness.light),
      );
      await tester.pumpAndSettle();
      expect(find.text('第二轮的回复。'), findsNothing);
      expect(find.text('测试结果：12 项通过。'), findsOneWidget);
      await tester.pumpWidget(
        wrap(chat(Fixed(events), desk: false, rewound: (from: 'missing', to: items.last.key)), Brightness.light),
      );
      await tester.pumpAndSettle();
      expect(find.text('第二轮的回复。'), findsOneWidget);
      // 回到第一輪之前（整段都藏起來）：跟還沒有對話一樣寫「还没有对话」（網頁端照畫的項目判斷）。
      final first = items.whereType<UserItem>().first.key;
      await tester.pumpWidget(
        wrap(chat(Fixed(events), desk: false, rewound: (from: first, to: items.last.key)), Brightness.light),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('还没有对话'), findsOneWidget);
    });
  });
}
