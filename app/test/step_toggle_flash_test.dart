// 對話清單展開與收起步驟／過程／長文字時的逐格防閃動測試：
// 點擊後畫出的第一格（pump(Duration.zero)），被點擊的標題即須位於最終位置，後續各格不再跳動。
import 'package:flutter/rendering.dart' show SemanticsNode;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart' show Conversation;
import 'package:tap_code/ui/jump_button.dart' show JumpButton;

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed, traceButton, view;
import 'login_test.dart' show wrap;

class _BouncingBehavior extends ScrollBehavior {
  const _BouncingBehavior();

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics());
}

class _MutableFeed extends Fixed {
  _MutableFeed(super.initial) : _list = [...initial];

  final List<TranscriptEvent> _list;

  @override
  EventLog get events => EventLog.of(_list);

  @override
  Timeline get timeline => buildTimeline(_list);

  void append(TranscriptEvent event) {
    _list.add(event);
    notifyListeners();
  }
}

List<TranscriptEvent> _round(int round, {int steps = 8, bool live = false}) => [
  UserEvent(uuid: 'u$round', at: round * 10000, text: '问题 $round'),
  for (var step = 0; step < steps; step++) ...[
    ToolEvent(
      uuid: 't$round-$step',
      at: round * 10000 + 20 * step,
      id: 'r$round-$step',
      name: 'Read',
      summary: 'file-$round-$step.txt',
    ),
    ResultEvent(
      uuid: 'r$round-$step',
      at: round * 10000 + 20 * step + 1,
      id: 'r$round-$step',
      ok: true,
      text: List.filled(6, '步骤 $step 输出内容').join('\n'),
    ),
  ],
  if (!live) ...[
    AssistantEvent(uuid: 'a$round', at: round * 10000 + 5000, text: List.filled(5, '回复 $round').join('\n\n')),
    TurnEvent(at: round * 10000 + 5100, ms: round * 1000),
  ],
];

/// 點擊 [target] 並逐格（第 1 格 `Duration.zero`，後續 5 格各 16ms）記錄它的 `top`，驗證第一格即到位且不跳動。
/// `_Steps` 展開／收起時會在標題外增減 `_Shown` 包裝致 Element 重建，故以 [target]（必要時用首個可點擊項）重新定位。
Future<List<double>> _tapAndMeasureFrames(
  WidgetTester tester,
  Finder target, {
  double? expectedTop,
  VoidCallback? afterTapBeforePump,
  void Function(int frame)? onFrame,
}) async {
  Finder active() {
    final hit = target.hitTestable();
    return hit.evaluate().isNotEmpty ? hit.first : target.first;
  }

  final beforeTarget = active();
  final before = tester.getRect(beforeTarget).top;
  await tester.tap(beforeTarget);
  afterTapBeforePump?.call();
  final tops = <double>[];
  for (var i = 1; i <= 6; i++) {
    await tester.pump(i == 1 ? Duration.zero : const Duration(milliseconds: 16));
    expect(target.evaluate(), isNotEmpty, reason: '第 $i 格目標不應離開畫面');
    tops.add(tester.getRect(active()).top);
    onFrame?.call(i);
  }
  final want = expectedTop ?? before;
  expect(tops.first, closeTo(want, 0.5), reason: '點擊後第 1 格即須到位（前=$before，目標=$want，逐格=$tops）');
  for (var i = 1; i < tops.length; i++) {
    expect(tops[i], closeTo(tops.first, 0.5), reason: '第 ${i + 1} 格不應相對於第 1 格再跳動（逐格=$tops）');
  }
  return tops;
}

bool _jumpShown(WidgetTester tester) {
  final found = find.byType(JumpButton);
  if (found.evaluate().isEmpty) return false;
  return tester.widget<JumpButton>(found).shown;
}

/// 逐格的顯示狀態裡有沒有「閃現」：變過兩次以上（沒有 → 有 → 沒有，或有 → 沒有 → 有）。
bool _flashed(List<bool> shown) {
  var changes = 0;
  for (var i = 0; i + 1 < shown.length; i++) {
    if (shown[i] != shown[i + 1]) changes++;
  }
  return changes > 1;
}

void main() {
  for (final scrolled in [false, true]) {
    testWidgets('1. 展開與收起過程與步驟群組（${scrolled ? '往上翻閱' : '停在底部'}）：第 1 格即到位不閃動', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(view(Fixed([for (var i = 1; i <= 4; i++) ..._round(i)])), Brightness.light));
      await tester.pumpAndSettle();

      final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
      if (scrolled) {
        scroll.jumpTo(300);
        await tester.pumpAndSettle();
      }

      final fold = traceButton();
      await _tapAndMeasureFrames(tester, fold);

      // 展開與收起單一步驟同樣第 1 格到位。
      final oneStep = find.textContaining('file-').hitTestable().first;
      await _tapAndMeasureFrames(tester, oneStep);
      await _tapAndMeasureFrames(tester, oneStep);

      await _tapAndMeasureFrames(tester, fold);
    });
  }

  testWidgets('2. 60 個步驟的群組（內容比畫面高）：展開與收起第 1 格皆不閃動', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(view(Fixed([..._round(1, steps: 60), ..._round(2, steps: 4)])), Brightness.light));
    await tester.pumpAndSettle();

    // 先展開第 1 輪的過程（先捲到看得見第 1 輪）。
    final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();

    final fold1 = traceButton('1s');
    await _tapAndMeasureFrames(tester, fold1);
    expect(find.textContaining('file-1-'), findsWidgets);

    // 收起 60 個步驟（停在原標題附近收起）：第 1 格即到位。
    await _tapAndMeasureFrames(tester, fold1);
    expect(find.textContaining('file-1-'), findsNothing);
  });

  testWidgets('3. 收起後內容比畫面短且使用 BouncingScrollPhysics：無回彈動畫、第 1 格即穩定', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        ScrollConfiguration(
          behavior: const _BouncingBehavior(),
          child: view(Fixed(_round(1, steps: 60, live: true)), live: true),
        ),
        Brightness.light,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // 進行中自動展開為最近 5 列加「前面 55 步」：點「前面 55 步」展開全部時標題第 1 格即固定不閃動。
    expect(find.text('前面 55 步'), findsOneWidget);
    final headTopBeforeAll = tester.getRect(traceButton()).top;
    await tester.tap(find.text('前面 55 步'));
    for (var i = 1; i <= 6; i++) {
      await tester.pump(i == 1 ? Duration.zero : const Duration(milliseconds: 16));
      expect(tester.getRect(traceButton()).top, closeTo(headTopBeforeAll, 0.5), reason: '展開前面步驟第 $i 格標題不可跳動');
    }
    await tester.pump(const Duration(milliseconds: 200));

    final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
    expect(scroll.position.maxScrollExtent, greaterThan(400));
    // 捲到真實頂端使步驟那一行在畫面上可見（回彈物理下估高可能偏大，跳到頂端後待穩定再校正一次）。
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump(const Duration(milliseconds: 250));
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    final pixelsBefore = scroll.position.pixels;
    expect(pixelsBefore, greaterThan(300));

    final steps60 = traceButton();
    expect(steps60.hitTestable(), findsOneWidget);
    await tester.tap(steps60);

    // 第 1 格立即落回 0 且沒有回彈動畫；連續 10 格標題與捲動位置皆不動。
    final framePixels = <double>[];
    final frameTops = <double>[];
    for (var i = 1; i <= 10; i++) {
      await tester.pump(i == 1 ? Duration.zero : const Duration(milliseconds: 16));
      framePixels.add(scroll.position.pixels);
      frameTops.add(tester.getRect(steps60).top);
      expect(scroll.position.isScrollingNotifier.value, isFalse, reason: '第 $i 格不應觸發回彈捲動動畫');
    }
    expect(framePixels.first, closeTo(0.0, 0.5), reason: '第 1 格 pixels 須直接到位 0（實得 $framePixels）');
    for (var i = 1; i < framePixels.length; i++) {
      expect(framePixels[i], closeTo(0.0, 0.5), reason: '第 ${i + 1} 格不應出現回彈偏移（$framePixels）');
      expect(frameTops[i], closeTo(frameTops.first, 0.5), reason: '第 ${i + 1} 格標題位置不應再動（$frameTops）');
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('4. 標題原本在頂端安全距以上：點擊展開後第 1 格即落在 minTop（只照右上搜尋圓鈕決定）', (tester) async {
    await phone(tester);
    // 左上角已無輪次標示；search 為 true 時 minTop 照右上搜尋圓鈕讓開 46px。
    await tester.pumpWidget(
      wrap(
        Conversation(
          feed: Fixed([for (var i = 1; i <= 4; i++) ..._round(i)]),
          agent: 'claude',
          live: false,
          onMissing: (_) {},
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    final listRect = tester.getRect(find.byType(CustomScrollView));
    final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
    // 先捲到看得見第 2 輪，再微調捲動位置把第 2 輪步驟那一行停在清單頂端往下約 14px（低於 minTop=46px）。
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    final fold = traceButton('2s');
    expect(fold, findsOneWidget);
    final initialTop = tester.getRect(fold).top - listRect.top;
    scroll.jumpTo((scroll.position.pixels + 14 - initialTop).clamp(0.0, scroll.position.maxScrollExtent));
    await tester.pumpAndSettle();

    final foldRect = tester.getRect(fold);
    final beforeInList = foldRect.top - listRect.top;
    expect(beforeInList, lessThan(40), reason: '點擊前標題應位於 minTop(46) 之上');
    expect(beforeInList, greaterThanOrEqualTo(0));

    await tester.tap(fold);
    final tops = <double>[];
    for (var i = 1; i <= 6; i++) {
      await tester.pump(i == 1 ? Duration.zero : const Duration(milliseconds: 16));
      tops.add(tester.getRect(fold).top);
    }
    expect(tops.first, closeTo(listRect.top + 46, 0.5), reason: '第 1 格即須移至 minTop(46)，逐格=$tops');
    for (var i = 1; i < tops.length; i++) {
      expect(tops[i], closeTo(tops.first, 0.5), reason: '後續格不應再跳動：$tops');
    }
  });

  testWidgets('5. 同一格內剛好有新串流內容進來：展開步驟後標題仍於第 1 格留在原處', (tester) async {
    await phone(tester);
    final feed = _MutableFeed([
      ..._round(1, steps: 8),
      UserEvent(uuid: 'u2', at: 20000, text: '继续分析'),
      AssistantEvent(uuid: 'a2', at: 20100, text: '正在输出第一段。'),
    ]);
    await tester.pumpWidget(wrap(view(feed, live: true), Brightness.light));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final fold = traceButton('1s');
    expect(fold.hitTestable(), findsOneWidget);
    await _tapAndMeasureFrames(
      tester,
      fold,
      afterTapBeforePump: () {
        // 模擬同一格內剛好有串流新回覆進來（高度大幅增加）。
        feed.append(AssistantEvent(uuid: 'a2', at: 20200, text: List.filled(8, '同一格串流新增的一整段文字內容。').join('\n\n')));
      },
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('6. 展開與收起時「回到最新」與「收起步骤」不會出現一格又消失；點「收起步骤」第 1 格到位', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(view(Fixed([for (var i = 1; i <= 4; i++) ..._round(i)])), Brightness.light));
    await tester.pumpAndSettle();

    final fold = traceButton('4s');
    // 從點之前的狀態開始記：本來就顯示的收起時消失是應該的，本來沒有的不應閃現。
    final jumpTransitions = <bool>[_jumpShown(tester)];
    final collapseSeen = <bool>[];
    await _tapAndMeasureFrames(
      tester,
      fold,
      onFrame: (_) {
        jumpTransitions.add(_jumpShown(tester));
        collapseSeen.add(find.text('收起步骤').evaluate().isNotEmpty || find.text('收起过程').evaluate().isNotEmpty);
      },
    );
    expect(_flashed(jumpTransitions), isFalse, reason: '回到最新不應閃現一格後消失：$jumpTransitions');
    expect(collapseSeen, everyElement(isFalse), reason: '展開後標題仍在畫面內，不應閃現收起列：$collapseSeen');

    // 收起過程同樣不應閃現「回到最新」或「收起过程」。
    await tester.pump(const Duration(milliseconds: 300));
    jumpTransitions
      ..clear()
      ..add(_jumpShown(tester));
    collapseSeen.clear();
    await _tapAndMeasureFrames(
      tester,
      fold,
      onFrame: (_) {
        jumpTransitions.add(_jumpShown(tester));
        collapseSeen.add(find.text('收起步骤').evaluate().isNotEmpty || find.text('收起过程').evaluate().isNotEmpty);
      },
    );
    expect(_flashed(jumpTransitions), isFalse, reason: '收起時回到最新不應閃現一格後消失：$jumpTransitions');
    expect(collapseSeen, everyElement(isFalse), reason: '收起時不應閃現收起列：$collapseSeen');

    // 測「收起步骤」：重建全新會話，60 個步驟捲出頂端後點「收起步骤」，第 1 格「收起步骤」消失且步驟那一行已在最終位置不跳動。
    await tester.pumpWidget(
      KeyedSubtree(
        key: UniqueKey(),
        child: wrap(view(Fixed(_round(1, steps: 60, live: true)), live: true), Brightness.light),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('前面 55 步'));
    await tester.pump(const Duration(milliseconds: 300));
    final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    scroll.jumpTo(scroll.position.maxScrollExtent - 170);
    await tester.pump();
    await tester.pump();
    expect(find.text('收起步骤'), findsOneWidget);

    await tester.tap(find.text('收起步骤'));
    final collapseTops = <double>[];
    for (var i = 1; i <= 6; i++) {
      await tester.pump(i == 1 ? Duration.zero : const Duration(milliseconds: 16));
      expect(find.text('收起步骤'), findsNothing, reason: '第 $i 格「收起步骤」不應再出現');
      expect(traceButton().hitTestable(), findsOneWidget, reason: '第 $i 格步驟那一行應立即出現在畫面中');
      collapseTops.add(tester.getRect(traceButton()).top);
    }
    for (var i = 1; i < collapseTops.length; i++) {
      expect(collapseTops[i], closeTo(collapseTops.first, 0.5), reason: '點「收起步骤」後第 1 格即須到位：$collapseTops');
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('7. 超長一輪（160 段文字與步驟交錯，總高超過 20 個畫面）：展開與收起第 1 格即到位並量測排版耗時', (tester) async {
    await phone(tester);
    final longRound = <TranscriptEvent>[
      UserEvent(uuid: 'u-long', at: 1000, text: '执行一轮超长分析'),
      // 每段都不到「有份量的回覆」：整輪收成一段。
      for (var seg = 0; seg < 80; seg++) ...[
        AssistantEvent(
          uuid: 'mid-$seg',
          at: 1100 + seg * 100,
          text: List.filled(4, '第 $seg 段过程说明：检查模块状态、确认边界条件并记录差异。').join('\n\n'),
        ),
        ToolEvent(uuid: 'lt-$seg', at: 1120 + seg * 100, id: 'lr-$seg', name: 'Read', summary: 'long-file-$seg.dart'),
        ResultEvent(uuid: 'lr-$seg', at: 1140 + seg * 100, id: 'lr-$seg', ok: true, text: 'ok'),
      ],
      AssistantEvent(uuid: 'a-long', at: 20000, text: List.filled(5, '超长一轮的最终总结回复。').join('\n\n')),
      TurnEvent(at: 20100, ms: 9000),
      ..._round(2, steps: 4),
    ];

    await tester.pumpWidget(wrap(view(Fixed(longRound)), Brightness.light));
    await tester.pumpAndSettle();

    final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();

    final fold = traceButton('9s');
    expect(fold.hitTestable(), findsOneWidget);

    final beforeExpand = tester.getRect(fold).top;
    await tester.tap(fold);
    final expandWatch = Stopwatch()..start();
    await tester.pump(Duration.zero);
    expandWatch.stop();
    final expandMs = expandWatch.elapsedMilliseconds;

    expect(fold.evaluate(), isNotEmpty, reason: '超長一輪展開後第 1 格標題不得停在半路看不到');
    final expandFrame1 = tester.getRect(fold).top;
    expect(expandFrame1, closeTo(beforeExpand, 0.5), reason: '超長一輪展開第 1 格即須到位（前=$beforeExpand，實得=$expandFrame1）');
    final expandedMax = scroll.position.maxScrollExtent;
    expect(expandedMax, greaterThan(20 * 844), reason: '展開後總高應超過 20 個畫面高');
    for (var i = 2; i <= 6; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.getRect(fold).top, closeTo(expandFrame1, 0.5), reason: '超長一輪展開第 $i 格不應再動');
    }

    final beforeCollapse = tester.getRect(fold).top;
    await tester.tap(fold);
    final collapseWatch = Stopwatch()..start();
    await tester.pump(Duration.zero);
    collapseWatch.stop();
    final collapseMs = collapseWatch.elapsedMilliseconds;

    expect(fold.evaluate(), isNotEmpty);
    final collapseFrame1 = tester.getRect(fold).top;
    // 收起後若 maxScrollExtent 變小可能壓回可捲範圍內，後續各格必與第 1 格一致且標題可見。
    expect(collapseFrame1, greaterThanOrEqualTo(0));
    expect(collapseFrame1, lessThanOrEqualTo(beforeCollapse + 0.5));
    for (var i = 2; i <= 6; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.getRect(fold).top, closeTo(collapseFrame1, 0.5), reason: '超長一輪收起第 $i 格不應再動');
    }

    // ignore: avoid_print
    print(
      'LONG_ROUND_TIMING expand=${expandMs}ms collapse=${collapseMs}ms expandedMax=${expandedMax.toStringAsFixed(0)}',
    );
  });

  testWidgets('8. 開啟語意樹時，展開步驟後語意節點與畫面位置一致，且不造成重排迴圈', (tester) async {
    await phone(tester);
    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(wrap(view(Fixed([for (var i = 1; i <= 4; i++) ..._round(i)])), Brightness.light));
      await tester.pumpAndSettle();

      final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
      expect(scroll.position.pixels, 0);

      // 展開過程的 8 個步驟，使捲動位置經 correctBy 由 0 跳增。
      final steps = traceButton('4s');
      expect(steps.hitTestable(), findsOneWidget);
      final beforeVisualTop = tester.getRect(steps).top;
      await tester.tap(steps);
      await tester.pump(Duration.zero);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));

      expect(scroll.position.pixels, greaterThan(100));
      final visualRect = tester.getRect(steps);
      expect(visualRect.top, closeTo(beforeVisualTop, 0.5));
      final semButton = find
          .descendant(
            of: steps,
            matching: find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.button == true),
          )
          .first;
      final buttonRect = tester.getRect(semButton);

      // 從語意節點沿父鏈累算至畫面座標，並確認捲動語意節點記錄的 scrollPosition 與實際 pixels 一致。
      SemanticsNode? node = tester.getSemantics(semButton);
      var semRect = node.rect;
      double? reportedScroll;
      while (node != null) {
        if (node.transform != null) {
          semRect = MatrixUtils.transformRect(node.transform!, semRect);
        }
        if (node.scrollPosition != null && node.scrollExtentMax != null && node.scrollExtentMax! > 0) {
          reportedScroll ??= node.scrollPosition;
        }
        node = node.parent;
      }
      final dpr = tester.view.devicePixelRatio;
      final logicalSemRect = Rect.fromLTRB(
        semRect.left / dpr,
        semRect.top / dpr,
        semRect.right / dpr,
        semRect.bottom / dpr,
      );
      expect(reportedScroll, isNotNull, reason: '捲動語意節點應有 scrollPosition');
      expect(reportedScroll!, closeTo(scroll.position.pixels, 0.5), reason: '語意樹捲動位置須與實際 pixels 同步');
      expect(
        logicalSemRect.top,
        closeTo(buttonRect.top, 0.5),
        reason: '語意節點頂端應與畫面位置一致（語意=$logicalSemRect，畫面=$buttonRect）',
      );
      // 確認通知不會觸發無窮重排迴圈。
      await tester.pumpAndSettle();
    } finally {
      semantics.dispose();
    }
  });
}
