// 問的那句停在頁頂（pages/session/question_pin.dart 接在 conversation.dart）：停的是哪一句、被下一句推走時逐格不跳、點了回到
// 這一輪的開頭、讀屏不重複念；往前讀、串流變長、換會話、改尺寸時不會停錯；頁頂浮著的按鈕往下讓開。停哪一句的規則另見
// question_pin_logic_test.dart。右緣縮影的拖動與跳轉也在這裡（要真的清單）。
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart' show RenderParagraph, SemanticsNode;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/chat_minimap.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/turn_rail.dart' show OutlinePrompt;
import 'package:tap_code/pages/session/chat_minimap.dart';
import 'package:tap_code/pages/session/chat_search.dart' show ChatSearchButton;
import 'package:tap_code/pages/session/conversation.dart' show Conversation;
import 'package:tap_code/pages/session/question_pin.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;
import 'turn_rail_test.dart' show deskView, railView;

String _question(int turn) => '第 $turn 轮：这个页面为什么会慢';

/// 可以往前接、往後長的一段對話。
class _Feed extends ChangeNotifier implements TranscriptSource, TranscriptRounds, TranscriptOutline {
  _Feed(int from, int to, {this.paragraphs = 14, this.unread = 0}) {
    for (var i = from; i <= to; i++) {
      list.addAll(round(i));
    }
  }

  final int paragraphs;
  int unread;
  final list = <TranscriptEvent>[];
  final asked = <int>[];

  List<TranscriptEvent> round(int i) => [
    UserEvent(uuid: 'u$i', at: i * 60000, text: _question(i)),
    AssistantEvent(
      uuid: 'a$i',
      at: i * 60000 + 500,
      text: [for (var p = 0; p < paragraphs; p++) '第 $i 轮第 $p 段。${'这里写原因与数字。' * (3 + (i + p) % 5)}'].join('\n\n'),
    ),
  ];

  void change(VoidCallback edit) {
    edit();
    notifyListeners();
  }

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => unread > 0;
  @override
  bool get older => false;
  @override
  EventLog get events => EventLog.of([...list]);
  @override
  Timeline get timeline => buildTimeline([...list]);
  @override
  List<Subagent> get subagents => const [];
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('沒有圖'));
  @override
  Future<void> loadOlder() async {}
  @override
  int? get roundsBefore => unread;
  @override
  Future<void> loadOlderPrompts(int prompts) async => asked.add(prompts);
  @override
  List<OutlinePrompt> get outline => [for (var i = 1; i <= unread; i++) (offset: i, at: i * 60000, text: '更早的第 $i 句')];
  @override
  bool get outlineLoading => false;
  @override
  void Function(int count)? get moreOutline => null;
}

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Finder get _pin => find.byType(PinnedQuestion);

/// 停著的那一句寫的字；沒有停著時是 null。
String? _pinned(WidgetTester tester) {
  if (_pin.evaluate().isEmpty) return null;
  return tester.widget<Text>(find.descendant(of: _pin, matching: find.byType(Text)).last).data;
}

RenderQuestionPin _host(WidgetTester tester) => tester.renderObject<RenderQuestionPin>(
  find.byElementPredicate((element) => element.renderObject is RenderQuestionPin && element is RenderObjectElement),
);

ScrollPosition _scroll(WidgetTester tester) => tester
    .state<ScrollableState>(find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable)).first)
    .position;

/// 清單裡（不是停著的那一份）某一句的泡泡文字的位置。
Finder _inChat(String text) =>
    find.descendant(of: find.byType(CustomScrollView), matching: find.text(text, skipOffstage: false));

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// 往上捲到某一句剛好在頁面 [y] 的地方（畫面上的座標）。
Future<void> _bring(WidgetTester tester, int turn, double y) async {
  for (var i = 0; i < 200 && _inChat(_question(turn)).evaluate().isEmpty; i++) {
    _scroll(tester).jumpTo(_scroll(tester).pixels + 300);
    await tester.pump();
  }
  final scale = _host(tester).localToGlobal(const Offset(0, 100)).dy - _host(tester).localToGlobal(Offset.zero).dy;
  _scroll(tester)
      .jumpTo(_scroll(tester).pixels + (y - tester.getRect(_inChat(_question(turn)).first).top) * 100 / scale);
  await tester.pump();
}

void main() {
  testWidgets('在底部時那一句停在頁頂 12，只有一行；它的樣子跟清單裡的泡泡一樣', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(wrap(deskView(_Feed(1, 5)), Brightness.light));
    await _settle(tester);
    expect(_pinned(tester), _question(5));
    final bubble = find.descendant(of: _pin, matching: find.byType(Container)).first;
    expect(tester.getRect(bubble).top, closeTo(46 + 12, 0.1));
    final pinned = tester.getRect(find.descendant(of: _pin, matching: find.byType(Text)).last);
    await _bring(tester, 5, 300);
    final real = tester.getRect(_inChat(_question(5)));
    expect(
      [pinned.left, pinned.width, pinned.height],
      [closeTo(real.left, 0.1), closeTo(real.width, 0.1), closeTo(real.height, 0.1)],
    );
    await tester.pumpWidget(const SizedBox());
  });

  for (final touch in [false, true]) {
    testWidgets('一格一格往回捲：停著的那一句被推走時逐格連續，位置跟內容在同一格（${touch ? '手機' : '電腦'}）', (tester) async {
      touch ? await phone(tester) : await _desktop(tester);
      final feed = _Feed(1, 4);
      await tester.pumpWidget(wrap(touch ? railView(feed) : deskView(feed), Brightness.light));
      await _settle(tester);
      final unit = touch ? 1.0 : desktopPx;
      final stick = (touch ? 8 : 12) * unit;
      await _bring(tester, 4, touch ? 0 : 46);
      final host = _host(tester);
      final height = host.getMaxIntrinsicHeight(100);
      expect(height, 0);
      final seen = <int>{};
      ({int turn, double top, double cover, double hide})? last;
      double? lastNext;
      // 往下捲回去看不到推走；往上捲：第四句從頁頂下來，第三句從上面跟著下來。
      for (var i = 0; i < 160; i++) {
        _scroll(tester).jumpTo(_scroll(tester).pixels + 1);
        await tester.pump();
        final spot = host.spot;
        final next = host.globalToLocal(tester.getRect(_inChat(_question(4))).topLeft).dy;
        if (spot != null) {
          seen.add(spot.turn);
          expect(spot.top, lessThanOrEqualTo(stick + 0.001));
          if (last != null && last.turn == spot.turn) {
            expect((spot.top - last.top).abs(), lessThanOrEqualTo(1.001), reason: '第 $i 格跳了');
          }
          // 推走時跟下一句的距離固定（同一格算的，不會忽大忽小）。
          if (last != null && last.turn == spot.turn && spot.turn == 2 && spot.top < stick - 1.01) {
            expect(next - spot.top, closeTo(lastNext! - last.top, 0.001));
          }
        }
        last = spot;
        lastNext = next;
      }
      expect(seen, containsAll([2, 3]));
      expect(_pinned(tester), _question(3));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('提問離得很遠、沒有建出來時照樣停對；一路捲到最上面每一格都對', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(wrap(deskView(_Feed(1, 12, paragraphs: 40)), Brightness.light));
    await _settle(tester);
    expect(_inChat(_question(12)), findsNothing);
    expect(_pinned(tester), _question(12));
    var reading = 12;
    while (_scroll(tester).pixels < _scroll(tester).maxScrollExtent - 1) {
      _scroll(tester).jumpTo((_scroll(tester).pixels + 137).clamp(0, _scroll(tester).maxScrollExtent));
      await tester.pump();
      // 停著的那一句要是畫面最上面那段回覆的提問。
      final pin = _pinned(tester);
      if (pin == null) continue;
      final turn = int.parse(RegExp(r'\d+').firstMatch(pin)!.group(0)!);
      expect(turn, anyOf(reading, reading - 1));
      reading = turn;
    }
    expect(reading, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('點停著的那一句回到這一輪的開頭；在它上面滾滾輪照樣捲動', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(wrap(deskView(_Feed(1, 6, paragraphs: 30)), Brightness.light));
    await _settle(tester);
    final at = tester.getCenter(_pin);
    final bubble = tester.getCenter(find.descendant(of: _pin, matching: find.byType(Text)).last);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.hover(bubble));
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -60)));
    await tester.pump();
    expect(_scroll(tester).pixels, closeTo(60 * desktopPx, 0.1));
    await tester.sendEventToBinding(mouse.removePointer());
    // 泡泡旁邊的空白不算按到它。
    await tester.tapAt(Offset(at.dx - 300, at.dy), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(_scroll(tester).pixels, closeTo(60 * desktopPx, 0.1));
    await tester.tapAt(bubble, kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(tester.getRect(_inChat(_question(6))).top, closeTo(46 + 12 + 10, 1));
    expect(_pinned(tester), isNull, reason: '回到開頭後，原本的泡泡在頁頂，不必再停一份');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('讀屏：停著的那一句只念「回到这一轮的开头」，不重複念內容', (tester) async {
    final handle = tester.ensureSemantics();
    await _desktop(tester);
    await tester.pumpWidget(wrap(deskView(_Feed(1, 3)), Brightness.light));
    await _settle(tester);
    expect(find.bySemanticsLabel('回到这一轮的开头'), findsOneWidget);
    final node = tester.getSemantics(find.bySemanticsLabel('回到这一轮的开头'));
    final labels = <String>[];
    bool visit(SemanticsNode node) {
      labels.add(node.label);
      node.visitChildren(visit);
      return true;
    }

    visit(node);
    expect(labels, ['回到这一轮的开头']);
    handle.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('讀進來的從一輪的中間開始：停的是大綱裡的那一句，點了往前讀到它', (tester) async {
    await _desktop(tester);
    final feed = _Feed(5, 6, unread: 4);
    // 第五輪的提問還沒讀進來：只有回覆。
    feed.list.removeAt(0);
    feed.unread = 5;
    await tester.pumpWidget(wrap(deskView(feed), Brightness.light));
    await _settle(tester);
    expect(_pinned(tester), _question(6));
    await _bring(tester, 6, 400);
    await tester.pump();
    expect(_pinned(tester), '更早的第 5 句');
    // 讀進來了：換成真的那一句，還是停在同一輪。
    final before = tester.getRect(_inChat(_question(6))).top;
    feed.change(() {
      feed.list.insertAll(0, [...feed.round(3), ...feed.round(4), feed.round(5).first]);
      feed.unread = 2;
    });
    await tester.pump();
    expect(_pinned(tester), _question(5));
    await _settle(tester);
    expect(tester.getRect(_inChat(_question(6))).top, closeTo(before, 0.5));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('串流變長、送出新的一句、換會話、改視窗大小：停的一直是畫面上那一輪', (tester) async {
    await _desktop(tester);
    final feed = _Feed(1, 3, paragraphs: 2);
    await tester.pumpWidget(wrap(deskView(feed), Brightness.light));
    await _settle(tester);
    for (var i = 0; i < 30; i++) {
      feed.change(() {
        feed.list.last = AssistantEvent(uuid: 'a3', at: 180500, text: '越来越长的回复。\n\n' * (i + 3));
      });
      await tester.pump(const Duration(milliseconds: 16));
      final pin = _pinned(tester);
      final real = _inChat(_question(3)).evaluate().isEmpty ? null : tester.getRect(_inChat(_question(3)));
      // 還看得到原本那一句時不停兩份；捲過了才停。
      if (pin == _question(3) && real != null) expect(real.top, lessThanOrEqualTo(46 + 12 + 10 + 0.5));
    }
    expect(_pinned(tester), _question(3));
    feed.change(() => feed.list.addAll([UserEvent(uuid: 'u4', at: 240000, text: _question(4))]));
    await tester.pump();
    await _settle(tester);
    expect(_pinned(tester), _question(3));
    // 換會話。
    await tester.pumpWidget(wrap(deskView(_Feed(8, 9)), Brightness.light));
    await tester.pump();
    expect(_pinned(tester), _question(9));
    // 改視窗大小。
    tester.view.physicalSize = const Size(1100, 500);
    await tester.pump();
    expect(_pinned(tester), _question(9));
    await _settle(tester);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('一輪有好幾段收起的過程時，停的還是那一輪的提問；點了回到它的開頭', (tester) async {
    await _desktop(tester);
    final feed = _Feed(1, 3);
    AssistantEvent say(String id, int at, String text) => AssistantEvent(uuid: id, at: at, text: text);
    final work = [
      UserEvent(uuid: 'u4', at: 240000, text: _question(4)),
      for (var part = 0; part < 3; part++) ...[
        for (var step = 0; step < 2; step++) ...[
          ToolEvent(
            uuid: 't$part$step',
            at: 241000 + part * 1000 + step,
            id: 't$part$step',
            name: 'Bash',
            summary: 'npm test',
          ),
          ResultEvent(uuid: 'r$part$step', at: 241000 + part * 1000 + step, id: 't$part$step', ok: true, text: 'ok'),
        ],
        // 中途插入的話把過程分成前後兩段。
        if (part < 2) QueuedEvent(uuid: 's$part', at: 241900 + part * 1000, text: '中途补充第 $part 句'),
      ],
      say('a4', 250000, [for (var p = 0; p < 30; p++) '第 4 轮第 $p 段。${'这里写原因与数字。' * 4}'].join('\n\n')),
      TurnEvent(at: 251000, ms: 11000),
    ];
    feed.change(() => feed.list.addAll(work));
    await tester.pumpWidget(wrap(deskView(feed), Brightness.light));
    await _settle(tester);
    expect(_pinned(tester), _question(4));
    await tester.tap(find.descendant(of: _pin, matching: find.byType(Text)).last);
    await _settle(tester);
    expect(tester.getRect(_inChat(_question(4))).top, closeTo(46 + 12 + 10, 1.5));
    // 過程收成三段；中途插入的話不算一輪，縮影的輪次也不多算。
    expect(find.bySemanticsLabel(RegExp('运行 2')), findsNWidgets(3));
    final map = tester.widget<MinimapRegion>(find.byType(MinimapRegion)).scene;
    expect([for (var turn = 0; turn < 4; turn++) map.turnY(turn)], everyElement(isNotNull));
    expect(map.turnAt(map.top + map.height), 3);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('手機：停在頁頂 8；搜尋鈕讓到它下面不重疊，左上角無輪次膠囊，無搜尋鈕時不留多餘頂距；鍵盤升起時停的還是同一句', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(railView(_Feed(1, 4)), Brightness.light));
    await _settle(tester);
    expect(_pinned(tester), _question(4));
    final bubble = tester.getRect(find.descendant(of: _pin, matching: find.byType(Container)).first);
    expect(bubble.top, closeTo(8, 0.1));
    final search = tester.getRect(find.bySemanticsLabel('搜索对话'));
    expect(search.top, greaterThanOrEqualTo(bubble.bottom + 7));
    final outline = tester.getRect(find.bySemanticsLabel(RegExp('^轮次大纲')));
    expect(outline.left, greaterThan(300), reason: '左上角不再有任何輪次標示');
    expect(find.bySemanticsLabel(RegExp('^轮次大纲')).hitTestable(), findsNothing, reason: '停下時輪次標示已隱藏不攔截點擊');
    // 停著的那一句整塊都按得到，至少 38 高（加上上方 8 的留白）。
    tester.view.physicalSize = Size(tester.view.physicalSize.width, tester.view.physicalSize.height * 0.55);
    await tester.pump();
    expect(_pinned(tester), _question(4));
    await _settle(tester);
    expect(_pinned(tester), _question(4));
    await tester.pumpWidget(const SizedBox());

    // 沒有搜尋按鈕時頂端只留 14 內距，不為已移走的左上角輪次膠囊留 46 空白。
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        UiScale(
          touch: true,
          child: Conversation(feed: _Feed(1, 4), agent: 'claude', live: false, search: false, onMissing: (_) {}),
        ),
        Brightness.light,
      ),
    );
    await _settle(tester);
    _scroll(tester).jumpTo(_scroll(tester).maxScrollExtent);
    await _settle(tester);
    _scroll(tester).jumpTo(_scroll(tester).maxScrollExtent);
    await _settle(tester);
    expect(tester.getRect(_inChat(_question(1))).top, closeTo(14 + 10, 2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('手機：有一句停著時，搜尋鈕停下 2.5 秒後讓開，捲動停下再出現；電腦一直在', (tester) async {
    bool hidden() => tester.widget<ChatSearchButton>(find.byType(ChatSearchButton)).hidden;
    await phone(tester);
    await tester.pumpWidget(wrap(railView(_Feed(1, 4)), Brightness.light));
    await _settle(tester);
    expect(hidden(), isFalse);
    await tester.pump(const Duration(milliseconds: 2500));
    await tester.pump();
    expect(hidden(), isTrue);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 120));
    await _settle(tester);
    expect(_pinned(tester), isNotNull);
    expect(hidden(), isFalse);
    await tester.pumpWidget(const SizedBox());

    await _desktop(tester);
    await tester.pumpWidget(wrap(deskView(_Feed(1, 5)), Brightness.light));
    await _settle(tester);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    expect(hidden(), isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('手機：在停著的那一句上往下滑照樣捲動對話', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(railView(_Feed(1, 4)), Brightness.light));
    await _settle(tester);
    await tester.dragFrom(
      tester.getCenter(find.descendant(of: _pin, matching: find.byType(Text)).last),
      const Offset(0, 160),
    );
    await _settle(tester);
    expect(_scroll(tester).pixels, greaterThan(100));
    await tester.pumpWidget(const SizedBox());
  });

  group('縮影', () {
    MinimapScene scene(WidgetTester tester) => tester.widget<MinimapRegion>(find.byType(MinimapRegion)).scene;
    Offset place(WidgetTester tester, double share) {
      final box = tester.renderObject<RenderBox>(find.byType(MinimapRegion));
      final map = scene(tester);
      return box.localToGlobal(Offset(box.size.width - 14, map.top + map.height * share));
    }

    testWidgets('電腦按住拖動：對話跟著翻到那裡；拖動中讀進更早的內容，手指底下的位置不變', (tester) async {
      await _desktop(tester);
      final feed = _Feed(41, 80, unread: 40);
      await tester.pumpWidget(wrap(deskView(feed), Brightness.light));
      await _settle(tester);
      final mouse = await tester.startGesture(place(tester, 0.99), kind: PointerDeviceKind.mouse);
      await tester.pump();
      for (var share = 0.98; share > 0.7; share -= 0.02) {
        await mouse.moveTo(place(tester, share));
        await tester.pump();
      }
      expect(tester.takeException(), isNull);
      final turn = int.parse(RegExp(r'\d+').firstMatch(_pinned(tester)!)!.group(0)!);
      expect(turn, inInclusiveRange(52, 62));
      final text = _pinned(tester);
      // 拖動中讀進更早的 20 輪。
      feed.change(() {
        feed.list.insertAll(0, [for (var i = 21; i <= 40; i++) ...feed.round(i)]);
        feed.unread = 20;
      });
      await tester.pump();
      expect(_pinned(tester), text);
      await mouse.moveBy(const Offset(0, 0.4));
      await tester.pump();
      expect(_pinned(tester), text);
      // 拖到最上面：停在讀進來的最前面，放開才往前讀到那一輪。
      await mouse.moveTo(place(tester, 0.02));
      await tester.pump();
      await tester.pump();
      expect(feed.asked, isEmpty);
      await mouse.up();
      await tester.pump();
      expect(feed.asked, isNotEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('跳到很遠的一輪停得準，之後捲回最新也剛好在底部', (tester) async {
      await _desktop(tester);
      await tester.pumpWidget(wrap(deskView(_Feed(1, 120)), Brightness.light));
      await _settle(tester);
      final region = tester.renderObject<RenderBox>(find.byType(MinimapRegion));
      for (final wanted in [3, 77, 40]) {
        // 一百多輪時你的話抽著畫：點離它最近的那一道線。
        final map = scene(tester);
        final mark = map.marks.where((mark) => mark.kind == MiniKind.ask).reduce((a, b) {
          double away(MiniMark mark) => (mark.y + map.top - map.turnY(wanted - 1)!).abs();
          return away(a) <= away(b) ? a : b;
        });
        final turn = map.turnAt(mark.y + map.top)! + 1;
        expect(turn, closeTo(wanted, 2));
        await tester.tapAt(
          region.localToGlobal(Offset(region.size.width - 14, mark.y + map.top)),
          kind: PointerDeviceKind.mouse,
        );
        await _settle(tester);
        expect(tester.getRect(_inChat(_question(turn))).top, closeTo(46 + 12 + 10, 1.5));
      }
      await tester.tap(find.bySemanticsLabel('回到最新'));
      await _settle(tester);
      expect(_scroll(tester).pixels, 0);
      expect(_pinned(tester), _question(120));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('手機：捲動時出現、停下後淡出；直接滑過去照樣是捲動，按住才拖動縮影', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(railView(_Feed(1, 40)), Brightness.light));
      await _settle(tester);
      double opacity() => tester
          .widget<AnimatedOpacity>(
            find.descendant(of: find.byType(TouchMinimap), matching: find.byType(AnimatedOpacity)),
          )
          .opacity;
      expect(opacity(), 0);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
      await tester.pump(const Duration(milliseconds: 50));
      expect(opacity(), 1);
      // 從縮影上直接往下滑：捲動對話。
      final before = _scroll(tester).pixels;
      await tester.dragFrom(place(tester, 0.5) + const Offset(8, 0), const Offset(0, 100));
      await tester.pump(const Duration(milliseconds: 50));
      expect(_scroll(tester).pixels - before, inInclusiveRange(60, 400));
      // 按住再往上拖：翻到很前面。
      final finger = await tester.startGesture(place(tester, 0.9) + const Offset(8, 0));
      await tester.pump(const Duration(milliseconds: 260));
      expect(find.byType(MinimapTip), findsOneWidget);
      await finger.moveTo(place(tester, 0.3) + const Offset(8, 0));
      await tester.pump();
      await tester.pump();
      final turn = int.parse(RegExp(r'\d+').firstMatch(_pinned(tester)!)!.group(0)!);
      expect(turn, inInclusiveRange(9, 16));
      await finger.up();
      await tester.pump();
      expect(find.byType(MinimapTip), findsNothing);
      await tester.pump(const Duration(milliseconds: 1800));
      await _settle(tester);
      expect(opacity(), 0);
      await tester.pumpWidget(const SizedBox());
    });

    /// 畫面上選到的文字（單點不算）。
    List<TextSelection> selected() => [
      for (final element in find.byType(RichText).evaluate())
        if (element.renderObject case final RenderParagraph paragraph)
          for (final range in paragraph.selections)
            if (!range.isCollapsed) range,
    ];

    // 手指停一會兒再滑動是捲動，不是選字：錨點要跟著內容走。
    testWidgets('手指按住片刻再滑動對話不會選到文字（電腦系統的觸控螢幕）', variant: const TargetPlatformVariant({TargetPlatform.linux}), (
      tester,
    ) async {
      await phone(tester);
      await tester.pumpWidget(wrap(railView(_Feed(1, 40)), Brightness.light));
      await _settle(tester);
      final list = tester.getRect(find.byType(CustomScrollView));
      for (final from in const [0.2, 0.35, 0.5]) {
        final before = _scroll(tester).pixels;
        final finger = await tester.startGesture(Offset(list.center.dx, list.top + list.height * from));
        await tester.pump(const Duration(milliseconds: 160));
        for (var i = 0; i < 10; i++) {
          await finger.moveBy(const Offset(0, 24));
          await tester.pump(const Duration(milliseconds: 16));
          expect(selected(), isEmpty, reason: '從 $from 開始，第 $i 格');
        }
        await finger.up();
        await tester.pump(const Duration(milliseconds: 300));
        expect((_scroll(tester).pixels - before).abs(), greaterThan(150));
        expect(selected(), isEmpty, reason: '從 $from 開始，放開後');
      }
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox());
    });

    // 電腦系統的觸控螢幕按下約 100ms 就留一個單點錨點，內容翻走時會被拉成一大段選取。
    testWidgets('按住拖動縮影不會選到對話的文字（電腦系統的觸控螢幕）', variant: const TargetPlatformVariant({TargetPlatform.linux}), (
      tester,
    ) async {
      await phone(tester);
      await tester.pumpWidget(wrap(railView(_Feed(1, 40)), Brightness.light));
      await _settle(tester);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      // 幾個起點：有的落在文字那一行，有的落在段落之間的空白。
      for (final from in const [0.7, 0.66, 0.62, 0.58, 0.54]) {
        final finger = await tester.startGesture(place(tester, from) + const Offset(8, 0));
        await tester.pump(const Duration(milliseconds: 120));
        await tester.pump(const Duration(milliseconds: 140));
        expect(find.byType(MinimapTip), findsOneWidget);
        for (var share = from - 0.02; share > from - 0.3; share -= 0.02) {
          await finger.moveTo(place(tester, share) + const Offset(8, 0));
          await tester.pump(const Duration(milliseconds: 24));
        }
        expect(selected(), isEmpty, reason: '從 $from 開始');
        await finger.up();
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('手機的線都在對話欄右邊的留白裡，不蓋住文字', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(railView(_Feed(1, 10)), Brightness.light));
      await _settle(tester);
      // 線離右緣 2、最長 8：泡泡與代碼那一塊的外緣離右緣 10。
      final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
      expect(tester.getRect(find.descendant(of: _pin, matching: find.byType(Container)).first).right, width - 10);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
