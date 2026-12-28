// 「互动式卡片」插件（`app/lib/plugins/ui_cards/`）元件渲染、插件即時開關、舊內核相容、草稿連動、
// `@Set`／`@Reset` 卡片狀態、串流與虛擬清單滾動狀態保留及分享圖片匯出測試。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/chat_find.dart' show foldText;
import 'package:tap_code/logic/chat_image.dart' show ImageParts;
import 'package:tap_code/logic/export_chat.dart' show ExportMeta, ExportTurn, ReplyBlock;
import 'package:tap_code/pages/session/share_card.dart' show renderShareImage;
import 'package:tap_code/plugins/host.dart' show PluginHost, applyPlugins, dartPlugins;
import 'package:tap_code/plugins/ui_cards/ui_cards.dart';
import 'package:tap_code/state/plugins.dart' show pluginStoreOf;
import 'package:tap_code/state/ui_card_draft.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/charts/bar_list.dart' show RankedBarList, StackedBar;
import 'package:tap_code/ui/charts/column_chart.dart' show BucketColumnChart;
import 'package:tap_code/ui/charts/line_chart.dart' show TrendLineChart;
import 'package:tap_code/ui/find.dart';
import 'package:tap_code/ui/markdown.dart'
    show MarkdownPlainTable, MarkdownTableMemory, MarkdownTableScope, MarkdownView, markdownFindCount;
import 'package:tap_code/ui/markdown_plugins.dart';
import 'package:tap_code/ui/ui_scale.dart';

import '../plugins_fixture.dart' show defaultPluginList;

Widget _host(
  Widget child, {
  bool dark = false,
  bool touch = false,
  UiCardDraftController? draft,
  bool canInput = true,
  bool blockDraftScope = false,
  bool scroll = true,
}) {
  final colors = dark ? TapColors.dark : TapColors.light;
  final shadows = dark ? TapShadows.dark : TapShadows.light;
  Widget body = Padding(padding: const EdgeInsets.all(16), child: child);
  if (blockDraftScope) {
    body = UiCardDraftScope.none(child: body);
  } else if (draft != null) {
    body = UiCardDraftScope(controller: draft, canInput: canInput, child: body);
  }
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    builder: (context, appChild) => TapTheme(
      colors: colors,
      shadows: shadows,
      dark: dark,
      child: UiScale(
        touch: touch,
        child: ColoredBox(color: colors.bg, child: appChild),
      ),
    ),
    home: Scaffold(
      backgroundColor: colors.bg,
      body: scroll ? SingleChildScrollView(child: body) : body,
    ),
  );
}

Future<void> _setViewport(WidgetTester tester, Size size) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

class _FakePluginApi extends Api {
  _FakePluginApi(this.pluginsResponse) : super('http://fake');
  Map<String, Object?> pluginsResponse;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => pluginsResponse as T;
}

void main() {
  setUp(() {
    clearOpenUiCardCaches();
  });

  tearDown(() {
    PluginHost.shared.reset();
    clearOpenUiCardCaches();
    markdownPlugins.value = const MarkdownPlugins();
  });

  testWidgets('插件開關與舊內核相容：停用時顯示程式碼區塊，啟用後即時畫成卡片（openui 與 openui-lang 皆認，裸文字不認）', (tester) async {
    await _setViewport(tester, const Size(1280, 860));
    expect(dartPlugins.contains('ui-cards'), isTrue);

    // 舊內核的 `/plugins` 清單沒有 `ui-cards` 時，用戶端正常運作且預設關閉卡片渲染。
    final legacyApi = _FakePluginApi(defaultPluginList());
    final legacyStore = pluginStoreOf(legacyApi);
    await legacyStore.refresh();
    applyPlugins((id) => legacyStore.active(id) ?? false);
    expect(markdownPlugins.value.blocks.containsKey('openui'), isFalse);

    const reply = '''
裸文字不会被当成卡片：
root = Card([CardHeader("裸文字卡片")])

```openui-lang
root = Card([CardHeader("插件启用后的卡片标题", "副标题说明")])
```

```openui
root = Card([TextContent("短标签围栏同样支持")])
```
''';

    final textCtrl = TextEditingController();
    final draft = UiCardDraftController(textController: textCtrl);
    addTearDown(() {
      draft.dispose();
      textCtrl.dispose();
    });

    await tester.pumpWidget(_host(const MarkdownView(reply, codeBlockTools: true), draft: draft));
    await tester.pump();

    // 停用時：看到原始碼 `CardHeader("插件启用后的卡片标题"`，沒有 `源码` 切換鈕。
    expect(find.textContaining('CardHeader("插件启用后的卡片标题"', findRichText: true), findsOneWidget);
    expect(find.text('源码'), findsNothing);

    // 在「设置 → 插件」啟用 `ui-cards`：無需重新整理，既有對話立即變成卡片。
    applyPlugins((id) => id == 'ui-cards');
    await tester.pump();

    expect(find.text('插件启用后的卡片标题'), findsOneWidget);
    expect(find.text('短标签围栏同样支持'), findsOneWidget);
    expect(find.text('源码'), findsNWidgets(2));
    expect(find.textContaining('root = Card([CardHeader("裸文字卡片")])', findRichText: true), findsOneWidget);

    // 再次停用插件：立即退回普通程式碼區塊。
    applyPlugins((_) => false);
    await tester.pump();
    expect(find.text('源码'), findsNothing);
    expect(find.textContaining('CardHeader("插件启用后的卡片标题"', findRichText: true), findsOneWidget);
  });

  testWidgets('全套支援元件渲染：純文字防注入、表格與圖表直接復用內建元件、PieChart 轉表格且讀屏可念出數值', (tester) async {
    await _setViewport(tester, const Size(1280, 900));
    applyPlugins((id) => id == 'ui-cards');
    final buildSummary = File('test/fixtures/ui_cards/build_summary.oui').readAsStringSync();
    final monthlyMetrics = File('test/fixtures/ui_cards/monthly_metrics.oui').readAsStringSync();
    final stepsSections = File('test/fixtures/ui_cards/steps_and_sections.oui').readAsStringSync();

    final md =
        '''
```openui-lang
$buildSummary
```

```openui-lang
$monthlyMetrics
```

```openui-lang
$stepsSections
```

```openui
root = Card([TextContent("<script>alert(1)</script> **纯文本不解析** [链接](https://example.com)")])
```
''';

    final textCtrl = TextEditingController();
    final draft = UiCardDraftController(textController: textCtrl);
    addTearDown(() {
      draft.dispose();
      textCtrl.dispose();
    });

    await tester.pumpWidget(_host(MarkdownView(md, codeBlockTools: true), draft: draft));
    await tester.pump();

    expect(find.byType(MarkdownPlainTable), findsWidgets);
    expect(find.byType(StackedBar), findsOneWidget);
    expect(find.byType(TrendLineChart), findsOneWidget);
    expect(find.byType(RankedBarList), findsOneWidget);

    // 讀屏標籤與前值呈現：指標統一為第一行「數值＋變化」、第二行「名稱 · 此前 …」（不使用刪除線），折線圖只留單列讀數不重覆圖例
    expect(find.bySemanticsLabel(RegExp(r'99\.94%.*本月可用率 · 此前 99\.81%')), findsOneWidget);
    expect(find.text('本月可用率 · 此前 99.81%'), findsOneWidget);
    expect(
      find.descendant(of: find.byType(TrendLineChart), matching: find.bySemanticsLabel(RegExp(r'^毫秒 \(ms\)'))),
      findsOneWidget,
    );

    // 文字只當純文字：HTML 與 Markdown 語法原樣顯示
    expect(find.text('<script>alert(1)</script> **纯文本不解析** [链接](https://example.com)'), findsOneWidget);

    // 切換標籤頁到「月请求量 (万)」→ 顯示 BucketColumnChart；切換到「渠道占比」→ PieChart 轉為表格顯示
    await tester.tap(find.text('月请求量 (万)'));
    await tester.pump();
    expect(find.byType(BucketColumnChart), findsOneWidget);

    await tester.tap(find.text('渠道占比'));
    await tester.pump();
    expect(find.text('桌面客户端', findRichText: true), findsOneWidget);
    expect(find.text('58%', findRichText: true), findsOneWidget);

    // `@Set` 與 `@Reset` 只改卡片內狀態，不碰輸入框；`@OpenUrl` 按鈕不顯示
    expect(find.text('打开外部链接'), findsNothing);
    expect(find.text('当前显示：全部检查项'), findsOneWidget);
    await tester.tap(find.text('只看高优'));
    await tester.pump();
    expect(find.text('当前显示：仅高优项'), findsOneWidget);
    expect(textCtrl.text, isEmpty);

    await tester.tap(find.text('恢复全部'));
    await tester.pump();
    expect(find.text('当前显示：全部检查项'), findsOneWidget);
  });

  testWidgets('橫向多卡 Stack：電腦端三欄等高並排，手機窄屏（390 寬）自動轉為單列縱向堆疊且無水平溢出', (tester) async {
    applyPlugins((id) => id == 'ui-cards');
    final plans = File('test/fixtures/ui_cards/plans_compare.oui').readAsStringSync();
    final md = '```openui-lang\n$plans\n```';

    final textCtrl = TextEditingController();
    final draft = UiCardDraftController(textController: textCtrl);
    addTearDown(() {
      draft.dispose();
      textCtrl.dispose();
    });

    await _setViewport(tester, const Size(1280, 860));
    await tester.pumpWidget(_host(MarkdownView(md, codeBlockTools: true), draft: draft));
    await tester.pump();

    final desktopA = tester.getTopLeft(find.text('方案一：SQLite FTS5'));
    final desktopB = tester.getTopLeft(find.text('方案二：本地向量索引'));
    final desktopC = tester.getTopLeft(find.text('方案三：按需流式扫描'));
    expect((desktopA.dy - desktopB.dy).abs(), lessThan(2.0));
    expect((desktopB.dy - desktopC.dy).abs(), lessThan(2.0));
    expect(desktopB.dx, greaterThan(desktopA.dx + 200));
    expect(desktopC.dx, greaterThan(desktopB.dx + 200));

    // 三張並排方案卡的底部「选择这个」按鈕必須對齊在同一條水平線上
    final btnFinders = find.text('选择这个');
    expect(btnFinders, findsNWidgets(3));
    final btnYs = [for (var i = 0; i < 3; i++) tester.getTopLeft(btnFinders.at(i)).dy];
    expect((btnYs[0] - btnYs[1]).abs(), lessThan(0.5));
    expect((btnYs[1] - btnYs[2]).abs(), lessThan(0.5));

    // 手機窄屏（390×844）：三張卡片自動改為單列縱向堆疊
    await _setViewport(tester, const Size(390, 844));
    await tester.pumpWidget(_host(MarkdownView(md, codeBlockTools: true), touch: true));
    await tester.pump();

    final mobileA = tester.getTopLeft(find.text('方案一：SQLite FTS5'));
    final mobileB = tester.getTopLeft(find.text('方案二：本地向量索引'));
    final mobileC = tester.getTopLeft(find.text('方案三：按需流式扫描'));
    expect((mobileA.dx - mobileB.dx).abs(), lessThan(2.0));
    expect(mobileB.dy, greaterThan(mobileA.dy + 80));
    expect(mobileC.dy, greaterThan(mobileB.dy + 80));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Button／FollowUpBlock 草稿連動：填入並聚焦、未改動可替換、手動修改後換行附加、無會話與分享圖片不顯示按鈕', (tester) async {
    await _setViewport(tester, const Size(1280, 860));
    applyPlugins((id) => id == 'ui-cards');
    final plans = File('test/fixtures/ui_cards/plans_compare.oui').readAsStringSync();
    final md = '```openui-lang\n$plans\n```';

    final textCtrl = TextEditingController();
    var focusCount = 0;
    final draft = UiCardDraftController(textController: textCtrl, onFocus: () => focusCount++);
    addTearDown(() {
      draft.dispose();
      textCtrl.dispose();
    });

    await tester.pumpWidget(_host(MarkdownView(md, codeBlockTools: true), draft: draft));
    await tester.pump();

    expect(find.text('选择这个'), findsNWidgets(3));

    // 點第 1 顆按鈕 → 填入草稿並聚焦，該按鈕變成「已填入输入框」
    await tester.tap(find.text('选择这个').first);
    await tester.pump();
    expect(textCtrl.text, '采用方案一：SQLite FTS5 内置全文检索，请给出表结构与迁移步骤');
    expect(focusCount, 1);
    expect(find.text('已填入输入框'), findsOneWidget);

    // 尚未手動修改草稿，再點第 2 顆按鈕 → 直接替換草稿
    await tester.tap(find.text('选择这个').first);
    await tester.pump();
    expect(textCtrl.text, '采用方案二：本地向量与关键字混合检索，请评估内存开销');

    // 使用者手動修改草稿 → 已選狀態自動清除；再點另一顆按鈕 → 換行附加在末尾，絕不覆蓋手寫內容
    textCtrl.text = '请结合我们的 6 GB 内存限制评估：';
    await tester.pump();
    expect(find.text('已填入输入框'), findsNothing);

    await tester.tap(find.text('选择这个').last);
    await tester.pump();
    expect(textCtrl.text, '请结合我们的 6 GB 内存限制评估：\n采用方案三：按需流式扫描，请加上超时与并发限制');

    // 無會話處（檔案預覽無 UiCardDraftScope，或等待提問卡 UiCardDraftScope.none）：不顯示填入按鈕
    await tester.pumpWidget(_host(MarkdownView(md)));
    await tester.pump();
    expect(find.text('选择这个'), findsNothing);

    await tester.pumpWidget(_host(MarkdownView(md), draft: draft, blockDraftScope: true));
    await tester.pump();
    expect(find.text('选择这个'), findsNothing);

    // 「复制为图片」（renderShareImage 離屏繪製）：正常輸出 PNG 且無按鈕
    final rendered = await tester.runAsync(
      () => renderShareImage(
        meta: const ExportMeta(title: '方案评估', agent: 'Claude Code', project: '示例项目', exportedAt: 1798473600000),
        turns: [
          ExportTurn(
            prompt: (text: '对比三种检索方案', at: null, images: null, uuid: null),
            blocks: [ReplyBlock(md)..last = true],
          ),
        ],
        parts: ImageParts.defaults,
        theme: const TapTheme(
          colors: TapColors.light,
          shadows: TapShadows.light,
          dark: false,
          child: SizedBox.shrink(),
        ),
      ),
    );
    expect(rendered, isNotNull);
    expect(rendered!.png.length, greaterThan(1000));
    rendered.dispose();
  });

  testWidgets('串流更新、源碼切換與虛擬清單滾出畫面再返回皆保留 Tabs 與 Accordion 狀態', (tester) async {
    await _setViewport(tester, const Size(1280, 860));
    applyPlugins((id) => id == 'ui-cards');
    const chunk1 = '''
```openui-lang
root = Card([CardHeader("流式状态保留"), tabs, acc, tailSlot])
tabs = Tabs([TabItem("a", "概览标签", [TextContent("概览页内容")]), TabItem("b", "明细标签", [TextContent("明细页内容")])])
acc = Accordion([AccordionItem("sec1", "展开查看配置详情", [TextContent("配置项 alpha = 1")])])
''';
    const fullReply =
        '''
$chunk1
tailSlot = TextContent("尾部流式补齐完成")
```
''';

    final textCtrl = TextEditingController();
    final draft = UiCardDraftController(textController: textCtrl);
    addTearDown(() {
      draft.dispose();
      textCtrl.dispose();
    });

    final tableMemory = MarkdownTableMemory();

    // 1) 這一則仍在流式輸出（MarkdownTableScope.streaming == true）：顯示「生成中…」與虛線「等待后续内容…」，不寫不完整提示
    await tester.pumpWidget(
      _host(
        MarkdownTableScope(
          memory: tableMemory,
          block: 'turn-stream-1',
          streaming: true,
          child: const FindBlockScope(block: 'turn-stream-1', child: MarkdownView(chunk1, codeBlockTools: true)),
        ),
        draft: draft,
      ),
    );
    await tester.pump();

    expect(find.text('生成中…'), findsOneWidget);
    expect(find.text('等待后续内容…'), findsOneWidget);
    expect(find.text('内容不完整，部分组件未输出'), findsNothing);
    expect(find.text('概览页内容'), findsOneWidget);

    // 串流進行中切換到「明细标签」並展開 Accordion
    await tester.tap(find.text('明细标签'));
    await tester.pump();
    expect(find.text('明细页内容'), findsOneWidget);

    await tester.tap(find.text('展开查看配置详情'));
    await tester.pump();
    expect(find.text('配置项 alpha = 1'), findsOneWidget);

    // 2) 若 AI 中途停止（streaming 變為 false，圍欄仍未閉合且缺 tailSlot）：不畫「生成中…」與留位，底部改寫「内容不完整，部分组件未输出」
    await tester.pumpWidget(
      _host(
        MarkdownTableScope(
          memory: tableMemory,
          block: 'turn-stream-1',
          streaming: false,
          child: const FindBlockScope(block: 'turn-stream-1', child: MarkdownView(chunk1, codeBlockTools: true)),
        ),
        draft: draft,
      ),
    );
    await tester.pump();
    expect(find.text('生成中…'), findsNothing);
    expect(find.text('等待后续内容…'), findsNothing);
    expect(find.text('内容不完整，部分组件未输出'), findsOneWidget);
    expect(find.text('明细页内容'), findsOneWidget);

    // 3) 後續 token 補齊並結束串流 → 既無留位也無不完整提示，且已切換的 Tabs 與已展開的 Accordion 保持原狀
    await tester.pumpWidget(
      _host(
        MarkdownTableScope(
          memory: tableMemory,
          block: 'turn-stream-1',
          streaming: false,
          child: const FindBlockScope(block: 'turn-stream-1', child: MarkdownView(fullReply, codeBlockTools: true)),
        ),
        draft: draft,
      ),
    );
    await tester.pump();
    expect(find.text('生成中…'), findsNothing);
    expect(find.text('等待后续内容…'), findsNothing);
    expect(find.text('内容不完整，部分组件未输出'), findsNothing);
    expect(find.text('尾部流式补齐完成'), findsOneWidget);
    expect(find.text('明细页内容'), findsOneWidget);
    expect(find.text('配置项 alpha = 1'), findsOneWidget);

    // 點擊 `源码` 檢視 OpenUI 原文，再點 `返回卡片` → 狀態依然保留
    await tester.tap(find.text('源码'));
    await tester.pump();
    expect(find.textContaining('root = Card('), findsOneWidget);

    await tester.tap(find.text('返回卡片'));
    await tester.pump();
    expect(find.text('明细页内容'), findsOneWidget);
    expect(find.text('配置项 alpha = 1'), findsOneWidget);

    // 放入 ListView.builder 滾出畫面銷毀 State 再滾回 → 狀態依然保留
    final scrollCtrl = ScrollController();
    addTearDown(scrollCtrl.dispose);
    await tester.pumpWidget(
      _host(
        SizedBox(
          height: 600,
          child: ListView.builder(
            controller: scrollCtrl,
            itemCount: 30,
            itemBuilder: (context, index) => index == 0
                ? const FindBlockScope(block: 'turn-stream-1', child: MarkdownView(fullReply, codeBlockTools: true))
                : SizedBox(height: 180, child: Text('占位消息 #$index')),
          ),
        ),
        draft: draft,
        scroll: false,
      ),
    );
    await tester.pump();
    expect(find.text('明细页内容'), findsOneWidget);

    scrollCtrl.jumpTo(3600);
    await tester.pump();
    expect(find.text('明细页内容'), findsNothing);

    scrollCtrl.jumpTo(0);
    await tester.pump();
    expect(find.text('明细页内容'), findsOneWidget);
    expect(find.text('配置项 alpha = 1'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('未支援元件略過並註明、壞資料退回原文並註明原因、對話搜尋自動展開折疊並高亮命中', (tester) async {
    await _setViewport(tester, const Size(1280, 860));
    applyPlugins((id) => id == 'ui-cards');
    final unsupportedSample = File('test/fixtures/ui_cards/unsupported_and_partial.oui').readAsStringSync();

    final md =
        '''
```openui-lang
$unsupportedSample
```

```openui-lang
not_a_valid_root = 123
```

```openui-lang
root = Card([Accordion([AccordionItem("hidden", "折叠诊断项", [TextContent("目标关键字：缓存雪崩防护")])])])
```
''';

    await tester.pumpWidget(_host(MarkdownView(md, codeBlockTools: true)));
    await tester.pump();

    expect(find.textContaining('已略过不支持的组件：DatePicker'), findsOneWidget);
    expect(find.text('核对构建产物校验值'), findsOneWidget);
    expect(find.textContaining('卡片未能渲染：缺少根组件'), findsOneWidget);
    expect(find.text('目标关键字：缓存雪崩防护'), findsNothing);

    // 啟用對話內搜尋命中折疊項內部文字 → 自動展開並定位高亮
    final target = FindTarget();
    final query = foldText('缓存雪崩防护');
    expect(markdownFindCount(md, query), 1);
    await tester.pumpWidget(
      _host(
        ChatFindScope(
          find: ChatFind(query: query, block: 'msg-1', nth: 0, target: target),
          child: FindBlockScope(block: 'msg-1', child: MarkdownView(md, codeBlockTools: true)),
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('缓存雪崩防护'), findsOneWidget);
    expect(target.key.currentContext, isNotNull);
  });
}
