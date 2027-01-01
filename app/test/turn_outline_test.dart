// 跳轉點的大綱（pages/session/conversation.dart 接 state/transcript_feed.dart 的 outline）：讀進來的那一段之前，大綱
// 寫得出問了什麼的那幾輪接在清單前面（第幾輪照整段對話，刻度是實線）；點了先往前讀到那一輪（那一列轉圈），讀進來
// 之後跳過去；清單要更早的時候先多列大綱（很快），列完了才往前讀對話。長按選一輪的清單也一樣。
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/turn_rail.dart' show OutlinePrompt;
import 'package:tap_code/pages/session/turn_rail.dart';
import 'package:tap_code/state/transcript_feed.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;
import 'turn_pick_test.dart' show PickRailView;
import 'turn_rail_test.dart' show railView;

/// 整段對話 [total] 輪（每一輪一句提問、一段很長的回覆），讀進來的從第 [from] 輪起（從 1 算）；大綱寫得出讀進來的
/// 那一段之前 [known] 輪。往前讀、多列大綱都記下來，往前讀 100 毫秒後讀進來。
class _Outlined extends ChangeNotifier implements TranscriptSource, TranscriptRounds, TranscriptOutline {
  _Outlined({required this.total, required this.from, required this.known, this.chunk, this.paragraphs = 12});

  final int total;
  int from;
  int known;

  /// 後端一次照位元組讀一段：給了就不管要幾輪，一次往前讀這麼多輪（捲到頂端自動往前讀也是）。
  final int? chunk;

  /// 每一輪的回答有幾段（很長的回答讓清單估的總高不準）。
  final int paragraphs;
  final asked = <int>[];
  final grew = <int>[];
  var _older = false;

  List<TranscriptEvent> get _list => [
    for (var i = from; i <= total; i++) ...[
      UserEvent(uuid: 'u$i', at: i * 1000, text: '第 $i 个问题'),
      AssistantEvent(uuid: 'a$i', at: i * 1000 + 500, text: List.filled(paragraphs, '第 $i 轮的回答很长很长。').join('\n\n')),
    ],
  ];

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => from > 1;
  @override
  bool get older => _older;
  @override
  EventLog get events => EventLog.of(_list);
  @override
  Timeline get timeline => buildTimeline(_list);
  @override
  List<Subagent> get subagents => const [];
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('沒有圖'));
  @override
  Future<void> loadOlder() async {
    if (chunk == null || _older || from <= 1) return;
    await _read(chunk!);
  }

  @override
  int? get roundsBefore => from - 1;
  @override
  Future<void> loadOlderPrompts(int prompts) async {
    asked.add(prompts);
    await _read(chunk ?? prompts);
  }

  Future<void> _read(int rounds) async {
    _older = true;
    notifyListeners();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    from = math.max(1, from - rounds);
    _older = false;
    notifyListeners();
  }

  @override
  List<OutlinePrompt> get outline => [
    for (var i = math.max(1, from - known); i < from; i++) (offset: i * 100, at: i * 1000, text: '第 $i 个问题'),
  ];
  @override
  bool get outlineLoading => false;
  @override
  void Function(int rounds)? get moreOutline => (rounds) {
    grew.add(rounds);
    known += rounds;
    notifyListeners();
  };
}

Finder get _ticks => find.byType(TurnTicks);
Finder get _pill => find.bySemanticsLabel(RegExp('^轮次大纲'));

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

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _revealPill(WidgetTester tester) async {
  await tester.timedDrag(find.byType(CustomScrollView), const Offset(0, 36), const Duration(milliseconds: 180));
  await tester.pump(const Duration(milliseconds: 40));
  await tester.timedDrag(find.byType(CustomScrollView), const Offset(0, -36), const Duration(milliseconds: 180));
  await tester.pump(const Duration(milliseconds: 220));
}

void main() {
  testWidgets('清單前面接上大綱裡的那幾輪：第幾輪照整段對話，最上面可讀取更早的對話', (tester) async {
    await phone(tester);
    // 12 輪：讀進來第 9–12 輪，大綱寫得出第 6–8 輪，第 1–5 輪還列不出來。
    await tester.pumpWidget(wrap(railView(_Outlined(total: 12, from: 9, known: 3)), Brightness.light));
    await _settle(tester);
    expect(find.text('12/12'), findsOneWidget);
    await _revealPill(tester);
    await tester.tap(_pill);
    await _settle(tester);
    expect(find.text('共 12 轮'), findsOneWidget);
    expect(_inSheet(find.text('第 12 轮')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^第 12 轮，第 12 个问题，${RegExp.escape(_clock(12000))}')), findsOneWidget);
    await _showInSheet(tester, _inSheet(find.text('读取更早的对话')));
    expect(_inSheet(find.text('读取更早的对话')), findsOneWidget);
    expect(_inSheet(find.text('第 6 个问题')), findsOneWidget);
    expect(_inSheet(find.text('第 5 个问题')), findsNothing);
    expect(_inSheet(find.text('第 6 轮')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^第 6 轮，第 6 个问题，${RegExp.escape(_clock(6000))}')), findsOneWidget);
  });

  testWidgets('點大綱裡的那一輪：那一列轉圈，往前讀到它讀進來，再收起抽屜、跳過去', (tester) async {
    await phone(tester);
    final feed = _Outlined(total: 12, from: 9, known: 3);
    await tester.pumpWidget(wrap(railView(feed), Brightness.light));
    await _settle(tester);
    await _revealPill(tester);
    await tester.tap(_pill);
    await _settle(tester);
    final seventh = _inSheet(find.text('第 7 个问题'));
    await _showInSheet(tester, seventh);
    await tester.tap(seventh);
    await tester.pump();
    // 讀進來的那一段之前有 8 輪：讀到第 7 輪要往前讀 2 輪。
    expect(feed.asked, [2]);
    expect(find.bySemanticsLabel(RegExp('第 7 个问题.*正在读取这一轮')), findsOneWidget);
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await _settle(tester);
    expect(find.text('轮次大纲'), findsNothing);
    // 泡泡的頂端避讓手機頂部膠囊／搜尋鈕（46 附近，字在泡泡裡往下 10）。
    expect(tester.getRect(find.text('第 7 个问题')).top, closeTo(46 + 10, 3));
  });

  testWidgets('往前讀一次讀進很多輪（後端照位元組讀一段），捲過去的途中又往前讀：仍然跳到點的那一輪', (tester) async {
    await phone(tester);
    // 60 輪：讀進來第 50–60 輪，大綱寫得出第 40–49 輪；往前讀一次多 30 輪，捲到頂端自動往前讀也是。
    final feed = _Outlined(total: 60, from: 50, known: 10, chunk: 30);
    await tester.pumpWidget(wrap(railView(feed), Brightness.light));
    await _settle(tester);
    await _revealPill(tester);
    await tester.tap(_pill);
    await _settle(tester);
    // 抽屜打開時讀到的最後一輪捲在下方：先把第 45 輪捲進來。
    final target = _inSheet(find.text('第 45 个问题'));
    await _showInSheet(tester, target);
    await tester.tap(target);
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(feed.asked, [5]);
    expect(find.text('轮次大纲'), findsNothing);
    expect(tester.getRect(find.text('第 45 个问题')).top, closeTo(46 + 10, 3));
  });

  testWidgets('很長的回答（清單估的總高不準）：跳到很遠的那一輪時跳過頭也找得到', (tester) async {
    await phone(tester);
    // 每一輪的回答兩百段：一輪就有好幾千高。讀進來第 50–60 輪，點大綱裡的第 41 輪，往前讀一次多 30 輪。
    final feed = _Outlined(total: 60, from: 50, known: 10, chunk: 30, paragraphs: 200);
    await tester.pumpWidget(wrap(railView(feed), Brightness.light));
    await _settle(tester);
    await _revealPill(tester);
    await tester.tap(_pill);
    await _settle(tester);
    final target = _inSheet(find.text('第 41 个问题'));
    await _showInSheet(tester, target);
    await tester.tap(target);
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(feed.asked, [9]);
    expect(tester.getRect(find.text('第 41 个问题')).top, closeTo(46 + 10, 3));
  });

  testWidgets('读取更早的对话：先多列大綱（不讀對話），列到最前面就不再有那一列', (tester) async {
    await phone(tester);
    final feed = _Outlined(total: 12, from: 9, known: 3);
    await tester.pumpWidget(wrap(railView(feed), Brightness.light));
    await _settle(tester);
    await _revealPill(tester);
    await tester.tap(_pill);
    await _settle(tester);
    final older = _inSheet(find.text('读取更早的对话'));
    await _showInSheet(tester, older);
    await tester.tap(older);
    await _settle(tester);
    expect(feed.grew, [20]);
    expect(feed.asked, isEmpty);
    expect(_inSheet(find.text('读取更早的对话')), findsNothing);
    final first = _inSheet(find.text('第 1 个问题'));
    await _showInSheet(tester, first);
    expect(first, findsOneWidget);
    expect(_inSheet(find.text('第 1 轮')), findsOneWidget);
  });

  testWidgets('長按選一輪的清單也列出大綱裡的那幾輪：放開在那一列先往前讀到它再跳過去', (tester) async {
    await phone(tester);
    final feed = _Outlined(total: 12, from: 9, known: 3);
    final picked = <int>[];
    await tester.pumpWidget(wrap(PickRailView(feed: feed, onPicked: picked.add), Brightness.light));
    await _settle(tester);
    final rail = tester.getRect(_ticks);
    // 按住最後一條刻度（第 12 輪），往上移 6 列到第 6 輪（大綱的第一列）。
    final gesture = await tester.startGesture(Offset(rail.center.dx, rail.top + 10 + 11 * 7 + 3.5));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 200));
    const row = 40 * 13 / 14;
    for (var i = 0; i < 28; i++) {
      await gesture.moveBy(const Offset(0, -6 * row / 28));
      await tester.pump(const Duration(milliseconds: 30));
    }
    expect(find.text('松手跳到第 6 轮'), findsOneWidget);
    await gesture.up();
    await tester.pump();
    expect(feed.asked, [3]);
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await _settle(tester);
    expect(feed.from, 6);
    expect(picked, [5]);
  });
}

String _clock(int at) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  final time = '${'${date.hour}'.padLeft(2, '0')}:${'${date.minute}'.padLeft(2, '0')}';
  return '${date.month}/${date.day} $time';
}
