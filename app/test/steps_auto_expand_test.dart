// 對話頁工作中自動展開最新步驟的行為測試：
// 1. 步驟之間插入說明文字時不收起；下一段步驟出現時前一段才收起；一輪結束後收成一行。
// 2. 自動展開最多列出最近幾列（電腦 8 列、手機 5 列，展開命令組內的命令計入列數），前面收為「前面 N 步」，
//    點擊後在該段收起前列出全部；使用者手動點開的步驟直接列出全部。
// 3. 手動收起進行中的步驟後，同一輪後續步驟維持收起；手動再點開或下一輪開始時恢復自動展開。
// 4. 子代理與成員的過程頁（stepsOpen）沿用同一套規則。
// 5. 停在最底部時新步驟出現維持在最底部；往上翻閱時展開、收起與新增步驟皆不移動目前閱讀位置。
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_trace.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/turning_arc.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'conversation_test.dart' show Fixed, traceButton;
import 'login_test.dart' show phone, wrap;

final _now = DateTime(2026, 5, 4, 14, 0);
int _at(int sec) => _now.add(Duration(seconds: sec)).millisecondsSinceEpoch;

class _LiveFeed extends Fixed {
  _LiveFeed(this._list) : super(_list);

  List<TranscriptEvent> _list;

  @override
  EventLog get events => EventLog.of(_list);

  @override
  Timeline get timeline => buildTimeline(_list);

  void setEvents(List<TranscriptEvent> next) {
    _list = next;
    notifyListeners();
  }

  void appendAll(List<TranscriptEvent> more) {
    _list = [..._list, ...more];
    notifyListeners();
  }
}

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _view(TranscriptSource feed, {required bool live, bool desk = false, bool stepsOpen = true}) => Builder(
  builder: (context) {
    final child = ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Conversation(
        feed: feed,
        agent: 'claude',
        live: live,
        running: live,
        stepsOpen: stepsOpen,
        onMissing: (_) {},
      ),
    );
    return desk ? UiScale(touch: false, child: child) : child;
  },
);

List<TranscriptEvent> _readStep(int i, {int? at, bool done = true}) {
  final t = at ?? _at(i * 2);
  return [
    ToolEvent(uuid: 'tu-$i', at: t, id: 'tool-$i', name: 'Read', summary: 'lib/module_$i.dart'),
    if (done) ResultEvent(uuid: 'ru-$i', at: t + 600, id: 'tool-$i', ok: true, text: 'content $i'),
  ];
}

List<TranscriptEvent> _bashStep(int i, {int? at, bool done = true}) {
  final t = at ?? _at(i * 2);
  return [
    ToolEvent(
      uuid: 'bu-$i',
      at: t,
      id: 'bash-$i',
      name: 'Bash',
      summary: 'scripts/check_$i.sh',
      description: '检查模块 $i',
    ),
    if (done) ResultEvent(uuid: 'br-$i', at: t + 500, id: 'bash-$i', ok: true, text: 'ok $i'),
  ];
}

void main() {
  testWidgets('工作中步驟之間插入說明文字時不收起；下一段步驟出現時前一段收起，一輪結束後收成一行', (tester) async {
    await _desktop(tester);
    final feed = _LiveFeed([UserEvent(uuid: 'u1', at: _at(0), text: '排查导出延迟'), ..._readStep(1), ..._readStep(2)]);
    addTearDown(feed.dispose);

    await withClock(Clock.fixed(_now.add(const Duration(seconds: 30))), () async {
      await tester.pumpWidget(wrap(_view(feed, live: true, desk: true), Brightness.light));
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(TracePanel), findsOneWidget);
      expect(find.textContaining('module_1.dart', findRichText: true), findsOneWidget);
      expect(find.textContaining('module_2.dart', findRichText: true), findsOneWidget);

      // 中間插入一兩句說明文字：最新這一段步驟仍保持展開，且底部只由 DoingLine 顯示一個轉動圓弧。
      feed.appendAll([AssistantEvent(uuid: 'm1', at: _at(6), text: '已确认入口参数，接下来检查数据库查询与索引。')]);
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(TracePanel), findsOneWidget);
      expect(find.textContaining('module_1.dart', findRichText: true), findsOneWidget);
      expect(find.textContaining('接下来检查数据库查询与索引', findRichText: true), findsOneWidget);
      expect(find.byType(DoingLine), findsOneWidget);
      expect(find.byType(TurningArc), findsOneWidget);

      // 下一段步驟出現：前一段自動收成一行，新的一段自動展開。
      feed.appendAll(_readStep(3, done: false));
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(TracePanel), findsOneWidget);
      expect(find.textContaining('module_1.dart', findRichText: true), findsNothing);
      expect(find.textContaining('module_3.dart', findRichText: true), findsOneWidget);

      // 這一輪結束後收成一行。
      feed.appendAll([
        ResultEvent(uuid: 'ru-3', at: _at(10), id: 'tool-3', ok: true, text: 'content 3'),
        AssistantEvent(uuid: 'a_final', at: _at(12), text: '已补上复合索引并验证查询耗时下降。'),
        TurnEvent(at: _at(13), ms: 13000),
      ]);
      await tester.pumpWidget(wrap(_view(feed, live: false, desk: true), Brightness.light));
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(TracePanel), findsNothing);
      expect(find.byType(TraceHead), findsOneWidget);
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('電腦最多列 8 列、點「前面 N 步」後直到收起前都列出全部；使用者手動點開的步驟不限制列數', (tester) async {
    await _desktop(tester);
    final feed = _LiveFeed([
      UserEvent(uuid: 'u1', at: _at(0), text: '扫描并更新全部路由'),
      for (var i = 1; i <= 11; i++) ..._readStep(i, done: i < 11),
    ]);
    addTearDown(feed.dispose);

    await tester.pumpWidget(wrap(_view(feed, live: true, desk: true), Brightness.light));
    await tester.pump(const Duration(milliseconds: 200));

    // 11 步在電腦上只列最近 8 列（4..11），前面收為「前面 3 步」。
    expect(find.text('前面 3 步'), findsOneWidget);
    expect(find.textContaining('module_3.dart', findRichText: true), findsNothing);
    for (var i = 4; i <= 11; i++) {
      expect(find.textContaining('module_$i.dart', findRichText: true), findsOneWidget);
    }

    // 點擊「前面 3 步」後列出全部；再新增第 12 步，收起前仍維持全部列出。
    await tester.tap(find.text('前面 3 步'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('前面'), findsNothing);
    for (var i = 1; i <= 11; i++) {
      expect(find.textContaining('module_$i.dart', findRichText: true), findsOneWidget);
    }

    feed.appendAll([
      ResultEvent(uuid: 'ru-11-done', at: _at(23), id: 'tool-11', ok: true, text: 'done'),
      ..._readStep(12, at: _at(24), done: false),
    ]);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('前面'), findsNothing);
    expect(find.textContaining('module_1.dart', findRichText: true), findsOneWidget);
    expect(find.textContaining('module_12.dart', findRichText: true), findsOneWidget);

    // 出現下一段步驟（10 步）：前一段收起，新的一段重新套用 8 列上限（前面 2 步）；手動點開前一段時直接列出全部 12 步。
    feed.appendAll([
      ResultEvent(uuid: 'ru-12-done', at: _at(25), id: 'tool-12', ok: true, text: 'done'),
      AssistantEvent(uuid: 'm1', at: _at(26), text: '第一批扫描完成，继续检查第二批。'),
      for (var i = 21; i <= 30; i++) ..._readStep(i, at: _at(i + 10), done: i < 30),
    ]);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('前面 2 步'), findsOneWidget);
    expect(find.textContaining('module_1.dart', findRichText: true), findsNothing);

    await tester.tap(traceButton('读 12'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('前面 2 步'), findsOneWidget);
    expect(find.textContaining('module_1.dart', findRichText: true), findsOneWidget);
    expect(find.textContaining('module_12.dart', findRichText: true), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('手機與過程頁（stepsOpen）最多列 5 列：30 條命令組也計入列數，不會整組攤開', (tester) async {
    await phone(tester);
    final feed = _LiveFeed([
      UserEvent(uuid: 'u1', at: _at(0), text: '逐项验证脚本'),
      for (var i = 1; i <= 30; i++) ..._bashStep(i, done: i < 30),
    ]);
    addTearDown(feed.dispose);

    await tester.pumpWidget(wrap(_view(feed, live: true, stepsOpen: true), Brightness.light));
    await tester.pump(const Duration(milliseconds: 200));

    // 手機上限 5 列：30 條命令只列出最近 5 條（26..30），頂端顯示「前面 25 步」，執行中組標題顯示「正在执行 30 条命令」。
    expect(find.text('前面 25 步'), findsOneWidget);
    expect(find.text('正在执行 30 条命令'), findsOneWidget);
    expect(find.text('检查模块 25'), findsNothing);
    for (var i = 26; i <= 30; i++) {
      expect(find.text('检查模块 $i'), findsOneWidget);
    }

    await tester.tap(find.text('前面 25 步'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('前面 25 步'), findsNothing);
    expect(find.text('检查模块 1'), findsOneWidget);
    expect(find.text('检查模块 30'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('手動收起進行中的步驟後，同一輪後續步驟維持收起；手動再點開或下一輪開始時恢復自動展開', (tester) async {
    await phone(tester);
    final feed = _LiveFeed([
      UserEvent(uuid: 'u1', at: _at(0), text: '第一轮任务'),
      ..._readStep(1),
      ..._readStep(2, done: false),
    ]);
    addTearDown(feed.dispose);

    await tester.pumpWidget(wrap(_view(feed, live: true), Brightness.light));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(TracePanel), findsOneWidget);

    // 使用者手動收起進行中的步驟。
    await tester.tap(traceButton());
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(TracePanel), findsNothing);

    // 同一輪出現第二段步驟：仍維持收起，不自動展開。
    feed.appendAll([
      ResultEvent(uuid: 'ru-2-done', at: _at(5), id: 'tool-2', ok: true, text: 'ok'),
      AssistantEvent(uuid: 'm1', at: _at(6), text: '先记录中间发现，再读下一批文件。'),
      ..._readStep(3),
      ..._readStep(4),
      ..._readStep(5),
      ..._readStep(6),
      ..._readStep(7, done: false),
    ]);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(TracePanel), findsNothing);

    // 使用者手動點開第二段（列出全部 5+ 步、無上限），並恢復同一輪後續第三段的自動展開。
    await tester.tap(traceButton().first);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(TracePanel), findsOneWidget);
    expect(find.textContaining('module_3.dart', findRichText: true), findsOneWidget);

    feed.appendAll([
      ..._readStep(20, at: _at(15)),
      ResultEvent(uuid: 'ru-7-done', at: _at(16), id: 'tool-7', ok: true, text: 'ok'),
      AssistantEvent(uuid: 'm2', at: _at(17), text: '继续第三段修改。'),
      ..._readStep(8, at: _at(18), done: false),
    ]);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('module_8.dart', findRichText: true), findsOneWidget);

    // 再次手動收起第三段（步驟面板裡不再有 module_8.dart，標題列改寫目前動作），結束第一輪並開始第二輪：下一輪自動恢復展開。
    await tester.tap(traceButton().first);
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      find.descendant(of: find.byType(TracePanel), matching: find.textContaining('module_8.dart', findRichText: true)),
      findsNothing,
    );

    feed.appendAll([
      ResultEvent(uuid: 'ru-8-done', at: _at(20), id: 'tool-8', ok: true, text: 'ok'),
      AssistantEvent(uuid: 'a1', at: _at(21), text: '第一轮已完成。'),
      TurnEvent(at: _at(22), ms: 22000),
      UserEvent(uuid: 'u2', at: _at(30), text: '第二轮任务'),
      ..._readStep(9, at: _at(32), done: false),
    ]);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(TracePanel), findsWidgets);
    expect(find.textContaining('module_9.dart', findRichText: true), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('停在最底部時新步驟維持貼底；往上翻閱前面內容時展開、新增步驟與收起皆不移動閱讀位置', (tester) async {
    await phone(tester);
    final history = <TranscriptEvent>[
      for (var r = 1; r <= 8; r++) ...[
        UserEvent(uuid: 'hu-$r', at: _at(r * 10), text: '历史提问第 $r 轮'),
        AssistantEvent(uuid: 'ha-$r', at: _at(r * 10 + 4), text: '这是第 $r 轮的完整回复说明，包含架构摘要、接口耗时对比以及后续跟进事项，用于撑开可滚动的对话高度。'),
        TurnEvent(at: _at(r * 10 + 5), ms: 4000),
      ],
      UserEvent(uuid: 'u-live', at: _at(200), text: '开始当前轮排查'),
      ..._readStep(1, at: _at(202), done: false),
    ];
    final feed = _LiveFeed(history);
    addTearDown(feed.dispose);

    await tester.pumpWidget(wrap(_view(feed, live: true), Brightness.light));
    await tester.pump(const Duration(milliseconds: 200));

    final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
    expect(scroll.position.maxScrollExtent, greaterThan(300));
    expect(scroll.position.pixels, closeTo(0.0, 0.5));

    // 停在最底部時，新步驟持續進入仍維持在最底部（pixels == 0）。
    feed.appendAll([
      ResultEvent(uuid: 'ru-1-done', at: _at(203), id: 'tool-1', ok: true, text: 'ok'),
      for (var i = 2; i <= 6; i++) ..._readStep(i, at: _at(200 + i * 2), done: i < 6),
    ]);
    await tester.pump(const Duration(milliseconds: 200));
    expect(scroll.position.pixels, closeTo(0.0, 0.5));
    expect(find.text('前面 1 步'), findsOneWidget);

    // 使用者往上捲動翻閱前面的歷史訊息。
    scroll.jumpTo(320);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final visibleHistory = [
      for (var r = 1; r <= 8; r++)
        if (find.text('历史提问第 $r 轮', findRichText: true).hitTestable().evaluate().isNotEmpty)
          find.text('历史提问第 $r 轮', findRichText: true),
    ].first;
    final readingTopBefore = tester.getRect(visibleHistory).top;

    // 底下新增步驟、插入說明並切換到新一段步驟：目前正在看的歷史訊息螢幕位置不動。
    feed.appendAll([
      ResultEvent(uuid: 'ru-6-done', at: _at(220), id: 'tool-6', ok: true, text: 'ok'),
      AssistantEvent(uuid: 'm-live', at: _at(222), text: '插入一段过程说明后继续下一步。'),
      for (var i = 10; i <= 15; i++) ..._readStep(i, at: _at(210 + i * 2), done: i < 15),
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getRect(visibleHistory).top, closeTo(readingTopBefore, 0.5));

    // 這一輪完成並收成一行：目前正在看的歷史訊息螢幕位置同樣不動。
    feed.appendAll([
      ResultEvent(uuid: 'ru-15-done', at: _at(250), id: 'tool-15', ok: true, text: 'ok'),
      AssistantEvent(uuid: 'a-live-done', at: _at(252), text: '全部排查与修复已完成。'),
      TurnEvent(at: _at(253), ms: 53000),
    ]);
    await tester.pumpWidget(wrap(_view(feed, live: false), Brightness.light));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getRect(visibleHistory).top, closeTo(readingTopBefore, 0.5));
    await tester.pumpWidget(const SizedBox());
  });
}
