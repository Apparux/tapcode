// 一輪工作在對話裡的樣子（pages/session/turn_trace.dart、turn_outcome.dart 與 conversation.dart 裡用到它們的地方）：
// 做完的收成一行、進行中的一行寫目前的動作，讀屏與鍵盤都點得開；展開後的記錄寫每一步的結果與用時；你的話左邊寫時間；
// 處理完批准後的「下一个待处理」。截圖在 conversation_test.dart、turn_footer_test.dart。
import 'dart:ui' show Tristate;

import 'package:clock/clock.dart';
import 'package:flutter/rendering.dart' show BoxHitTestResult;
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_outcome.dart' show TrailingWrap;
import 'package:tap_code/pages/session/turn_trace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/code_tones.dart';
import 'package:tap_code/ui/outset.dart';
import 'package:tap_code/ui/turning_arc.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed, traceButton, traceHead;
import 'login_test.dart' show wrap;

final _today = DateTime(2026, 11, 14, 12);

int _at(int hour, int minute, [int second = 0]) => DateTime(2026, 11, 14, hour, minute, second).millisecondsSinceEpoch;

/// 一輪做完的工作：讀、改（+2 −1）、跑測試（失敗）、再跑一次（通過），用時 41 秒。
List<TranscriptEvent> _round() => [
  UserEvent(uuid: 'u1', at: _at(9, 4, 59), text: '修正侧栏的排序'),
  ToolEvent(uuid: 't1', at: _at(9, 5, 2), id: 'read', name: 'Read', summary: 'lib/sort.dart'),
  ResultEvent(uuid: 'r1', at: _at(9, 5, 2) + 40, id: 'read', ok: true, text: 'int a = 1;'),
  ToolEvent(uuid: 't2', at: _at(9, 5, 4), id: 'edit', name: 'Edit', summary: 'lib/sort.dart'),
  ResultEvent(uuid: 'r2', at: _at(9, 5, 4) + 60, id: 'edit', ok: true, text: 'ok', added: 2, removed: 1),
  ToolEvent(uuid: 't3', at: _at(9, 5, 6), id: 'fail', name: 'Bash', summary: 'npm test'),
  ResultEvent(uuid: 'r3', at: _at(9, 5, 20), id: 'fail', ok: false, text: '1 failed\n11 passed (13.4s)'),
  ToolEvent(uuid: 't4', at: _at(9, 5, 22), id: 'pass', name: 'Bash', summary: 'npm test'),
  ResultEvent(uuid: 'r4', at: _at(9, 5, 34), id: 'pass', ok: true, text: '12 passed (11.8s)'),
  AssistantEvent(uuid: 'a1', at: _at(9, 5, 40), text: '已修正，测试全部通过。', model: 'claude-opus-5-5'),
  TurnEvent(at: _at(9, 5, 41), ms: 41000, cost: 0.21),
];

Widget _chat(
  List<TranscriptEvent> events, {
  bool live = false,
  bool stepsOpen = true,
  ({String title, VoidCallback open})? next,
}) => Builder(
  builder: (context) => ColoredBox(
    color: TapTheme.colorsOf(context).bg,
    child: Conversation(
      feed: Fixed(events),
      agent: 'claude',
      live: live,
      stepsOpen: stepsOpen,
      next: next,
      onMissing: (_) {},
      onResult: (_) {},
      onTurnChanges: (_) {},
      search: false,
    ),
  ),
);

Future<void> _show(WidgetTester tester, Widget child, {bool desk = false}) => withClock(Clock.fixed(_today), () async {
  await tester.pumpWidget(
    wrap(desk ? Builder(builder: (context) => UiScale(touch: false, child: child)) : child, Brightness.light),
  );
  await tester.pump(const Duration(milliseconds: 400));
});

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  group('步驟那一行', () {
    testWidgets('讀屏：讀整句（類別、失敗幾項、用時），點擊的動作展開與收起，展開的狀態跟著變', (tester) async {
      await phone(tester);
      final handle = tester.ensureSemantics();
      await _show(tester, _chat(_round()));
      final line = find.bySemanticsLabel(RegExp('^步骤：读 1、改 1、运行 2，1 项失败，用时 41s'));
      expect(line, findsOneWidget);
      SemanticsNode node() => tester.getSemantics(line);
      expect(node().getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(node().getSemanticsData().flagsCollection.isExpanded, Tristate.isFalse);
      tester.binding.performSemanticsAction(
        SemanticsActionEvent(type: SemanticsAction.tap, nodeId: node().id, viewId: tester.view.viewId),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(TracePanel), findsOneWidget);
      expect(node().getSemanticsData().flagsCollection.isExpanded, Tristate.isTrue);
      handle.dispose();
    });

    testWidgets('收著時也看得到失敗：「1 项失败」是紅字，類別照固定的順序全部列出', (tester) async {
      await phone(tester);
      await _show(tester, _chat(_round()));
      expect(traceHead('读 1\u3000改 1\u3000运行 2'), findsOneWidget);
      final failed = tester.widget<Text>(find.descendant(of: traceHead(), matching: find.text('1 项失败')));
      expect(failed.style?.color, TapColors.light.destructive);
      expect(find.byType(TracePanel), findsNothing);
    });

    testWidgets('鍵盤：聚焦後按 Enter 展開', (tester) async {
      await _desktop(tester);
      await _show(tester, _chat(_round()), desk: true);
      expect(find.byType(TracePanel), findsNothing);
      final focus = find.descendant(of: traceButton(), matching: find.byType(Focus)).first;
      Focus.of(tester.element(find.descendant(of: focus, matching: find.byType(MouseRegion)).first)).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(TracePanel), findsOneWidget);
    });

    testWidgets('電腦上滑過整輪才寫模型：平常那一行不寫，展開後寫在後面', (tester) async {
      await phone(tester);
      await _show(tester, _chat(_round()));
      expect(find.textContaining('Opus'), findsNothing);
      expect(tester.widget<TraceHead>(traceHead()).tip, contains('4 个步骤'));
      expect(tester.widget<TraceHead>(traceHead()).tip, contains('+2 −1'));
      await tester.tap(traceButton());
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.descendant(of: traceHead(), matching: find.textContaining('Opus')), findsOneWidget);
    });
  });

  group('進行中的一輪', () {
    List<TranscriptEvent> running() => [
      UserEvent(uuid: 'u1', at: _at(11, 59, 20), text: '构建导出模块'),
      ToolEvent(uuid: 't1', at: _at(11, 59, 22), id: 'read', name: 'Read', summary: 'lib/export.dart'),
      ResultEvent(uuid: 'r1', at: _at(11, 59, 23), id: 'read', ok: true, text: 'int a = 1;'),
      ToolEvent(
        uuid: 't2',
        at: _at(11, 59, 30),
        id: 'build',
        name: 'Bash',
        summary: 'npm run build',
        description: '构建导出模块',
      ),
    ];

    testWidgets('預設自動展開成記錄：圓弧、類別統計與已用時間；點了收成一行改寫目前的動作', (tester) async {
      await phone(tester);
      await _show(tester, _chat(running(), live: true));
      expect(find.byType(TracePanel), findsOneWidget);
      expect(find.descendant(of: traceHead(), matching: find.byType(TurningArc)), findsOneWidget);
      expect(traceHead('读 1\u3000运行 1'), findsOneWidget);
      expect(find.descendant(of: traceHead(), matching: find.text('40s')), findsOneWidget);
      expect(find.descendant(of: traceHead(), matching: find.textContaining('构建导出模块')), findsNothing);
      await withClock(Clock.fixed(_today), () async {
        await tester.tap(traceButton());
        await tester.pump(const Duration(milliseconds: 400));
      });
      expect(find.byType(TracePanel), findsNothing);
      expect(find.descendant(of: traceHead(), matching: find.byType(TurningArc)), findsOneWidget);
      expect(find.descendant(of: traceHead(), matching: find.textContaining('构建导出模块')), findsOneWidget);
      expect(find.descendant(of: traceHead(), matching: find.text('40s')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('子代理、成員的過程頁（stepsOpen）：進行中的步驟先展開，點了收起', (tester) async {
      await phone(tester);
      await _show(tester, _chat(running(), live: true, stepsOpen: true));
      expect(find.byType(TracePanel), findsOneWidget);
      await tester.tap(traceButton());
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(TracePanel), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('系統開了減少動態效果：圓弧停著，沒有一直在畫的動畫', (tester) async {
      await phone(tester);
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
        disableAnimations: true,
      );
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await tester.pumpWidget(wrap(const Center(child: TurningArc()), Brightness.light));
      await tester.pump();
      expect(tester.hasRunningAnimations, isFalse);
    });
  });

  testWidgets('展開的記錄：增減行數與用時寫在右邊，沒過的命令標「失败」；太短的不寫用時', (tester) async {
    await _desktop(tester);
    await _show(tester, _chat(_round()), desk: true);
    await tester.tap(traceButton());
    await tester.pump(const Duration(milliseconds: 400));
    // 兩次測試是一組命令：點了展開才逐條列出。
    if (find.text('运行了 2 条命令').evaluate().isNotEmpty && find.text('npm test', findRichText: true).evaluate().isEmpty) {
      await tester.tap(find.text('运行了 2 条命令'));
      await tester.pump(const Duration(milliseconds: 400));
    }
    final panel = find.byType(TracePanel);
    Finder inside(String text) => find.descendant(of: panel, matching: find.text(text, findRichText: true));
    expect(
      tester.widget<Text>(find.descendant(of: panel, matching: find.text('+2'))).style?.color,
      TapColors.light.success,
    );
    expect(
      tester.widget<Text>(find.descendant(of: panel, matching: find.text('−1'))).style?.color,
      TapColors.light.destructive,
    );
    expect(inside('1 条失败'), findsOneWidget);
    expect(find.descendant(of: panel, matching: find.bySemanticsLabel('失败')), findsOneWidget);
    expect(inside('12s'), findsOneWidget);
    expect(panel.evaluate().length, 1);
    // 讀檔 40ms、編輯 60ms：不寫用時，也不估算。
    expect(find.descendant(of: panel, matching: find.textContaining('ms')), findsNothing);
    expect(find.descendant(of: panel, matching: find.text('0s')), findsNothing);
  });

  group('記錄裡的思考', () {
    List<TranscriptEvent> thinking(String text) => [
      UserEvent(uuid: 'u1', at: _at(9, 5), text: '修正侧栏的排序'),
      ToolEvent(uuid: 't1', at: _at(9, 5, 2), id: 'a', name: 'Read', summary: 'lib/first.dart'),
      ResultEvent(uuid: 'r1', at: _at(9, 5, 3), id: 'a', ok: true, text: 'ok'),
      ThinkingEvent(uuid: 'h1', at: _at(9, 5, 4), text: text),
      AssistantEvent(uuid: 'a1', at: _at(9, 5, 10), text: '已修正。'),
      TurnEvent(at: _at(9, 5, 11), ms: 11000),
    ];
    Future<void> open(WidgetTester tester, String text, {required bool desk}) async {
      desk ? await _desktop(tester) : await phone(tester);
      await _show(tester, _chat(thinking(text)), desk: desk);
      await tester.tap(traceButton());
      await tester.pump(const Duration(milliseconds: 400));
    }

    testWidgets('電腦：預設也收成一行（顯示粗體標題或第一句，不寫「思考」二字，讀屏保留「思考」），點擊才展開內容', (tester) async {
      await open(tester, '先看现有的排序写法。', desk: true);
      expect(find.text('思考'), findsNothing);
      expect(find.bySemanticsLabel('思考：先看现有的排序写法。'), findsOneWidget);
      expect(find.text('先看现有的排序写法。'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await open(tester, '**排序写法**\n\n按最近的动静排列。', desk: true);
      expect(find.text('思考'), findsNothing);
      expect(find.bySemanticsLabel('思考：排序写法'), findsOneWidget);
      final headingRect = tester.getRect(find.text('排序写法'));
      expect(find.textContaining('按最近的动静排列', findRichText: true), findsNothing);
      await tester.tap(find.text('排序写法'));
      await tester.pump(const Duration(milliseconds: 200));
      final body = find.textContaining('按最近的动静排列', findRichText: true);
      expect(tester.getRect(body.first).top, greaterThan(headingRect.bottom - 1));
    });

    testWidgets('手機：先收成一行，標題不帶 Markdown 的記號', (tester) async {
      await open(tester, '**排序写法**\n\n按最近的动静排列。', desk: false);
      expect(find.text('排序写法'), findsOneWidget);
      expect(find.textContaining('按最近的动静排列', findRichText: true), findsNothing);
    });
  });

  testWidgets('一輪裡有好幾段（中間有說明）：展開後是一塊連續的記錄，說明隔在中間照原本的順序', (tester) async {
    await phone(tester);
    await _show(
      tester,
      _chat([
        UserEvent(uuid: 'u1', at: _at(9, 5), text: '修正侧栏的排序'),
        ToolEvent(uuid: 't1', at: _at(9, 5, 2), id: 'a', name: 'Read', summary: 'lib/first.dart'),
        ResultEvent(uuid: 'r1', at: _at(9, 5, 3), id: 'a', ok: true, text: 'ok'),
        AssistantEvent(uuid: 'm1', at: _at(9, 5, 4), text: '我先看一下测试。'),
        ToolEvent(uuid: 't2', at: _at(9, 5, 6), id: 'b', name: 'Read', summary: 'lib/second.dart'),
        ResultEvent(uuid: 'r2', at: _at(9, 5, 7), id: 'b', ok: true, text: 'ok'),
        AssistantEvent(uuid: 'a1', at: _at(9, 5, 10), text: '已修正。'),
        TurnEvent(at: _at(9, 5, 11), ms: 11000),
      ]),
    );
    // 短的過程說明跟步驟一起收著。
    expect(find.byType(TraceHead), findsOneWidget);
    expect(find.text('我先看一下测试。', findRichText: true), findsNothing);
    await tester.tap(traceButton());
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(TraceHead), findsOneWidget);
    double top(String text) => tester.getRect(find.textContaining(text, findRichText: true).first).top;
    expect(top('first.dart'), lessThan(top('我先看一下测试')));
    expect(top('我先看一下测试'), lessThan(top('second.dart')));
    expect(top('second.dart'), lessThan(top('已修正。')));
  });

  group('你的話', () {
    for (final desk in [false, true]) {
      testWidgets('${desk ? '電腦' : '手機'}：時間一直寫在泡泡左邊、跟第一行對齊，今天的只寫時:分', (tester) async {
        desk ? await _desktop(tester) : await phone(tester);
        const text = '修正侧栏的排序';
        await _show(tester, _chat(_round()), desk: desk);
        final time = tester.getRect(find.text('09:04'));
        final words = tester.getRect(find.text(text, findRichText: true));
        final bubble = tester.getRect(
          find
              .ancestor(
                of: find.text(text, findRichText: true),
                matching: find.byWidgetPredicate(
                  (widget) =>
                      widget is Container &&
                      widget.decoration is BoxDecoration &&
                      (widget.decoration! as BoxDecoration).color == TapColors.light.bubble,
                ),
              )
              .first,
        );
        expect(time.right, lessThan(bubble.left));
        expect(time.center.dy, closeTo(words.center.dy, 2));
      });
    }

    testWidgets('很長的一則：手機最寬 84%，時間仍在它左邊、不換行', (tester) async {
      await phone(tester);
      await _show(
        tester,
        _chat([
          UserEvent(uuid: 'u1', at: _at(9, 5), text: '请检查登录页的样式与键盘快捷键，确保长短文本都没有遮挡，并补上对应的测试。'),
          AssistantEvent(uuid: 'a1', at: _at(9, 6), text: '好的。'),
        ]),
      );
      final time = tester.getRect(find.text('09:05'));
      final words = tester.getRect(find.textContaining('请检查登录页', findRichText: true));
      expect(time.height, lessThan(24));
      expect(time.right, lessThan(words.left));
      expect(words.width, lessThan(402 * 0.84));
      // 多行時跟第一行對齊，不是整塊置中。
      expect(time.center.dy, closeTo(words.top + 13, 4));
    });
  });

  testWidgets('手機的輪末放不下時折行：每一行都從正文的左緣開始，按鈕跟第二行同一列、靠右', (tester) async {
    await phone(tester);
    await _show(tester, _chat(_round()));
    final tail = find.byType(TrailingWrap);
    expect(tail, findsOneWidget);
    final files = tester.getRect(
      find.descendant(of: tail, matching: find.textContaining('改了 1 个文件', findRichText: true)),
    );
    final answer = tester.getRect(find.textContaining('已修正，测试全部通过', findRichText: true).first);
    expect(files.left, closeTo(answer.left, 0.5));
    final buttons = tester.getRect(find.bySemanticsLabel('复制这一轮的回复'));
    final parts = [
      for (final text in find.descendant(of: tail, matching: find.byType(RichText)).evaluate())
        tester.getRect(find.byWidget(text.widget)),
    ];
    final lines = {for (final rect in parts) rect.center.dy.round()};
    final last = lines.reduce((a, b) => a > b ? a : b);
    expect(buttons.center.dy, closeTo(last, 3));
    // 每一行最左邊的那一段都在同一條左緣上（字的左邊；按鈕不算）。
    for (final line in lines) {
      final left = [
        for (final rect in parts)
          if (rect.center.dy.round() == line) rect.left,
      ].reduce((a, b) => a < b ? a : b);
      expect(left, closeTo(answer.left, 0.5), reason: '第 $line 行');
    }
  });

  testWidgets('手機的輪末折行、第一行又沒有可以點的項目時，離回覆仍跟平常一樣遠', (tester) async {
    await phone(tester);
    // 第一行離回覆多遠（字的中線到回覆的底）。
    Future<double> gap(List<TranscriptEvent> events) async {
      await _show(tester, _chat(events));
      final tail = find.byType(TrailingWrap);
      final first = find.descendant(of: tail, matching: find.textContaining('改了 1 个文件', findRichText: true));
      final answer = tester.getRect(find.textContaining('已修正', findRichText: true).first);
      final away = tester.getRect(first).center.dy - answer.bottom;
      await tester.pumpWidget(const SizedBox());
      return away;
    }

    final tested = await gap(_round());
    final untested = await gap([
      UserEvent(uuid: 'u1', at: _at(9, 5), text: '改文案'),
      ToolEvent(uuid: 't1', at: _at(9, 5, 1), id: 'e', name: 'Edit', summary: 'lib/a.dart'),
      ResultEvent(uuid: 'r1', at: _at(9, 5, 2), id: 'e', ok: true, text: 'ok', added: 1024, removed: 768),
      AssistantEvent(uuid: 'a1', at: _at(9, 5, 10), text: '已修正。'),
      TurnEvent(at: _at(9, 5, 41), ms: 41000, cost: 0.21),
    ]);
    expect(untested, closeTo(tested, 1));
  });

  testWidgets('手機：輪末的每一顆按鈕佔 42 高；步驟那一行 28 高，貼著上下緣點也有反應', (tester) async {
    await phone(tester);
    await _show(tester, _chat(_round()));
    for (final name in ['复制这一轮的回复', '测试 12 项通过，查看结果', '这一轮新增 2 行、删除 1 行，查看改动']) {
      expect(tester.getRect(find.bySemanticsLabel(name)).height, greaterThanOrEqualTo(42), reason: name);
    }
    final line = tester.getRect(traceButton());
    expect(line.height, closeTo(28, 0.01));
    await tester.tapAt(Offset(line.left + 20, line.top + 1));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(TracePanel), findsOneWidget);
    await tester.tapAt(Offset(line.left + 20, line.bottom - 1));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(TracePanel), findsNothing);
  });

  testWidgets('下一个待处理：接在對話最後，寫會話標題，點了打開；沒有時不佔位置', (tester) async {
    await phone(tester);
    var opened = 0;
    await _show(tester, _chat(_round(), next: (title: '整理发布说明', open: () => opened++)));
    final line = find.text('下一个待处理：整理发布说明');
    expect(line, findsOneWidget);
    expect(find.bySemanticsLabel('下一个待处理：整理发布说明'), findsOneWidget);
    expect(tester.getRect(line).top, greaterThan(tester.getRect(find.byType(TrailingWrap)).bottom - 1));
    await tester.tap(line);
    expect(opened, 1);
    await _show(tester, _chat(_round()));
    expect(find.byType(NextWaitingLine), findsNothing);
  });

  group('步驟層級縮排與圖示對齊', () {
    testWidgets('記錄面板左緣對準標題圖示中心，記錄內第一層圖示在標題圖示右側，組內命令圖示再縮排一層且同層圖示對齊', (tester) async {
      final liveEvents = <TranscriptEvent>[
        UserEvent(uuid: 'u1', at: _at(11, 59, 10), text: '核对索引与测试'),
        ToolEvent(uuid: 't0', at: _at(11, 59, 12), id: 'pre_read', name: 'Read', summary: 'lib/pre.dart'),
        ResultEvent(uuid: 'r0', at: _at(11, 59, 13), id: 'pre_read', ok: true, text: 'int a = 1;'),
        ThinkingEvent(uuid: 'th1', at: _at(11, 59, 15), text: '**检查构建与测试**\n\n执行回归用例。', title: '检查构建与测试', ms: 1200),
        ToolEvent(
          uuid: 't1',
          at: _at(11, 59, 18),
          id: 'c_fail',
          name: 'Bash',
          summary: 'npm run lint',
          description: '检查代码风格',
        ),
        ResultEvent(uuid: 'r1', at: _at(11, 59, 20), id: 'c_fail', ok: false, text: 'lint failed'),
        ToolEvent(
          uuid: 't2',
          at: _at(11, 59, 22),
          id: 'c_ok',
          name: 'Bash',
          summary: 'npm run build',
          description: '构建模块',
        ),
        ResultEvent(uuid: 'r2', at: _at(11, 59, 25), id: 'c_ok', ok: true, text: 'built'),
        ToolEvent(uuid: 't3', at: _at(11, 59, 28), id: 'c_run', name: 'Bash', summary: 'npm test', description: '运行测试'),
      ];

      for (final isDesktop in [true, false]) {
        if (isDesktop) {
          await _desktop(tester);
        } else {
          await phone(tester);
        }
        await _show(tester, _chat(liveEvents, live: true, stepsOpen: true), desk: isDesktop);

        // 0. 標題列圖示（TurningArc）與整塊記錄面板（TracePanel 帶邊框的 DecoratedBox）
        final headIconRect = tester.getRect(find.descendant(of: traceHead(), matching: find.byType(TurningArc)));
        final panelBoxFinder = find
            .descendant(
              of: find.byType(TracePanel),
              matching: find.byWidgetPredicate(
                (w) =>
                    w is DecoratedBox &&
                    w.decoration is BoxDecoration &&
                    (w.decoration as BoxDecoration).border != null,
              ),
            )
            .first;
        final panelRect = tester.getRect(panelBoxFinder);
        // 面板左外緣對準標題圖示水平中心（誤差 1px 內）。
        expect(panelRect.left, closeTo(headIconRect.center.dx, 1.0));

        // 1. 面板內第一層（前置讀檔、思考列、正在执行的命令組標題列）：圖示均在標題圖示右側，且彼此左緣嚴格對齊。
        Rect leadingIconLeftOfRowText(String labelText) {
          final rows = find.ancestor(of: find.text(labelText, findRichText: true), matching: find.byType(Row));
          for (final rowEl in rows.evaluate()) {
            final rowFinder = find.byWidget(rowEl.widget);
            final icons = find.descendant(
              of: rowFinder,
              matching: find.byWidgetPredicate((w) => w.runtimeType.toString() == 'TapIconView'),
            );
            if (icons.evaluate().isNotEmpty) {
              return tester.getRect(icons.first);
            }
          }
          fail('找不到包含 TapIconView 的祖先 Row: $labelText');
        }

        final readIcon = leadingIconLeftOfRowText('读取');
        final thinkIcon = leadingIconLeftOfRowText('检查构建与测试');
        final groupIcon = leadingIconLeftOfRowText('正在执行 3 条命令');
        expect(readIcon.left, greaterThan(headIconRect.right + 1.0));
        expect(thinkIcon.left, closeTo(readIcon.left, 0.2));
        expect(groupIcon.left, closeTo(readIcon.left, 0.2));

        // 展開中的執行命令組標題列不加底色，避免與組內執行中步驟雙層底色相疊。
        final groupContainer = tester.widget<Container>(
          find.ancestor(of: find.text('正在执行 3 条命令'), matching: find.byType(Container)).first,
        );
        expect((groupContainer.decoration as BoxDecoration?)?.color, isNull);

        // 2. 展開命令組內的子步驟（失敗、已完成、正在執行）：圖示均在命令組標題圖示右側，且三列圖示左緣嚴格對齊（無偏移）。
        final failIcon = leadingIconLeftOfRowText('检查代码风格');
        final doneIcon = leadingIconLeftOfRowText('构建模块');
        final runningIcon = leadingIconLeftOfRowText('运行测试');
        expect(failIcon.left, greaterThan(groupIcon.right));
        expect(doneIcon.left, closeTo(failIcon.left, 0.2));
        expect(runningIcon.left, closeTo(failIcon.left, 0.2));

        await tester.pumpWidget(const SizedBox());
      }

      // 3. 已結束後手動展開的記錄亦套用同一套縮排。
      await _desktop(tester);
      await _show(tester, _chat(_round()), desk: true);
      await tester.tap(traceButton());
      await tester.pump(const Duration(milliseconds: 400));
      final doneHeadChevron = tester.getRect(
        find
            .descendant(
              of: traceHead(),
              matching: find.byWidgetPredicate((w) => w.runtimeType.toString() == 'TapIconView'),
            )
            .first,
      );
      final doneGroupRow = find.ancestor(of: find.text('运行了 2 条命令'), matching: find.byType(Row)).first;
      final doneGroupIcon = tester.getRect(
        find
            .descendant(
              of: doneGroupRow,
              matching: find.byWidgetPredicate((w) => w.runtimeType.toString() == 'TapIconView'),
            )
            .first,
      );
      expect(doneGroupIcon.left, greaterThan(doneHeadChevron.right + 1.0));
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('共用的小元件', () {
    testWidgets('Outset：版面照原來的寬度，畫的時候往兩邊伸出去，伸出去的地方也點得到', (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        wrap(
          Center(
            child: SizedBox(
              width: 200,
              child: Outset(
                left: 16,
                right: 8,
                child: GestureDetector(
                  key: const ValueKey('inner'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => taps++,
                  child: const SizedBox(height: 40),
                ),
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      final outer = tester.getRect(find.byType(Outset));
      final inner = tester.getRect(find.byKey(const ValueKey('inner')));
      expect(outer.width, 200);
      expect((outer.left - inner.left, inner.right - outer.right), (16, 8));
      expect(inner.height, outer.height);
      // 直接問它自己：外層照自己的大小先擋掉時到不了這裡，這裡只看它收不收伸出去的那一段。
      final box = tester.renderObject<RenderBox>(find.byType(Outset));
      expect(box.hitTest(BoxHitTestResult(), position: const Offset(-10, 20)), isTrue);
      expect(box.hitTest(BoxHitTestResult(), position: const Offset(-20, 20)), isFalse);
      expect(taps, 0);
    });

    test('代碼的配色：官方的深色底換成淡底的一組；主題自己寫了代碼底色的照主題', () {
      for (final (c, dark) in [(TapColors.light, false), (TapColors.dark, true)]) {
        final tones = codeTones(c, dark: dark);
        expect(tones.codeBg.toARGB32(), sunkOf(c).toARGB32());
        expect(tones.codeBg.toARGB32(), isNot(c.codeBg.toARGB32()));
        expect(tones.codeBorder, c.border);
        expect(codeTones(c, dark: dark, bg: c.bg).codeBg, c.bg);
      }
      final themed = TapColors.light.copyWith(codeBg: const Color(0xff102030));
      expect(identical(codeTones(themed, dark: false), themed), isTrue);
    });
  });
}
