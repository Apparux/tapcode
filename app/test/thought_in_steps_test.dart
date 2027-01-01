// 對話頁把思考收進步驟、跟著步驟一起收起的完整單元與元件測試：
// - 思考與步驟每 1–2 步交錯時合成同一段步驟，不拆成碎片；只有標題且與下一步說明相同時去重；連續思考取最新標題。
// - 思考列平常固定佔一行（粗體標題或第一句），點擊展開不限長度的緊湊全文，連續空行只留一個。
// - 中斷、額度用完等沒有最後回答的一輪結束後，整段思考與步驟一起收成一行。
// - 工作中從只有思考過渡到第一個步驟，以及後續持續加入新思考與新步驟時，段落 key 不變、捲動不跳、手動收起狀態保留。
// - 思考不算步驟（類別統計、「前面 N 步」計數與織帶只算步驟，自動展開列數優先留給步驟）。
// - 三個 CLI 共用同一套規則；搜尋對話命中思考時自動展開步驟與思考列並定位；跳到某一步、分享圖與匯出複製保持正常。
import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_image.dart';
import 'package:tap_code/logic/export_chat.dart';
import 'package:tap_code/logic/session_weave.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/yarn.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_trace.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/weave/yarn_strip.dart';

import 'conversation_test.dart' show Fixed, traceButton;
import 'login_test.dart' show phone, wrap;

final _now = DateTime(2026, 6, 12, 9, 30);
int _at(int sec) => _now.add(Duration(seconds: sec)).millisecondsSinceEpoch;

class _LiveFeed extends Fixed {
  _LiveFeed(this._list) : super(_list);

  List<TranscriptEvent> _list;

  @override
  EventLog get events => EventLog.of(_list);

  @override
  Timeline get timeline => buildTimeline(_list);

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

Widget _view(
  TranscriptSource feed, {
  required bool live,
  String agent = 'codex',
  bool desk = true,
  bool search = false,
  WeaveDyes? weave,
  ValueNotifier<StepTarget?>? stepTarget,
}) => Builder(
  builder: (context) {
    final child = ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Conversation(
        feed: feed,
        agent: agent,
        live: live,
        running: live,
        search: search,
        weave: weave,
        stepTarget: stepTarget,
        reply: (text, image) => MarkdownView(text, image: image),
        onMissing: (_) {},
      ),
    );
    return desk ? UiScale(touch: false, child: child) : child;
  },
);

void main() {
  testWidgets('Codex 思考與步驟頻繁交錯：合成單一段落、去重純標題、連續思考取最新標題、點擊展開長文並合併連續空行', (tester) async {
    await _desktop(tester);
    final longBody = [
      '**Analyzing query bottleneck**',
      '',
      '',
      '先核对 `billing_order_lines` 的慢查询执行计划，确认过滤条件在百万行下触发了全表扫描。',
      '',
      '',
      '',
      for (var i = 1; i <= 12; i++) '第 $i 条排查记录：核对租户分区与账期游标偏移量在边界月份下的索引选择率。',
    ].join('\n');

    final feed = Fixed([
      UserEvent(uuid: 'u1', at: _at(0), text: '优化账单导出耗时'),
      ThinkingEvent(at: _at(1), text: longBody, title: 'Analyzing query bottleneck', ms: 2400),
      ToolEvent(at: _at(3), id: 'c1', name: 'Read', summary: 'src/export/orders.ts'),
      ResultEvent(uuid: 'r1', at: _at(4), id: 'c1', ok: true, text: 'SELECT * FROM billing_order_lines'),
      // 連續兩段思考：合成一列並顯示最新標題「Designing composite index」
      ThinkingEvent(at: _at(5), text: '**Checking schema**\n\n表上目前只有主键。', title: 'Checking schema'),
      ThinkingEvent(
        at: _at(6),
        text: '**Designing composite index**\n\n需要包含 tenant_id 与 period。',
        title: 'Designing composite index',
      ),
      ToolEvent(at: _at(7), id: 'c2', name: 'Edit', summary: 'migrations/042_idx.sql'),
      ResultEvent(uuid: 'r2', at: _at(8), id: 'c2', ok: true, added: 4, removed: 0, text: 'CREATE INDEX ...'),
      // 只有粗體標題、沒有內文，且緊接著的命令已用同一句當說明：不再重複列一列思考
      ThinkingEvent(at: _at(9), text: '**Running migration tests**', title: 'Running migration tests'),
      ToolEvent(
        at: _at(10),
        id: 'c3',
        name: 'Bash',
        summary: 'npm test -- orders.test.ts',
        description: 'Running migration tests',
      ),
    ]);

    await withClock(Clock.fixed(_now.add(const Duration(seconds: 20))), () async {
      await tester.pumpWidget(wrap(_view(feed, live: true, desk: true), Brightness.light));
      await tester.pump(const Duration(milliseconds: 200));

      // 整輪只有一個展開的步驟面板，未被思考切成多段；類別統計只算 3 個工具步驟（读 1、改 1、运行 1）。
      expect(find.byType(TracePanel), findsOneWidget);
      expect(find.byType(TraceHead), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp(r'步骤：读 1、改 1、运行 1')), findsOneWidget);

      // 兩列保留的思考預設各佔一行（顯示粗體標題、不寫「思考」二字，讀屏保留「思考：」）；去重的「Running migration tests」只出現在命令組標題。
      expect(find.text('思考'), findsNothing);
      expect(find.bySemanticsLabel(RegExp(r'^思考：Analyzing query bottleneck')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp(r'^思考：Designing composite index')), findsOneWidget);
      expect(find.text('Analyzing query bottleneck'), findsOneWidget);
      expect(find.text('Designing composite index'), findsOneWidget);
      expect(find.text('Checking schema'), findsNothing);
      expect(find.text('正在执行 1 条命令'), findsOneWidget);
      expect(find.text('Running migration tests', findRichText: true), findsOneWidget);
      expect(find.textContaining('第 12 条排查记录', findRichText: true), findsNothing);

      // 點擊長思考展開全文：不截斷、不顯示二次「展开」，首行重複的獨立粗體標題不重複出現，且連續空行收斂為單一空行。
      await tester.tap(find.text('Analyzing query bottleneck'));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining('第 12 条排查记录', findRichText: true), findsOneWidget);
      expect(find.text('Analyzing query bottleneck'), findsOneWidget);
      expect(find.text('展开'), findsNothing);
      final md = tester.widget<MarkdownView>(find.byType(MarkdownView));
      expect(md.text.contains('\n\n\n'), isFalse);
      expect(md.compact, isTrue);
      expect(md.lineHeight, 1.45);
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('對話內搜尋命中收起命令組內的單條命令、緊接讀檔或思考時均自動展開並定位；手動點開與收起記憶不變', (tester) async {
    await _desktop(tester);
    final events = <TranscriptEvent>[
      UserEvent(uuid: 'u1', at: _at(0), text: '核对账单迁移'),
      ThinkingEvent(
        uuid: 'th1',
        at: _at(1),
        text: '**检查迁移脚本**\n\n确认复合索引包含 NEEDLE_THOUGHT_BODY 字段。',
        title: '检查迁移脚本',
        ms: 1500,
      ),
      ToolEvent(
        uuid: 't1',
        at: _at(2),
        id: 'cmd1',
        name: 'Bash',
        summary: 'psql -c "EXPLAIN NEEDLE_CMD_QUERY"',
        description: '验证执行计划',
      ),
      ResultEvent(uuid: 'r1', at: _at(3), id: 'cmd1', ok: true, text: 'Index Scan NEEDLE_CMD_OUTPUT'),
      ToolEvent(uuid: 't2', at: _at(4), id: 'rd1', name: 'Read', summary: 'src/db/needle_trailing_schema.sql'),
      ResultEvent(uuid: 'r2', at: _at(5), id: 'rd1', ok: true, text: 'CREATE INDEX idx_needle_read ON orders(id);'),
      ToolEvent(uuid: 't3', at: _at(6), id: 'ed1', name: 'Edit', summary: 'migrations/042_idx.sql'),
      ResultEvent(uuid: 'r3', at: _at(7), id: 'ed1', ok: true, added: 2, removed: 0, text: 'updated'),
      AssistantEvent(uuid: 'a1', at: _at(8), text: '已完成迁移核对。'),
      TurnEvent(at: _at(9), ms: 9000),
    ];

    await tester.pumpWidget(wrap(_view(Fixed(events), live: false, desk: true, search: true), Brightness.light));
    await tester.pumpAndSettle();

    // 已完成的一輪預設收起；手動點開步驟後，命令組（1 條命令＋緊接 1 個讀檔）預設收著，手動點開、再點收起都記住狀態。
    expect(find.byType(TracePanel), findsNothing);
    await tester.tap(traceButton());
    await tester.pumpAndSettle();
    expect(find.text('运行了 1 条命令'), findsOneWidget);
    expect(find.text('读 1'), findsOneWidget);
    expect(find.textContaining('needle_trailing_schema.sql', findRichText: true), findsNothing);

    await tester.tap(find.text('运行了 1 条命令'));
    await tester.pumpAndSettle();
    expect(find.textContaining('needle_trailing_schema.sql', findRichText: true), findsOneWidget);
    await tester.tap(find.text('运行了 1 条命令'));
    await tester.pumpAndSettle();
    expect(find.textContaining('needle_trailing_schema.sql', findRichText: true), findsNothing);

    // 把整輪重新收起後開啟對話內搜尋：分別搜尋組內命令、組內緊接讀檔內容、思考內文，皆能自動展開步驟與命令組／思考並定位。
    await tester.tap(traceButton());
    await tester.pumpAndSettle();
    expect(find.byType(TracePanel), findsNothing);

    await tester.tap(
      find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == '搜索对话').first,
    );
    await tester.pumpAndSettle();

    Future<void> searchFor(String query) async {
      await tester.enterText(find.byType(CupertinoTextField), query);
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
    }

    await searchFor('NEEDLE_CMD_OUTPUT');
    expect(find.byType(TracePanel), findsOneWidget);
    expect(find.textContaining('NEEDLE_CMD_OUTPUT', findRichText: true), findsWidgets);

    await searchFor('idx_needle_read');
    expect(find.byType(TracePanel), findsOneWidget);
    expect(find.textContaining('needle_trailing_schema.sql', findRichText: true), findsWidgets);
    expect(find.textContaining('idx_needle_read', findRichText: true), findsWidgets);

    await searchFor('NEEDLE_THOUGHT_BODY');
    expect(find.byType(TracePanel), findsOneWidget);
    expect(find.textContaining('NEEDLE_THOUGHT_BODY', findRichText: true), findsWidgets);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('中斷或額度用完沒有最後回答的一輪：結束後思考跟著步驟一起收成一行，不再攤在外面', (tester) async {
    await _desktop(tester);
    for (final ending in <TranscriptEvent>[
      NoticeEvent(at: _at(12), text: '已中断本轮对话'),
      ErrorEvent(at: _at(12), text: '当前模型额度已用完，请稍后重试'),
    ]) {
      final feed = Fixed([
        UserEvent(uuid: 'u1', at: _at(0), text: '检查慢查询并补齐测试'),
        ThinkingEvent(at: _at(1), text: '**Checking slow query**\n\n先阅读日志与配置。', title: 'Checking slow query'),
        ToolEvent(at: _at(2), id: 't1', name: 'Read', summary: 'src/query.ts'),
        ResultEvent(uuid: 'r1', at: _at(3), id: 't1', ok: true, text: 'ok'),
        ThinkingEvent(at: _at(4), text: '**Verifying fix**\n\n准备跑回归测试。', title: 'Verifying fix'),
        ToolEvent(at: _at(5), id: 't2', name: 'Bash', summary: 'npm test', description: '运行测试'),
        ResultEvent(uuid: 'r2', at: _at(6), id: 't2', ok: true, text: 'PASS'),
        ThinkingEvent(at: _at(7), text: '整理剩余边界情况。'),
        ending,
      ]);

      await tester.pumpWidget(wrap(_view(feed, live: false, desk: true), Brightness.light));
      await tester.pump(const Duration(milliseconds: 200));

      // 整段過程（含三段思考與兩個步驟）收成單一行摘要，沒有任何思考散落在外。
      expect(find.byType(TraceHead), findsOneWidget);
      expect(find.byType(TracePanel), findsNothing);
      expect(find.text('Checking slow query'), findsNothing);
      expect(find.text('Verifying fix'), findsNothing);
      expect(find.textContaining('整理剩余边界情况', findRichText: true), findsNothing);

      // 點開步驟行後，思考與步驟按原本順序在同一塊記錄中列出。
      await tester.tap(traceButton());
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(TracePanel), findsOneWidget);
      expect(find.text('Checking slow query'), findsOneWidget);
      expect(find.text('Verifying fix'), findsOneWidget);
      expect(find.text('整理剩余边界情况。'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('工作中從純思考併入第一個步驟，並持續新增思考與步驟：段落 key 固定不變、手動收起狀態保留', (tester) async {
    await _desktop(tester);
    final feed = _LiveFeed([
      UserEvent(uuid: 'u1', at: _at(0), text: '排查导出超时'),
      ThinkingEvent(
        uuid: 'th-open',
        at: _at(1),
        text: '**Inspecting export route**\n\n先看路由入口。',
        title: 'Inspecting export route',
      ),
    ]);
    addTearDown(feed.dispose);

    await withClock(Clock.fixed(_now.add(const Duration(seconds: 25))), () async {
      await tester.pumpWidget(wrap(_view(feed, live: true, desk: true), Brightness.light));
      await tester.pump(const Duration(milliseconds: 200));

      // 還沒有任何步驟時：維持原本的獨立思考塊顯示。
      final openingKey = feed.timeline.items[1].key;
      expect(feed.timeline.items[1], isA<ThoughtItem>());
      expect(find.byType(TracePanel), findsNothing);
      expect(find.textContaining('先看路由入口', findRichText: true), findsOneWidget);

      // 第一個步驟出現：原地併入同一段 StepsItem，key 與開頭思考完全相同。
      feed.appendAll([
        ToolEvent(uuid: 'tu-1', at: _at(3), id: 'c1', name: 'Read', summary: 'src/routes/export.ts'),
        ResultEvent(uuid: 'ru-1', at: _at(4), id: 'c1', ok: true, text: 'export route'),
      ]);
      await tester.pump(const Duration(milliseconds: 200));

      expect(feed.timeline.items.length, 2);
      expect(feed.timeline.items[1], isA<StepsItem>().having((s) => s.key, 'key', openingKey));
      expect(find.byType(TracePanel), findsOneWidget);
      expect(find.text('Inspecting export route'), findsOneWidget);

      // 使用者手動收起進行中的步驟後，陸續加入新思考與新步驟：key 不變且一直保持收起。
      await tester.tap(traceButton());
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(TracePanel), findsNothing);

      feed.appendAll([
        ThinkingEvent(
          uuid: 'th-2',
          at: _at(5),
          text: '**Checking database pool**\n\n核对连接池。',
          title: 'Checking database pool',
        ),
        ToolEvent(uuid: 'tu-2', at: _at(6), id: 'c2', name: 'Read', summary: 'src/config/db.ts'),
      ]);
      await tester.pump(const Duration(milliseconds: 200));

      expect(feed.timeline.items.length, 2);
      expect(feed.timeline.items[1], isA<StepsItem>().having((s) => s.key, 'key', openingKey));
      expect(find.byType(TracePanel), findsNothing);
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('織帶只算步驟不算思考；Claude Code／Antigravity 無粗體標題時取第一句；搜尋、跳步、分享與匯出均正常', (tester) async {
    await phone(tester);
    final dyes = WeaveDyes(dark: false, brand: 0x5E56DE, small: true);
    final stepTarget = ValueNotifier<StepTarget?>(null);
    addTearDown(stepTarget.dispose);

    // 只有 2 個工具步＋3 段思考：因思考不算步驟（未滿 3 步），不應畫出織帶。
    final twoStepsEvents = <TranscriptEvent>[
      UserEvent(uuid: 'u1', at: _at(0), text: '核对配置'),
      ThinkingEvent(uuid: 'h1', at: _at(1), text: '先检查环境变量解析逻辑。再看默认值处理。'),
      ToolEvent(uuid: 't1', at: _at(2), id: 'id1', name: 'Read', summary: 'lib/env.dart'),
      ResultEvent(uuid: 'r1', at: _at(3), id: 'id1', ok: true, text: 'env'),
      ThinkingEvent(uuid: 'h2', at: _at(4), text: '环境变量正常，接着确认超时常数 GOLDEN_TOKEN_NEEDLE 在不在。'),
      ToolEvent(uuid: 't2', at: _at(5), id: 'id2', name: 'Read', summary: 'lib/timeout.dart'),
      ResultEvent(uuid: 'r2', at: _at(6), id: 'id2', ok: true, text: 'timeout = 30'),
      ThinkingEvent(uuid: 'h3', at: _at(7), text: '全部确认完毕。'),
    ];
    expect(stitchesOf((buildTimeline(twoStepsEvents).items[1] as StepsItem).steps).length, 2);

    final feed = Fixed(twoStepsEvents);
    await tester.pumpWidget(
      wrap(
        _view(feed, live: false, agent: 'agy', desk: false, search: true, weave: dyes, stepTarget: stepTarget),
        Brightness.light,
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    // 未滿 3 個工具步不畫織帶，且停止後整段收起。
    expect(find.byType(YarnStrip), findsNothing);
    expect(find.byType(TracePanel), findsNothing);

    // 跳到某一步（stepTarget）：自動展開步驟並展開目標工具步。
    final stepsItem = feed.timeline.items[1] as StepsItem;
    final secondTool = stepsItem.steps.whereType<ToolStep>().last;
    stepTarget.value = (item: stepsItem.key, step: secondTool.key, serial: 1);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(TracePanel), findsOneWidget);
    // 無粗體標題的思考列只顯示第一句。
    expect(find.text('先检查环境变量解析逻辑。'), findsOneWidget);
    expect(find.textContaining('timeout = 30', findRichText: true), findsOneWidget);

    // 收起步驟後執行對話內搜尋：命中思考內文時自動展開步驟與該列思考並定位。
    await tester.tap(traceButton());
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(TracePanel), findsNothing);

    await tester.tap(
      find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == '搜索对话').first,
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(CupertinoTextField), 'GOLDEN_TOKEN_NEEDLE');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.byType(TracePanel), findsOneWidget);
    expect(find.textContaining('GOLDEN_TOKEN_NEEDLE', findRichText: true), findsWidgets);

    // 分享圖與複製／Markdown 匯出均包含合併後的思考與步驟且不拋錯。
    final exported = exportTurns(feed.timeline.items);
    expect(exported.length, 1);
    final card = cardTurn(exported.single, ImageParts.defaults.toggled(SharePart.process));
    expect(card, isNotNull);
    final md = toMarkdown(ExportMeta(title: '核对配置', agent: 'Antigravity', exportedAt: _at(20)), exported, steps: true);
    expect(md, contains('lib/env.dart'));
    expect(md, contains('思考'));
    await tester.pumpWidget(const SizedBox());
  });
}
