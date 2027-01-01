// 子代理的過程（pages/session/subagent_preview.dart，網頁端 SubagentPreview.tsx）：點對話裡子代理卡片的「查看过程」，
// 手機上從右側推入一頁（標題是子代理的說明），上面一行類型、狀態、工具次數、用時，下面是它的對話（跟主對話同一個
// 對話視圖，不放搜尋的圓鈕）；還在做時跟著更新（清單推來的狀態與工具次數、紀錄推來的新步驟、每秒的用時）；讀不到時
// 寫「读不到这个子代理的记录」；收起時取消登記。電腦上是置中的寬對話框。大小與位置照網頁端量到的（measure.mjs 的
// subproc 情境，手機 402×874、電腦 1280×860）；截圖跟網頁端的參考圖比。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart' show Session;
import 'package:tap_code/logic/inspector.dart' show InspectorTab, defaultView;
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/chat_search.dart' show ChatSearchBar;
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_trace.dart' show TraceHead;
import 'package:tap_code/pages/session/inspector.dart';
import 'package:tap_code/pages/session/subagent_preview.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart';
import 'golden_tones.dart';
import 'subagent_feed_test.dart' show FakeSession, FakeSpace, page, push, tool;

const _session = '6ee1c0ab-dcd5-4b36-bc47-16be0e34fb54';
String _path(String agent) => '/sessions/$_session/subagents/$agent/transcript';

ToolEvent _agentCall(String id, String summary, int at) =>
    ToolEvent(uuid: 'u$id', at: at, id: id, name: 'Agent', summary: summary, description: summary);

/// 主對話：照假的 CLI 收到「开子代理慢慢查」的樣子，一次開三個子代理。
List<TranscriptEvent> _main(int at) => [
  UserEvent(uuid: 'u0', at: at, text: '开子代理慢慢查'),
  _agentCall('toolu_peta', '查第 1 部分', at + 100),
  _agentCall('toolu_petb', '查第 2 部分', at + 100),
  _agentCall('toolu_petc', '查第 3 部分', at + 100),
];

Subagent _agent(
  String id,
  String description, {
  String state = 'running',
  int tools = 11,
  int? startedAt,
  int? updatedAt,
  String type = 'Explore',
  bool background = false,
  String? nickname,
}) => Subagent.fromJson({
  'id': id,
  'toolUseId': 'toolu_$id',
  'agentType': type,
  'description': description,
  'background': background,
  'tools': tools,
  'state': state,
  'startedAt': ?startedAt,
  'updatedAt': ?updatedAt,
  'nickname': ?nickname,
  'cli': 'claude',
});

/// 子代理的紀錄：照假的 CLI 寫的（先搜尋一次，之後每秒讀一次檔案，還沒有結果）。
List<Map<String, dynamic>> _steps(int at, int count) => [
  tool('peta-0', 'Grep', 'x', at),
  for (var i = 1; i < count; i++) tool('peta-$i', 'Read', 'a.ts', at + i * 1000),
];

/// 做完的子代理：收到的指示、三個工具與結果、最後交回的結果。
List<Map<String, dynamic>> _done(int at) => [
  {'kind': 'user', 'uuid': 'p0', 'at': at, 'text': '查第 1 部分的代码：找出 a.ts 里读取配置的地方，列出调用链。'},
  tool('d1', 'Grep', 'loadConfig', at + 1000),
  {'kind': 'result', 'id': 'd1', 'at': at + 1500, 'ok': true, 'text': 'src/a.ts:12'},
  tool('d2', 'Read', 'src/a.ts', at + 2000),
  {'kind': 'result', 'id': 'd2', 'at': at + 2600, 'ok': true, 'text': '…'},
  tool('d3', 'Read', 'src/config.ts', at + 3000),
  {'kind': 'result', 'id': 'd3', 'at': at + 3400, 'ok': true, 'text': '…'},
  {
    'kind': 'assistant',
    'uuid': 'r0',
    'at': at + 8000,
    'text': '第 1 部分查完了：\n\n- `a.ts` 第 12 行调用 `loadConfig()`\n- `config.ts` 读取 `~/.tap/config.json`',
  },
];

Widget _app(Widget home, Brightness brightness, {bool touch = true}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  // 跟 App 一樣：介面大小與配色包在 Navigator 外面，推進來的一頁、對話框也照它。
  builder: (context, child) => UiScale(
    touch: touch,
    child: TapThemeScope(
      brightness: brightness,
      child: DefaultTextStyle.merge(
        style: const TextStyle(fontFamily: testSans),
        child: child!,
      ),
    ),
  ),
  home: home,
);

/// 會話的對話（主對話）：點子代理卡片打開它的過程。
Widget _home(FakeSpace space, FakeSession session, List<String> missing) => Builder(
  builder: (context) => ColoredBox(
    color: TapTheme.colorsOf(context).bg,
    child: Conversation(
      feed: session,
      agent: 'claude',
      live: false,
      running: false,
      onMissing: missing.add,
      onSubagent: (agent) =>
          openSubagent(context, space: space, session: _session, agent: agent, list: session, onMissing: missing.add),
    ),
  ),
);

Future<void> _phone(WidgetTester tester) async {
  // 截圖是 1 倍（402×874），跟網頁端用縮放 1 量的參考圖比。
  tester.view.physicalSize = const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Finder _inPage(Finder finder) => find.descendant(of: find.byType(SubagentBody), matching: finder);

/// 上面那一行裡的（步驟與收尾列也寫著用時，只找頂部 meta 那一個 Wrap）。
Finder _inMeta(Finder finder) => find.descendant(of: _inPage(find.byType(Wrap)).first, matching: finder);

/// 準備好會話與後端：第一個子代理（peta）還在跑、用了 11 次工具、跑了 10 秒；第二個做完；第三個中斷。
({FakeSpace space, FakeSession session}) _setup({List<Map<String, dynamic>>? events, Subagent? first}) {
  final now = clock.now().millisecondsSinceEpoch;
  final space = FakeSpace();
  space.fake.pages[_path('peta')] = page(0, 3000, events ?? _steps(now - 10000, 11));
  final session = FakeSession(
    transcript: _main(now - 11000),
    agents: [
      first ?? _agent('peta', '查第 1 部分', startedAt: now - 10000),
      _agent('petb', '查第 2 部分', state: 'done', tools: 15, startedAt: now - 10000, updatedAt: now - 4000),
      _agent('petc', '查第 3 部分', state: 'stopped', tools: 3, startedAt: now - 10000, updatedAt: now - 9000),
    ],
  );
  return (space: space, session: session);
}

Future<void> _open(
  WidgetTester tester,
  FakeSpace space,
  FakeSession session,
  List<String> missing, {
  Brightness brightness = Brightness.light,
  bool touch = true,
  String card = '查第 1 部分',
}) async {
  await tester.pumpWidget(_app(_home(space, session, missing), brightness, touch: touch));
  await tester.pump(const Duration(milliseconds: 100));
  await tester.tap(find.bySemanticsLabel('查看子代理的过程：$card'));
  await _settle(tester);
}

/// 過程頁裡步驟那一行。
TraceHead _head(WidgetTester tester) => tester.widget<TraceHead>(_inPage(find.byType(TraceHead)));

void main() {
  testWidgets('從卡片開啟縮圖，增量更新後仍能讀原圖；回覆的檔案以子代理定位', (tester) async {
    await _phone(tester);
    final (:space, :session) = _setup(
      events: [
        {'kind': 'user', 'uuid': 'u1', 'text': '查看附件', 'images': 1},
        {'kind': 'assistant', 'uuid': 'r1', 'cwd': '/child', 'text': '[打开文件](output.png)'},
      ],
    );
    await _open(tester, space, session, []);
    final thumb = _inPage(find.bySemanticsLabel('查看图片'));
    for (var i = 0; i < 30 && _inPage(find.byType(Image)).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump();
    }
    space.deliver(
      push(
        page(3000, 3050, [
          {'kind': 'assistant', 'uuid': 'r2', 'text': '继续工作'},
        ]),
      ),
    );
    await _settle(tester);
    expect(_inPage(find.byType(Image)), findsWidgets);
    await tester.ensureVisible(thumb);
    await tester.tap(thumb);
    await _settle(tester);
    expect(space.fake.media, contains('${_path('peta')}/image?uuid=u1&index=0'));
    await tester.tap(find.byWidgetPredicate((w) => w is Semantics && w.properties.label == '关闭').last);
    await _settle(tester);
    final link = _inPage(find.textContaining('打开文件', findRichText: true)).first;
    await tester.ensureVisible(link);
    final box = tester.getRect(link);
    await tester.tapAt(Offset(box.left + 12, box.center.dy));
    await _settle(tester);
    expect(space.fake.posts.first.$2, {'path': 'output.png', 'uuid': 'r1', 'cwd': '/child'});
    expect(find.text('output.png'), findsWidgets);
    await tester.pumpWidget(const SizedBox());
  });
  for (final brightness in Brightness.values) {
    testWidgets('手機：子代理的過程那一頁（${brightness.name}）', (tester) async {
      await _phone(tester);
      final (:space, :session) = _setup();
      await _open(tester, space, session, [], brightness: brightness);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/subproc_${brightness.name}.png'));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('電腦：子代理的過程是置中的寬對話框（${brightness.name}）', (tester) async {
      // 你的話旁邊寫著幾點：時間固定，截圖才每次一樣。
      await withClock(Clock.fixed(DateTime(2026, 11, 12, 12, 0)), () async {
        await _desktop(tester);
        final (:space, :session) = _setup();
        await _open(tester, space, session, [], brightness: brightness, touch: false);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/subproc_desktop_${brightness.name}.png'),
        );
        await tester.pumpWidget(const SizedBox());
      });
    });
  }

  for (final brightness in lightOnly) {
    testWidgets('右側欄的「子代理」：那一行上 10、左右 16，對話區不縮、上面留 46（照網頁端 .agents-detail，${brightness.name}）', (tester) async {
      final now = clock.now().millisecondsSinceEpoch;
      // 跟網頁端量的同一個樣子（inspector-agent-open）：做完的 Explore，60 次工具、1m 0s；紀錄是幾個工具與最後的
      // 「已停止。」，收成一行「读 1　搜 1」。
      final (:space, :session) = _setup(
        events: [
          tool('d1', 'Grep', 'loadConfig', now - 60000),
          {'kind': 'result', 'id': 'd1', 'at': now - 59000, 'ok': true, 'text': 'src/a.ts:12'},
          tool('d2', 'Read', 'src/a.ts', now - 58000),
          {'kind': 'result', 'id': 'd2', 'at': now - 57000, 'ok': true, 'text': '…'},
          {'kind': 'assistant', 'uuid': 'r0', 'at': now - 1000, 'text': '已停止。'},
        ],
        first: _agent('peta', '查第 1 部分', state: 'done', tools: 60, startedAt: now - 60000, updatedAt: now),
      );
      final view = ValueNotifier(defaultView.patch(tab: InspectorTab.agents, agent: 'peta'));
      final data = InspectorData(
        space: space,
        session: Session.fromJson({
          'id': _session,
          'projectId': 'p1',
          'title': '子代理示例',
          'agent': 'claude',
          'createdAt': now - 120000,
          'status': 'running',
        }),
        onMissing: (_) {},
        feed: session,
        available: true,
      );
      // 步驟那一行裡也有 Wrap：說明那一行排在最前面。
      Rect meta() => tester.getRect(_inPage(find.byType(Wrap)).first);
      Rect chat() => tester.getRect(_inPage(find.byType(Conversation)));
      Rect text(String value) => tester.getRect(_inPage(find.text(value, findRichText: true)).first);

      // 手機（網頁端 402 寬：上面一列 58 高；那一行從 (17, 68) 起，對話區從 93.8 起、撐滿；步驟那一行在它
      // 下面 9，「已停止。」再隔 5，左右留 22）。
      await _phone(tester);
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => ColoredBox(
              color: TapTheme.colorsOf(context).bg,
              child: Inspector(data: data, view: view, sheet: true, onClose: () {}),
            ),
          ),
          brightness,
        ),
      );
      await _settle(tester);
      // 這裡沒有推入那一頁左邊的 1 像素框線（網頁端的 x 減 1）。
      expect([meta().left, meta().top], [16, 68]);
      expect(chat().left, 0);
      expect(chat().right, 402);
      expect(chat().top, closeTo(68 + 17.83 + 8 + 1, 0.3));
      // C3：子代理對話沒有頂部搜尋圓鈕（search: false），清單頂部留白改為 14（不再白留 46），
      // 排第一的步驟那一行往上挪 5，從 chat.top + 9 開始；左緣跟正文對齊。
      Rect fold() => tester.getRect(_inPage(find.byType(TraceHead)));
      final foldPhone = fold();
      expect(foldPhone.top - chat().top, closeTo(9, 1));
      expect(text('读 1　搜 1').left, 39);
      expect(text('已停止。').top - foldPhone.bottom, closeTo(5, 1));
      expect(text('已停止。').left, 22);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/inspector_agent_${brightness.name}.png'));
      await tester.pumpWidget(const SizedBox());

      // 電腦（畫面上就是網頁端的 CSS 像素：「全部子代理」那一列 38 高，它下面那一行從 (16, 10) 起、19 高，對話區從 38 起；
      // 無搜尋圓鈕時捲動區上面留 14，比舊版 46 少 32px，左右留 34：有底色的幾塊往外多出 16）。
      await _desktop(tester);
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => ColoredBox(
              color: TapTheme.colorsOf(context).bg,
              child: Align(
                alignment: Alignment.centerRight,
                child: InspectorPanel(data: data, view: view, room: 1008, floating: false, onClose: () {}),
              ),
            ),
          ),
          brightness,
          touch: false,
        ),
      );
      await _settle(tester);
      final body = tester.getRect(find.byType(SubagentBody));
      expect(meta().left - body.left, closeTo(16, 0.3));
      expect(meta().top - body.top, closeTo(10, 0.3));
      expect(chat().top - body.top, closeTo(175 - 137, 0.6));
      expect(chat().left, body.left);
      expect(fold().top - chat().top, closeTo(9, 1));
      expect(text('已停止。').top - fold().bottom, closeTo(7, 1));
      expect(text('已停止。').left - body.left, closeTo(34, 0.3));
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/inspector_agent_desktop_${brightness.name}.png'),
      );
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('手機：做完的子代理（收到的指示、工具與結果、交回的結果）', (tester) async {
    await _phone(tester);
    await withClock(Clock.fixed(DateTime(2026, 11, 12, 12, 0)), () async {
      final now = clock.now().millisecondsSinceEpoch;
      final (:space, :session) = _setup(
        events: _done(now - 12000),
        first: _agent('peta', '查第 1 部分', state: 'done', tools: 3, startedAt: now - 12000, updatedAt: now - 4000),
      );
      await _open(tester, space, session, []);
      expect(_inMeta(find.text('完成')), findsOneWidget);
      expect(_inMeta(find.text('3 次工具')), findsOneWidget);
      expect(_inMeta(find.text('8s')), findsOneWidget);
      expect(_inPage(find.text('查第 1 部分的代码：找出 a.ts 里读取配置的地方，列出调用链。')), findsOneWidget);
      // 做完了：沒有工作中的膠囊。
      expect(_inPage(find.byType(LivePill)), findsNothing);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/subproc_done_light.png'));
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('手機：從右側推入一頁，標題是說明；那一行與對話區的位置照網頁端', (tester) async {
    await _phone(tester);
    final (:space, :session) = _setup();
    final missing = <String>[];
    await _open(tester, space, session, missing);
    expect(missing, isEmpty);
    // 讀了這個子代理的紀錄，向事件連線登記看它（帶游標）。
    expect(space.fake.asked, [_path('peta')]);
    expect(space.sent, [
      {'type': 'follow', 'id': _session, 'agent': 'peta', 'cursor': 3000},
    ]);
    // 網頁端：標題 13.9286、600，在上面一列（52 高）的正中間（返回鍵 6 起、右邊留 8：中線在 200）。
    final title = tester.getRect(find.text('查第 1 部分').last);
    expect(title.center.dx, closeTo(200, 0.5));
    expect(title.center.dy, closeTo(15.1 + 20.9 / 2, 0.5));
    // 那一行：從 (20, 52) 起，機器人圖示 14 見方；類型從 44 起（圖示 14、間隔 10）；高 17.8（狀態膠囊撐的：字的行高
    // 15.8 加上下各 1）。Flutter 的字行高取整數像素（15.8 畫成 16），這一行高 18，下面的對話區跟著晚 0.2 開始。
    final row = tester.getRect(_inPage(find.byType(Wrap)));
    expect([row.left, row.top], [20, 52]);
    expect(row.height, closeTo(17.83, 0.2));
    final bot = tester.getRect(_inMeta(find.byType(TapIconView)));
    expect([bot.left, bot.width, bot.height], [20, 14, 14]);
    expect(bot.center.dy, closeTo(row.center.dy, 0.01));
    expect(tester.getTopLeft(_inMeta(find.text('Explore'))).dx, 44);
    expect(_inMeta(find.text('11 次工具')), findsOneWidget);
    expect(_inMeta(find.text('10s')), findsOneWidget);
    // 對話區：上緣一條接縫，左右各縮 4，從 77.8 到畫面底部。
    final chat = tester.getRect(_inPage(find.byType(Conversation)));
    expect(chat.left, 4);
    expect(chat.right, 398);
    expect(chat.top, closeTo(77.83 + 1, 0.2));
    expect(chat.bottom, 874);
    // 它的對話：11 個步驟（還在跑：自動展開最近 5 列加「前面 6 步」、工具轉圈），工作中的膠囊；不放搜尋的圓鈕。
    expect(_head(tester).tip, '11 个步骤');
    expect(_head(tester).open, isTrue);
    expect(_inPage(find.text('前面 6 步')), findsOneWidget);
    expect(_inPage(find.text('a.ts')), findsNWidgets(5));
    expect(_inPage(find.byType(LivePill)), findsOneWidget);
    expect(_inPage(find.bySemanticsLabel('搜索对话')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('還在做時跟著更新：用時每秒走、推來的新步驟接上、清單推來的狀態與工具次數', (tester) async {
    await _phone(tester);
    final (:space, :session) = _setup();
    await _open(tester, space, session, []);
    expect(_inMeta(find.text('10s')), findsOneWidget);
    // 每秒重畫一次，照畫的那一刻算（四捨五入到秒）。
    final started = session.subagents.first.startedAt!;
    String shown() => duration(clock.now().millisecondsSinceEpoch - started);
    await tester.pump(const Duration(seconds: 1));
    expect(shown(), isNot('10s'));
    expect(_inMeta(find.text(shown())), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(_inMeta(find.text(shown())), findsOneWidget);
    // 紀錄寫進新的一段：推來接在後面。
    space.deliver(push(page(3000, 3200, [tool('peta-11', 'Read', 'b.ts', clock.now().millisecondsSinceEpoch)])));
    await tester.pump();
    expect(_head(tester).tip, '12 个步骤');
    expect(_head(tester).open, isTrue);
    expect(_inPage(find.text('b.ts')), findsOneWidget);
    // 清單：用了 12 次工具，接著做完。
    final now = clock.now().millisecondsSinceEpoch;
    session.subagents = [_agent('peta', '查第 1 部分', tools: 12, startedAt: now - 11000), ...session.subagents.skip(1)];
    await tester.pump();
    expect(_inMeta(find.text('12 次工具')), findsOneWidget);
    session.subagents = [
      _agent('peta', '查第 1 部分', state: 'done', tools: 12, startedAt: now - 11000, updatedAt: now - 1000),
      ...session.subagents.skip(1),
    ];
    await _settle(tester);
    expect(_inMeta(find.text('完成')), findsOneWidget);
    expect(_inMeta(find.text('10s')), findsOneWidget);
    // 做完了：工作中的膠囊收起、用時不再走。
    expect(_inPage(find.byType(LivePill)), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    expect(_inMeta(find.text('10s')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('讀不到這個子代理的紀錄；讀到之前寫「正在读取对话记录…」', (tester) async {
    await _phone(tester);
    final (:space, :session) = _setup();
    space.fake.pages.clear();
    await _open(tester, space, session, []);
    expect(_inPage(find.text('读不到这个子代理的记录')), findsOneWidget);
    // `.subagent-empty`：上面留 40、置中。
    final empty = tester.getRect(_inPage(find.text('读不到这个子代理的记录')));
    expect(empty.top, closeTo(77.83 + 1 + 40, 0.2));
    expect(empty.center.dx, closeTo(201, 0.5));
    await tester.pumpWidget(const SizedBox());

    final slow = _setup();
    slow.space.fake.hold = Completer<void>();
    await _open(tester, slow.space, slow.session, []);
    expect(_inPage(find.text('正在读取对话记录…')), findsOneWidget);
    slow.space.fake.hold!.complete();
    await tester.pump();
    expect(_head(tester).tip, '11 个步骤');
    expect(_head(tester).open, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('標題：沒有說明時寫「子代理」；在背景跑的寫「后台」，Codex 取了名字的寫「名字 · 類型」', (tester) async {
    await _phone(tester);
    final (:space, :session) = _setup(
      // 不知道何時開始的：用時是 0，不寫。
      first: _agent('peta', '', background: true, nickname: 'Heisenberg', type: 'default'),
    );
    await _open(tester, space, session, [], card: '查第 1 部分');
    expect(find.text('子代理'), findsOneWidget);
    expect(_inMeta(find.text('Heisenberg · 通用')), findsOneWidget);
    expect(_inMeta(find.text('后台')), findsOneWidget);
    // 不到一秒不寫用時：「11 次工具」後面直接是「后台」（隔 10）。
    final tools = tester.getRect(_inMeta(find.text('11 次工具')));
    expect(tester.getTopLeft(_inMeta(find.text('后台'))).dx, closeTo(tools.right + 10, 0.01));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('返回、往右滑收起那一頁，取消登記；沒給 onSubagent 時點卡片先提示', (tester) async {
    await _phone(tester);
    final (:space, :session) = _setup();
    await _open(tester, space, session, []);
    await tester.tap(find.bySemanticsLabel('返回'));
    await _settle(tester);
    expect(find.byType(SubagentBody), findsNothing);
    expect(space.sent.last, {'type': 'unfollow', 'id': _session, 'agent': 'peta'});
    expect(space.heard, isEmpty);
    // 再開第二個（做完的）：往右滑收起。
    await tester.tap(find.bySemanticsLabel('查看子代理的过程：查第 2 部分'));
    await _settle(tester);
    expect(find.text('查第 2 部分'), findsWidgets);
    expect(_inMeta(find.text('完成')), findsOneWidget);
    expect(space.fake.asked.last, _path('petb'));
    await tester.timedDragFrom(const Offset(100, 400), const Offset(200, 0), const Duration(milliseconds: 600));
    await _settle(tester);
    expect(find.byType(SubagentBody), findsNothing);
    expect(space.sent.last, {'type': 'unfollow', 'id': _session, 'agent': 'petb'});
    await tester.pumpWidget(const SizedBox());

    // 沒給 onSubagent（沒有接上後端的地方）：照舊提示還沒做。
    final missing = <String>[];
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => Conversation(feed: session, agent: 'claude', live: false, onMissing: missing.add),
        ),
        Brightness.light,
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.bySemanticsLabel('查看子代理的过程：查第 1 部分'));
    expect(missing, ['子代理的过程']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('電腦：對話框 760×760 置中，標題在左、右邊關閉鍵；那一行與對話區的位置照網頁端；Esc、點遮罩、關閉鍵收起', (tester) async {
    await _desktop(tester);
    final (:space, :session) = _setup();
    await _open(tester, space, session, [], touch: false);
    // 網頁端：對話框 (260, 50) 760×760；標題列 54 高、標題從 281 起；關閉鍵 32 見方在 (977, 61.5)。
    final dialog = tester.getRect(find.ancestor(of: find.byType(SubagentBody), matching: find.byType(ClipRRect)).first);
    expect(dialog.left, closeTo(261, 0.5));
    expect(dialog.top, closeTo(51, 0.5));
    expect(dialog.width, closeTo(758, 0.5));
    expect(dialog.height, closeTo(758, 0.5));
    final title = tester.getRect(find.text('查第 1 部分').last);
    expect(title.left, closeTo(281, 0.5));
    expect(title.center.dy, closeTo(66.3 + 22.5 / 2, 0.6));
    final close = tester.getRect(find.bySemanticsLabel('关闭'));
    expect([close.left, close.top, close.width, close.height].map((v) => v.toStringAsFixed(1)), [
      '977.0',
      '61.5',
      '32.0',
      '32.0',
    ]);
    // 那一行從 (281, 105) 起；對話區從 132 到 809，佔滿對話框的寬。
    final meta = tester.getRect(_inPage(find.byType(Wrap)));
    expect(meta.left, closeTo(281, 0.5));
    expect(meta.top, closeTo(105, 0.5));
    expect(meta.height, closeTo(19.2, 0.3));
    final chat = tester.getRect(_inPage(find.byType(Conversation)));
    expect([chat.left, chat.right], [closeTo(261, 0.5), closeTo(1019, 0.5)]);
    expect(chat.top, closeTo(133, 0.5));
    expect(chat.bottom, closeTo(809, 0.5));
    // Esc 收起。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _settle(tester);
    expect(find.byType(SubagentBody), findsNothing);
    expect(space.sent.last, {'type': 'unfollow', 'id': _session, 'agent': 'peta'});
    // 點對話框裡面不收起；點遮罩收起。
    await tester.tap(find.bySemanticsLabel('查看子代理的过程：查第 1 部分'));
    await _settle(tester);
    await tester.tapAt(const Offset(600, 300));
    await _settle(tester);
    expect(find.byType(SubagentBody), findsOneWidget);
    await tester.tapAt(const Offset(100, 400));
    await _settle(tester);
    expect(find.byType(SubagentBody), findsNothing);
    // 關閉鍵收起。
    await tester.tap(find.bySemanticsLabel('查看子代理的过程：查第 1 部分'));
    await _settle(tester);
    await tester.tap(find.bySemanticsLabel('关闭'));
    await _settle(tester);
    expect(find.byType(SubagentBody), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('電腦：剛打開的 350 毫秒內點遮罩不收起；對話框開著時 Ctrl+F 不打開底下對話的搜尋', (tester) async {
    await _desktop(tester);
    final (:space, :session) = _setup();
    await tester.pumpWidget(_app(_home(space, session, []), Brightness.light, touch: false));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.bySemanticsLabel('查看子代理的过程：查第 1 部分'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(const Offset(100, 400));
    await _settle(tester);
    expect(find.byType(SubagentBody), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.byType(ChatSearchBar), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
