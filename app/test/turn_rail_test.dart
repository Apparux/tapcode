// 對話右側的跳轉點（pages/session/turn_rail.dart 接在 conversation.dart）：手機上至少兩輪才出現，貼著右緣、上下置中，
// 讀到的那一條長一點；點擊打開「跳到某一轮」那一頁（每一輪一列，讀到的那一列淡紫底），點一列收起那一頁、捲到那一輪
// 並閃一下；往上捲時讀到的那一條跟著換；前面還有紀錄時清單最上面可以讀更早的；那一頁可以往右滑收起。大小照網頁端
// 量到的（measure.mjs 的 rail 情境）。電腦版（DeskTurnRail）是整段對話的縮影：滑過寫出那一輪問了什麼，點了跳過去、按住拖動
// 翻頁、滾輪照樣捲動對話；「提问清单」按鈕（或鍵盤移到縮影上）打開清單，滑到某一輪浮出詳情，點清單跳過去。觸控的縮影
// （TouchMinimap）只在捲動時出現。
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/view_prefs.dart' show chatColumn;
import 'package:tap_code/pages/session/chat_minimap.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/question_pin.dart' show PinnedQuestion;
import 'package:tap_code/pages/session/turn_rail.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;

/// 一段對話：[rounds] 輪，每一輪一句提問、一段很長的回覆；[earlier] 是前面還沒讀進來幾輪。長按選一輪的測試
/// （turn_pick_test.dart）也用它。
class RailRounds extends ChangeNotifier implements TranscriptSource, TranscriptRounds {
  RailRounds(int rounds, {this.earlier}) : _list = _events(rounds);

  final List<TranscriptEvent> _list;
  final int? earlier;
  final asked = <int>[];

  static List<TranscriptEvent> _events(int rounds) => [
    for (var i = 1; i <= rounds; i++) ...[
      UserEvent(uuid: 'u$i', at: i * 1000, text: '第 $i 个问题'),
      AssistantEvent(uuid: 'a$i', at: i * 1000 + 500, text: List.filled(12, '第 $i 轮的回答很长很长。').join('\n\n')),
    ],
  ];

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => earlier != null && earlier! > 0;
  @override
  bool get older => false;
  @override
  EventLog get events => EventLog.of(_list);
  @override
  Timeline get timeline => buildTimeline(_list);
  @override
  List<Subagent> get subagents => const [];
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('沒有圖'));
  @override
  Future<void> loadOlder() async {}
  @override
  int? get roundsBefore => earlier;
  @override
  Future<void> loadOlderPrompts(int prompts) async => asked.add(prompts);
}

Widget railView(TranscriptSource feed, {bool? touch}) => Builder(
  builder: (context) => UiScale(
    touch: touch ?? true,
    child: ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Conversation(feed: feed, agent: 'claude', live: false, onMissing: (_) {}),
    ),
  ),
);

/// 電腦版：1280×860 的視窗，對話區在網頁端量到的位置（會話欄 272 寬、頂欄 46 高、下面的輸入區與狀態列 172.8 高），對話欄
/// 寬照會話區的 1008 算（786.2）。[column] 是 false 時沒有對話欄寬度（子代理的過程那類）。
Widget deskView(TranscriptSource feed, {bool column = true, double width = 1008}) => Builder(
  builder: (context) => UiScale(
    touch: false,
    child: ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Padding(
        padding: EdgeInsets.fromLTRB((1280 - width) * desktopPx, 46 * desktopPx, 0, 172.8 * desktopPx),
        child: column
            ? ChatColumn(
                width: chatColumn(width * desktopPx, 'full', px: desktopPx),
                // Claude Code 的會話（對上了 CLI 的對話）：收尾列的「更多」有分叉與回到这一轮之前，跟網頁端量的一樣。
                child: Conversation(
                  feed: feed,
                  agent: 'claude',
                  live: false,
                  onMissing: (_) {},
                  onFork: () async {},
                  onRewind: (_, _) {},
                ),
              )
            : Conversation(feed: feed, agent: 'claude', live: false, onMissing: (_) {}),
      ),
    ),
  ),
);

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Finder get _ticks => find.byType(TurnTicks);
Finder get _pill => find.bySemanticsLabel(RegExp('^轮次大纲'));
Finder get _desk => find.byType(DeskTurnRail);

Finder _inSheet(Finder matching) => find.descendant(of: find.byType(TurnList), matching: matching);

Future<void> _showInSheet(WidgetTester tester, Finder target) async {
  final list = find.descendant(
    of: find.descendant(of: find.byType(TurnList), matching: find.byType(ListView)),
    matching: find.byType(Scrollable),
  );
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(target, -120, scrollable: list);
  }
  await tester.ensureVisible(target);
  await _settle(tester);
}

/// 縮影這一刻畫在哪裡（畫面上的位置）：左右是接得到指標的範圍。
Rect _map(WidgetTester tester) {
  final region = find.byType(MinimapRegion);
  final scene = tester.widget<MinimapRegion>(region).scene;
  final box = tester.renderObject<RenderBox>(region);
  return Rect.fromPoints(
    box.localToGlobal(Offset(0, scene.top)),
    box.localToGlobal(Offset(box.size.width, scene.top + scene.height)),
  );
}

/// 某一輪的提問在縮影上的哪裡（畫面上的位置）。
Offset _turnAt(WidgetTester tester, int turn) {
  final region = find.byType(MinimapRegion);
  final box = tester.renderObject<RenderBox>(region);
  return box.localToGlobal(Offset(box.size.width - 14, tester.widget<MinimapRegion>(region).scene.turnY(turn)! + 1));
}

/// 縮影上加長的線在哪一輪；沒有滑過時是 null。
int? _lensTurn(WidgetTester tester) {
  final scene = tester.widget<MinimapRegion>(find.byType(MinimapRegion)).scene;
  final paint = tester
      .widgetList<CustomPaint>(find.descendant(of: find.byType(MinimapRegion), matching: find.byType(CustomPaint)))
      .map((paint) => paint.painter)
      .whereType<MinimapPainter>()
      .single;
  final y = paint.lens.value;
  return y == null ? null : scene.turnAt(y + 1);
}

/// 對話清單裡的那一句（不是停在頁頂的、提示裡的）。
Finder _inChat(String text) => find.descendant(of: find.byType(CustomScrollView), matching: find.text(text));

Finder get _listButton => find.bySemanticsLabel('提问清单');

/// 浮動的提問清單（`.turn-list`）在畫面上的位置：清單外框是包著 TurnList 的那個 Container。
Rect _deskList(WidgetTester tester) =>
    tester.getRect(find.ancestor(of: find.byType(TurnList), matching: find.byType(Container)).first);

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('手機端輪次大綱膠囊與半屏大綱抽屜（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(railView(RailRounds(4)), brightness));
      await _settle(tester);
      await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/turn_rail_${brightness.name}.png'));
      await tester.tap(_pill);
      await _settle(tester);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/turn_list_${brightness.name}.png'));
    });
  }

  testWidgets('手機端至少兩輪才出現左上角輪次膠囊（不佔右側 29px 邊欄）；預設停在最後一輪', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(railView(RailRounds(1)), Brightness.light));
    await _settle(tester);
    expect(_ticks, findsNothing);
    expect(_pill, findsNothing);
    await tester.pumpWidget(wrap(railView(RailRounds(4)), Brightness.light));
    await _settle(tester);
    expect(_ticks, findsNothing);
    expect(_pill, findsOneWidget);
    final pill = tester.getRect(_pill);
    expect(pill.left, closeTo(10, 0.5));
    // 最後一輪的提問停在頁頂 8：膠囊讓到它下面 8。
    final pinned = tester.getRect(
      find.descendant(of: find.byType(PinnedQuestion), matching: find.byType(Container)).first,
    );
    expect(pinned.top, closeTo(8, 0.1));
    expect(pill.top, closeTo(pinned.bottom + 8, 0.5));
    expect(pill.height, closeTo(34, 0.5));
    expect(find.text('4/4'), findsOneWidget);
  });

  testWidgets('電腦上沒有對話欄寬度時不顯示；接得到指標的範圍不超出對話欄右邊的留白', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(wrap(deskView(RailRounds(4), column: false), Brightness.light));
    await _settle(tester);
    expect(_ticks, findsNothing);
    expect(_desk, findsNothing);
    // 會話區 800 寬（右側欄並排）：對話欄讓出縮影要的 32。
    await tester.pumpWidget(wrap(deskView(RailRounds(4), width: 800), Brightness.light));
    await _settle(tester);
    expect(_map(tester).width, closeTo(32, 0.1));
    expect(tester.getRect(find.text('第 4 个问题')).right, lessThanOrEqualTo(_map(tester).left + 0.1));
    // 夠寬時 44。
    await tester.pumpWidget(wrap(deskView(RailRounds(4)), Brightness.light));
    await _settle(tester);
    expect(_map(tester).width, closeTo(44, 0.1));
    expect(_ticks, findsNothing);
  });

  testWidgets('內容不滿一頁時不顯示縮影', (tester) async {
    await _desktop(tester);
    tester.view.physicalSize = const Size(1280, 1200);
    await tester.pumpWidget(wrap(deskView(RailRounds(1)), Brightness.light));
    await _settle(tester);
    expect(_map(tester).height, 0);
    expect(_listButton.hitTestable(), findsNothing);
  });

  testWidgets('觸控的寬螢幕：縮影只在捲動時出現', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(
      wrap(
        UiScale(
          touch: true,
          child: Center(
            child: SizedBox(
              width: 800,
              child: ChatColumn(
                width: 760,
                child: Conversation(feed: RailRounds(4), agent: 'claude', live: false, onMissing: (_) {}),
              ),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await _settle(tester);
    expect(_desk, findsNothing);
    expect(find.byType(TouchMinimap), findsOneWidget);
    double opacity() => tester
        .widget<AnimatedOpacity>(find.descendant(of: find.byType(TouchMinimap), matching: find.byType(AnimatedOpacity)))
        .opacity;
    expect(opacity(), 0);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 200));
    await tester.pump(const Duration(milliseconds: 200));
    expect(opacity(), 1);
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 1200));
    expect(opacity(), 0);
  });

  testWidgets('窄欄的縮影仍能開啟提問清單並跳到第一輪', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(wrap(deskView(RailRounds(4), width: 800), Brightness.light));
    await _settle(tester);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(1, 1));
    addTearDown(mouse.removePointer);
    await mouse.moveTo(_map(tester).center);
    await _settle(tester);
    expect(find.byType(TurnList), findsNothing);
    await tester.tapAt(tester.getCenter(_listButton), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(find.byType(TurnList), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(TurnList), matching: find.text('第 1 个问题')));
    await _settle(tester);
    expect(find.byType(TurnList), findsNothing);
    expect(_desk, findsOneWidget);
  });

  testWidgets('點膠囊打開輪次大綱，點一列跳過去：抽屜收起，那一輪捲到頂端安全區下方、膠囊換成目前輪次', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(railView(RailRounds(6)), Brightness.light));
    await _settle(tester);
    await tester.tap(_pill);
    await _settle(tester);
    expect(find.text('轮次大纲'), findsOneWidget);
    expect(find.text('共 6 轮'), findsOneWidget);
    final firstPrompt = _inSheet(find.text('第 1 个问题'));
    await _showInSheet(tester, firstPrompt);
    expect(_inSheet(find.text('第 1 轮')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^第 1 轮，第 1 个问题，${RegExp.escape(_clock(1000))}')), findsOneWidget);
    await tester.tap(firstPrompt);
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await _settle(tester);
    expect(find.text('轮次大纲'), findsNothing);
    final bubble = tester.getRect(find.text('第 1 个问题'));
    // 泡泡的頂端避讓手機頂部膠囊／搜尋鈕（46 附近，字在泡泡裡往下 10）。
    expect(bubble.top, closeTo(46 + 10, 3));
    expect(find.text('1/6'), findsOneWidget);
  });

  testWidgets('輪次大綱抽屜：點關閉鍵、按 Esc 與點遮罩都可收起', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(railView(RailRounds(3)), Brightness.light));
    await _settle(tester);
    await tester.tap(_pill);
    await _settle(tester);
    expect(find.text('轮次大纲'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('关闭轮次大纲'));
    await _settle(tester);
    expect(find.text('轮次大纲'), findsNothing);
    await tester.tap(_pill);
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _settle(tester);
    expect(find.text('轮次大纲'), findsNothing);
    await tester.tap(_pill);
    await _settle(tester);
    await tester.tapAt(const Offset(200, 40));
    await _settle(tester);
    expect(find.text('轮次大纲'), findsNothing);
  });

  testWidgets('前面還有沒讀進來的：膠囊計總輪數，大綱最上面一列可讀取更早的對話', (tester) async {
    await phone(tester);
    final feed = RailRounds(3, earlier: 5);
    await tester.pumpWidget(wrap(railView(feed), Brightness.light));
    await _settle(tester);
    expect(find.text('8/8'), findsOneWidget);
    await tester.tap(_pill);
    await _settle(tester);
    expect(find.text('共 8 轮'), findsOneWidget);
    final older = _inSheet(find.text('读取更早的对话'));
    await _showInSheet(tester, older);
    expect(_inSheet(find.text('第 6 轮')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^第 6 轮，第 1 个问题，${RegExp.escape(_clock(1000))}')), findsOneWidget);
    await tester.tap(older);
    await _settle(tester);
    expect(feed.asked, [20]);
  });

  for (final brightness in Brightness.values) {
    testWidgets('電腦版：滑過縮影寫出那一輪問了什麼；打開清單，滑到一列浮出詳情（${brightness.name}）', (tester) async {
      await _desktop(tester);
      await tester.pumpWidget(wrap(deskView(RailRounds(15)), brightness));
      await _settle(tester);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(_turnAt(tester, 6));
      await _settle(tester);
      expect(find.text('第 7 轮 · ${_clock(7000)}'), findsOneWidget);
      await mouse.moveTo(tester.getCenter(_listButton));
      await mouse.down(tester.getCenter(_listButton));
      await mouse.up();
      await _settle(tester);
      await mouse.moveTo(tester.getCenter(_inSheet(find.text('第 2 个问题'))));
      await _settle(tester);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/turn_rail_desk_${brightness.name}.png'));
      await mouse.removePointer();
    });
  }

  testWidgets('電腦版的位置與大小：縮影貼著右緣、置中偏上 24；清單 320 寬、離右緣 40；詳情在清單左邊 8', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(wrap(deskView(RailRounds(15)), Brightness.light));
    await _settle(tester);
    expect(_ticks, findsNothing);
    // 對話區 [272, 46] 到 [1280, 687.2]，高 641.2：內容很長時縮影是 62%。
    final map = _map(tester);
    expect([map.right, map.height], [closeTo(1280, 0.1), closeTo(641.2 * 0.62, 0.2)]);
    expect(map.center.dy, closeTo(46 + 641.2 / 2 - 24, 0.2));
    // 每一輪是一顆按鈕，名稱寫第幾輪與提問的開頭。
    expect(find.semantics.byLabel('第 15 轮：第 15 个问题'), findsOne);
    expect(find.semantics.byLabel('第 1 轮：第 1 个问题'), findsOne);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(map.center);
    await _settle(tester);
    final button = tester.getRect(_listButton);
    expect(button.top, closeTo(map.bottom + 8, 0.2));
    await mouse.moveTo(button.center);
    await mouse.down(button.center);
    await mouse.up();
    await _settle(tester);
    final list = _deskList(tester);
    expect([list.left, list.width], [closeTo(920, 0.01), closeTo(320, 0.01)]);
    expect([list.top, list.height], [closeTo(129.3, 0.2), closeTo(474.7, 0.2)]);
    // 讀到的那一輪（最後一輪）字深、500 粗。
    final last = tester.widget<Text>(_inSheet(find.text('第 15 个问题')));
    expect(last.style?.fontWeight, FontWeight.w500);
    // 滑到第二列：那一列淡灰底，縮影上那一輪的線也變長；詳情卡在清單左邊 8，對齊那一列（往上 6）。
    await mouse.moveTo(tester.getCenter(_inSheet(find.text('第 2 个问题'))));
    await _settle(tester);
    expect(_lensTurn(tester), 1);
    final row = tester.getRect(
      find.ancestor(of: _inSheet(find.text('第 2 个问题')), matching: find.byType(Container)).first,
    );
    expect([row.left, row.top, row.height], [closeTo(926, 0.01), closeTo(166.1, 0.2), closeTo(30.85, 0.05)]);
    final card = tester.getRect(
      find.ancestor(of: find.text('第 2 轮 · ${_clock(2000)}'), matching: find.byType(Container)).last,
    );
    expect([card.right, card.width, card.top], [closeTo(912, 0.01), closeTo(340, 0.01), closeTo(160.1, 0.2)]);
    // 滑出去 160 毫秒後收起。
    await mouse.moveTo(const Offset(500, 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(TurnList), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(TurnList), findsNothing);
    expect(_lensTurn(tester), isNull);
    await mouse.removePointer();
  });

  testWidgets('電腦版：點清單的一列、點縮影上的一句都跳過去', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(wrap(deskView(RailRounds(6)), Brightness.light));
    await _settle(tester);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(_map(tester).center);
    await _settle(tester);
    await tester.tapAt(tester.getCenter(_listButton), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    await tester.tapAt(tester.getCenter(_inSheet(find.text('第 1 个问题'))), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await _settle(tester);
    expect(find.byType(TurnList), findsNothing);
    // 第一輪的泡泡捲到對話區頂端附近（閱讀線以上）。
    expect(tester.getRect(find.text('第 1 个问题')).top, inInclusiveRange(46, 46 + 96));
    // 點縮影上第四輪的那一句。
    await tester.tapAt(_turnAt(tester, 3), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await _settle(tester);
    expect(tester.getRect(_inChat('第 4 个问题')).top, inInclusiveRange(46, 46 + 96));
    await mouse.removePointer();
  });

  testWidgets('電腦版的鍵盤：Tab 移到縮影上浮出清單，上下鍵選一輪、Enter 跳過去、Esc 收起', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(wrap(deskView(RailRounds(5)), Brightness.light));
    await _settle(tester);
    expect(find.byType(TurnList), findsNothing);
    final focus = Focus.of(tester.element(find.descendant(of: _desk, matching: find.byType(MouseRegion)).first));
    focus.requestFocus();
    await _settle(tester);
    expect(find.byType(TurnList), findsOneWidget);
    expect(_lensTurn(tester), 4);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await _settle(tester);
    // 鍵盤選到的那一輪（第三輪）：縮影上的線加長，清單旁浮出它的詳情。
    expect(_lensTurn(tester), 2);
    expect(find.text('第 3 轮 · ${_clock(3000)}'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await _settle(tester);
    expect(tester.getRect(_inChat('第 3 个问题')).top, inInclusiveRange(46, 46 + 96));
    expect(find.byType(TurnList), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await _settle(tester);
    expect(find.byType(TurnList), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _settle(tester);
    expect(find.byType(TurnList), findsNothing);
  });

  testWidgets('電腦版：在縮影上滾滾輪照樣捲動對話；點還沒讀進來的那一段往前讀', (tester) async {
    await _desktop(tester);
    final feed = RailRounds(3, earlier: 5);
    await tester.pumpWidget(wrap(deskView(feed), Brightness.light));
    await _settle(tester);
    final scroll = tester.state<ScrollableState>(
      find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable)).first,
    );
    expect(scroll.position.pixels, 0);
    final map = _map(tester);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.hover(map.center));
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -42)));
    await tester.pump();
    expect(scroll.position.pixels, closeTo(42 * desktopPx, 0.1));
    expect(find.byType(TurnList), findsNothing);
    await tester.sendEventToBinding(mouse.removePointer());
    await _settle(tester);
    // 點最上面（還沒讀進來）：往前讀到它。
    await tester.tapAt(Offset(map.right - 14, map.top + 2), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(feed.asked, isNotEmpty);
  });
}

String _clock(int at) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  final time = '${'${date.hour}'.padLeft(2, '0')}:${'${date.minute}'.padLeft(2, '0')}';
  return '${date.month}/${date.day} $time';
}
