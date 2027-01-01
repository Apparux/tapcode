// 手機上長按跳轉點選一輪（pages/session/turn_pick.dart，接在 turn_rail.dart 的刻度與 conversation.dart）：按住刻度
// 260 毫秒浮出清單、按住的那一輪對著手指；手指上下滑換游標，停住 550 毫秒浮出詳情；放開跳過去；沒動過、也還沒浮出
// 詳情就放開只是關掉；往左拖遠了是取消；最上面「读取更早的对话」那一列放開讀更早的一批；手指碰到清單上下緣時清單
// 跟著捲。大小照網頁端量到的（measure.mjs 的 pick 情境）。
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/turn_rail.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_pick.dart';
import 'package:tap_code/pages/session/turn_rail.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show phone;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;
import 'turn_rail_test.dart' show RailRounds;

/// 直接掛載 `TurnTicks` 與 `TurnPickLayer` 的測試殼：手機版對話改為縮影左下方輪次標示後，仍獨立驗證長按刻度選輪的幾何與手勢。
class PickRailView extends StatefulWidget {
  const PickRailView({super.key, required this.feed, this.onPicked});

  final TranscriptSource feed;
  final ValueChanged<int>? onPicked;

  @override
  State<PickRailView> createState() => _PickRailViewState();
}

class _PickRailViewState extends State<PickRailView> {
  final _model = RailModel();
  final _pick = TurnPickHandle();
  int? _reading;
  int? _reaching;

  @override
  void initState() {
    super.initState();
    widget.feed.addListener(_sync);
    _sync();
  }

  @override
  void didUpdateWidget(PickRailView old) {
    super.didUpdateWidget(old);
    if (old.feed != widget.feed) {
      old.feed.removeListener(_sync);
      widget.feed.addListener(_sync);
      _reading = null;
      _reaching = null;
      _sync();
    }
  }

  @override
  void dispose() {
    widget.feed.removeListener(_sync);
    _model.dispose();
    _pick.dispose();
    super.dispose();
  }

  void _sync() {
    final feed = widget.feed;
    final items = feed.timeline.items;
    final loaded = railPrompts(items);
    final earlier = feed is TranscriptRounds ? (feed as TranscriptRounds).roundsBefore : null;
    final before = feed.more ? math.max(0, earlier ?? 0) : 0;
    final outline = feed is TranscriptOutline ? (feed as TranscriptOutline).outline : null;
    final rows = withOutline(loaded, outline, before);
    final lead = rows.length - loaded.length;
    if (_reaching != null && _reaching! >= before) {
      _reading = (_reaching! - before).clamp(0, math.max(0, loaded.length - 1));
      widget.onPicked?.call(_reaching!);
      _reaching = null;
    } else if (_reading == null) {
      _reading = loaded.isEmpty ? 0 : loaded.length - 1;
    } else if (loaded.isNotEmpty) {
      _reading = _reading!.clamp(0, loaded.length - 1);
    }
    final hasMoreOutline = feed is TranscriptOutline && (feed as TranscriptOutline).moreOutline != null;
    _model.update(
      prompts: rows,
      lead: lead,
      earlier: earlier,
      more: feed.more,
      older: feed.older,
      outlining: hasMoreOutline && before - lead > 0,
      outlineLoading: feed is TranscriptOutline ? (feed as TranscriptOutline).outlineLoading : false,
      reading: (_reading ?? 0) + lead,
      reaching: _reaching,
    );
  }

  void _onPick(int index) {
    final lead = _model.lead;
    if (index < lead) {
      final round = _model.base + index;
      _reaching = round;
      _sync();
      if (widget.feed is TranscriptRounds) {
        (widget.feed as TranscriptRounds).loadOlderPrompts(_model.before - round);
      }
      return;
    }
    final loadedIndex = index - lead;
    _reading = loadedIndex;
    _sync();
    widget.onPicked?.call(_model.before + loadedIndex);
  }

  void _onOlder() {
    final feed = widget.feed;
    if (feed is TranscriptOutline &&
        (feed as TranscriptOutline).moreOutline != null &&
        _model.before - _model.lead > 0) {
      (feed as TranscriptOutline).moreOutline!(railBatch);
    } else if (feed is TranscriptRounds) {
      (feed as TranscriptRounds).loadOlderPrompts(railBatch);
    }
  }

  @override
  Widget build(BuildContext context) => UiScale(
    touch: true,
    child: ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: LayoutBuilder(
        builder: (context, box) => Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned.fill(
              child: Conversation(
                feed: widget.feed,
                agent: 'claude',
                live: false,
                showTurnOutlinePill: false,
                onMissing: (_) {},
              ),
            ),
            Positioned.fill(
              child: TurnPickLayer(
                handle: _pick,
                model: _model,
                detail: (key) => railDetail(widget.feed.timeline.items, key, live: false),
                onPick: _onPick,
                onOlder: _onOlder,
              ),
            ),
            Positioned(
              right: 0,
              top: 0,
              bottom: 0,
              child: Center(
                child: TurnTicks(model: _model, maxHeight: box.maxHeight * railShare, onOpen: () {}, pick: _pick),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

Finder get _ticks => find.byType(TurnTicks);
Finder get _layer => find.byType(TurnPickLayer);

const _row = 40 * 13 / 14;
const _hintIdle = '上下滑动选择一轮，停住查看详情';

/// 清單框：底下那一行提示往外第二個 Container。
Rect _panel(WidgetTester tester, String hint) =>
    tester.getRect(find.ancestor(of: find.text(hint), matching: find.byType(Container)).at(1));

/// 游標（清單裡唯一一個會滑動的 AnimatedPositioned）。
Rect _cursor(WidgetTester tester) => tester.getRect(
  find
      .descendant(
        of: find.descendant(of: _layer, matching: find.byType(AnimatedPositioned)),
        matching: find.byType(DecoratedBox),
      )
      .first,
);

/// 刻度裡每一條橫線的寬（讀到的 12，其他 7）。
List<double> _widths(WidgetTester tester) => [
  for (final element in find.descendant(of: _ticks, matching: find.byType(AnimatedContainer)).evaluate())
    tester.getSize(find.byWidget(element.widget)).width,
];

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// 按住刻度從上面數第 [tick] 條（0 起），等清單浮出（260 毫秒）與打開的動畫（160 毫秒）。
Future<TestGesture> _hold(WidgetTester tester, int tick) async {
  final rail = tester.getRect(_ticks);
  final gesture = await tester.startGesture(Offset(rail.center.dx, rail.top + 10 + tick * 7 + 3.5));
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump(const Duration(milliseconds: 200));
  return gesture;
}

/// 手指往上（負的）或往下移 [dy]，每一步不超過 8、隔 30 毫秒（跟網頁端量的時候一樣）。
Future<void> _slide(WidgetTester tester, TestGesture gesture, double dy) async {
  final steps = (dy.abs() / 8).ceil();
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(Offset(0, dy / steps));
    await tester.pump(const Duration(milliseconds: 30));
  }
}

/// 記下震動（HapticFeedback 經 SystemChannels.platform 送出）。
List<String> _haptics(WidgetTester tester) {
  final calls = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'HapticFeedback.vibrate') calls.add('${call.arguments}');
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return calls;
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('長按選一輪：清單、游標、詳情與按住的刻度（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(PickRailView(feed: RailRounds(6)), brightness));
      await _settle(tester);
      final gesture = await _hold(tester, 5);
      await _slide(tester, gesture, -2 * _row);
      await tester.pump(const Duration(milliseconds: 600));
      await _settle(tester);
      expect(find.text('松手跳到第 4 轮'), findsOneWidget);
      expect(find.text('第 4 轮 · ${_clock(4000)}'), findsOneWidget);
      await expectLater(find.byType(PickRailView), matchesGoldenFile('goldens/turn_pick_${brightness.name}.png'));
      await gesture.up();
      await _settle(tester);
    });
  }

  testWidgets('大小與位置照網頁端：清單在刻度左邊 34、寬 320，按住的那一輪對著手指；詳情在那一列上面 6', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(PickRailView(feed: RailRounds(2)), Brightness.light));
    await _settle(tester);
    final rail = tester.getRect(_ticks);
    // 網頁端量的時候按在刻度那一排底下往上 12（第二輪），按住 450 毫秒，再往上移 48（每 30 毫秒 8）、等 800 毫秒。
    final finger = Offset(rail.center.dx, rail.bottom - 12);
    final gesture = await tester.startGesture(finger);
    await tester.pump(const Duration(milliseconds: 450));
    // 打開的動畫（160 毫秒）走完再量。
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text(_hintIdle), findsOneWidget);
    // 第二輪那一列的中線（內距 4 加上一列半）對著手指；網頁端從清單框的外緣算、取整數：[48, 286 320×117]。
    final panel = _panel(tester, _hintIdle);
    expect(panel, Rect.fromLTWH(48, (finger.dy - (4 + _row * 1.5)).roundToDouble(), 320, 117));
    // 游標：捲動區（框裡面）往內 4，310×37（網頁端照 offsetTop、offsetHeight 取整數）。
    expect(_cursor(tester), Rect.fromLTWH(53, panel.top + 1 + 4 + 37, 310, 37));
    // 每一列：第幾輪至少 2.4 字寬、靠右（25.6），提問接在 10 後面，讀到的那一列右邊寫「当前」（右邊留 10）。字的行框
    // 在列裡上下置中；Flutter 的行高會取整數（16.02 是 16、19.5 是 20），字的位置差不到半格。
    Rect inPanel(String text) => tester.getRect(find.descendant(of: _layer, matching: find.text(text)));
    final row = panel.top + 1 + 4;
    final n = inPanel('1');
    expect([n.left, n.width, n.center.dy], [59, closeTo(25.63, 0.01), closeTo(row + _row / 2, 0.01)]);
    expect(n.height, closeTo(16.02, 0.5));
    final text = inPanel('第 1 个问题');
    expect([text.left, text.center.dy], [closeTo(94.63, 0.01), closeTo(row + _row / 2, 0.01)]);
    expect(text.height, closeTo(19.5, 0.5));
    expect(inPanel('当前').right, 353);
    // 提示那一行：框裡面最下面，318×32.7。
    final hint = tester.getRect(find.ancestor(of: find.text(_hintIdle), matching: find.byType(Container)).first);
    expect(
      [hint.left, hint.top, hint.width, hint.height],
      [49, closeTo(row - 4 + 4 * 2 + _row * 2, 0.01), 318, closeTo(32.71, 0.01)],
    );

    await _slide(tester, gesture, -48);
    await tester.pump(const Duration(milliseconds: 800));
    await _settle(tester);
    expect(find.text('松手跳到第 1 轮'), findsOneWidget);
    expect(_cursor(tester).top, row);
    // 詳情：離右邊 40、寬 308，底邊在游標那一列上面 6（照網頁端從清單框的外緣算）。
    final card = tester.getRect(
      find.ancestor(of: find.text('第 1 轮 · ${_clock(1000)}'), matching: find.byType(Container)).first,
    );
    expect([card.right, card.width], [362, 308]);
    expect(card.bottom, closeTo(panel.top + 4 - 6, 0.5));
    await gesture.up();
    await _settle(tester);
  });

  testWidgets('放開跳到游標那一輪：清單收起，跳到對應輪次，讀到的那一條換過去', (tester) async {
    await phone(tester);
    final picked = <int>[];
    await tester.pumpWidget(wrap(PickRailView(feed: RailRounds(6), onPicked: picked.add), Brightness.light));
    await _settle(tester);
    final haptics = _haptics(tester);
    final gesture = await _hold(tester, 5);
    // 打開時輕震一下。
    expect(haptics, ['HapticFeedbackType.lightImpact']);
    expect(_widths(tester).last, 12);
    await _slide(tester, gesture, -4 * _row);
    expect(find.text('松手跳到第 2 轮'), findsOneWidget);
    await gesture.up();
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await _settle(tester);
    expect(find.text('松手跳到第 2 轮'), findsNothing);
    expect(picked, [1]);
    expect(_widths(tester)[1], 12);
  });

  testWidgets('沒動過、還沒浮出詳情就放開只是關掉；停住浮出詳情之後放開跳過去', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(PickRailView(feed: RailRounds(6)), Brightness.light));
    await _settle(tester);
    var gesture = await _hold(tester, 0);
    expect(find.text(_hintIdle), findsOneWidget);
    await gesture.up();
    await _settle(tester);
    expect(find.text(_hintIdle), findsNothing);
    expect(_widths(tester).last, 12);
    // 停住 550 毫秒浮出詳情（第幾輪 · 時刻、提問、回答的開頭），提示改成放開會跳過去。
    gesture = await _hold(tester, 0);
    await tester.pump(const Duration(milliseconds: 600));
    await _settle(tester);
    expect(find.text('第 1 轮 · ${_clock(1000)}'), findsOneWidget);
    expect(find.textContaining('第 1 轮的回答很长很长。 第 1 轮的回答'), findsOneWidget);
    expect(find.text('松手跳到第 1 轮'), findsOneWidget);
    await gesture.up();
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await _settle(tester);
    expect(_widths(tester).first, 12);
  });

  testWidgets('往左拖遠了（超過畫面寬的一半）放開是取消；拖回來又能選', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(PickRailView(feed: RailRounds(6)), Brightness.light));
    await _settle(tester);
    final haptics = _haptics(tester);
    var gesture = await _hold(tester, 5);
    await _slide(tester, gesture, -2 * _row);
    await gesture.moveBy(const Offset(-250, 0));
    await tester.pump(const Duration(milliseconds: 30));
    expect(find.text('松手取消'), findsOneWidget);
    // 換成取消時再輕震一下。
    expect(haptics, ['HapticFeedbackType.lightImpact', 'HapticFeedbackType.selectionClick']);
    await gesture.moveBy(const Offset(240, 0));
    await tester.pump(const Duration(milliseconds: 30));
    expect(find.text('松手跳到第 4 轮'), findsOneWidget);
    await gesture.moveBy(const Offset(-240, 0));
    await tester.pump(const Duration(milliseconds: 30));
    await gesture.up();
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('松手取消'), findsNothing);
    expect(_widths(tester).last, 12);
    // 系統打斷（指標被取消）時收起，不跳。
    gesture = await _hold(tester, 0);
    await _slide(tester, gesture, 2 * _row);
    await gesture.cancel();
    await _settle(tester);
    expect(find.textContaining('松手跳到'), findsNothing);
    expect(_widths(tester).last, 12);
  });

  testWidgets('前面還有沒讀進來的：最上面「读取更早的对话」那一列放開讀更早的一批', (tester) async {
    await phone(tester);
    final feed = RailRounds(3, earlier: 5);
    await tester.pumpWidget(wrap(PickRailView(feed: feed), Brightness.light));
    await _settle(tester);
    // 8 條刻度：前面 5 條是虛線（還沒讀進來），按在第 6 條（讀進來的第一輪），往上移一列。
    final gesture = await _hold(tester, 5);
    expect(find.descendant(of: _layer, matching: find.text('读取更早的对话')), findsOneWidget);
    expect(find.descendant(of: _layer, matching: find.text('6')), findsOneWidget);
    await _slide(tester, gesture, -_row);
    expect(find.text('松手读取更早的对话'), findsOneWidget);
    await gesture.up();
    await _settle(tester);
    expect(feed.asked, [20]);
  });

  testWidgets('手指碰到清單上下緣時清單跟著捲，游標跟著換到最前面', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(PickRailView(feed: RailRounds(40)), Brightness.light));
    await _settle(tester);
    final start = tester.getRect(_ticks).top + 10 + 39 * 7 + 3.5;
    final gesture = await _hold(tester, 39);
    expect(find.text(_hintIdle), findsOneWidget);
    final panel = _panel(tester, _hintIdle);
    // 清單比對話區長：上緣貼著對話區往下 8，讀到的最後一輪對著手指。
    expect(panel.top, 8);
    expect(_cursor(tester).center.dy, closeTo(start, _row / 2));
    // 手指移到捲動區的上緣附近，停在那裡：每一幀往上捲，游標跟著換。
    await _slide(tester, gesture, panel.top + 8 - start);
    for (var i = 0; i < 400 && find.text('松手跳到第 1 轮').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('松手跳到第 1 轮'), findsOneWidget);
    await gesture.up();
    await _settle(tester);
  });

  testWidgets('刻度：按住時浮出一條底，游標那一條是強調色、拉長到 1.5 倍；放開後恢復', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(PickRailView(feed: RailRounds(3)), Brightness.light));
    await _settle(tester);
    final colors = TapColors.light;
    final gesture = await _hold(tester, 0);
    await tester.pump(const Duration(milliseconds: 200));
    final lines = find.descendant(of: _ticks, matching: find.byType(AnimatedContainer));
    Color colorOf(int index) =>
        ((tester.widget<AnimatedContainer>(lines.at(index)).decoration! as BoxDecoration).color)!;
    expect(colorOf(0), colors.brandFill);
    expect(colorOf(2), colors.fg.withValues(alpha: 0.78 * 0.6));
    // 往左拉長（從右緣算起）：畫出來的寬是 7 的 1.5 倍，右緣不動。
    final picked = tester.getRect(lines.at(0));
    expect(picked.width, closeTo(7 * 1.5, 0.01));
    expect(picked.right, closeTo(tester.getRect(lines.at(1)).right, 0.01));
    await gesture.up();
    await _settle(tester);
    expect(colorOf(0), colors.fg.withValues(alpha: 0.2));
  });
}

String _clock(int at) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  final time = '${'${date.hour}'.padLeft(2, '0')}:${'${date.minute}'.padLeft(2, '0')}';
  return '${date.month}/${date.day} $time';
}
