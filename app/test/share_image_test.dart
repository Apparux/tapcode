// 「复制为图片」（pages/session/share_card.dart、share_image_menu.dart，接在 conversation.dart 的收尾列）：
// - 畫出來的卡片（淺色、深色截圖），跟網頁端畫的圖比：預設的部分是 share-card-phone-*-image.png，
//   全部開著（含過程與圖片）是 share-all-card-phone-*-image.png（網頁端是 2 倍，這裡的截圖是 1 倍）；卡片裡的位置照
//   share-card-phone-light.txt 量的數字比。
// - 畫成 PNG：2 倍、太長時只留最後幾輪。
// - 小框：位置照網頁端（share-phone-light.txt：[41,85.8 334.3×543.8]）、打開就畫預覽、改了設定 300ms 後重畫並記下、
//   沒有東西可畫、複製的結果、點外面與 Esc 收起；從收尾列打開、真的畫一張、複製進剪貼簿。小框的截圖跟 share-phone-*.png 比。
// 資料跟網頁端量的同一輪（app/tool/preview/share-round.mjs 接上的那一輪）；測試圖是 test/fixtures/normal.png（跟 png.mjs 的
// normal 同一張）。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_math_fork/flutter_math.dart' show Math;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_image.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/export_chat.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/share_card.dart';
import 'package:tap_code/pages/session/share_image_menu.dart';
import 'package:tap_code/platform/platform.dart';
import 'package:tap_code/plugins/code_highlight/spans.dart';
import 'package:tap_code/plugins/diagrams/math.dart';
import 'package:tap_code/plugins/diagrams/mermaid.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/markdown_plugins.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show enabled, phone, wrap;
import 'markdown_plugins_test.dart' show loadKatexFonts;

/// 接上的那一輪的紀錄行（share-round.mjs 的 uuid）。
String row(int serial) => '5a4e0000-0000-4000-8000-${serial.toString().padLeft(12, '0')}';

const _start = 1794450207876;

/// 網頁端量的那一輪：提問附一張圖、思考、讀檔、改檔（+2 −1）、中途說的話、跑測試、讀截圖、最後的回答、一輪結束。
final shareRound = <TranscriptEvent>[
  UserEvent(uuid: row(1), at: _start, text: '修好登录的测试，再截图看看页面', images: 1),
  ThinkingEvent(
    uuid: row(2),
    at: _start + 2000,
    text: '先看失败的那一项：login.test.ts 断言返回了 token，但 login() 只返回名字。改成同时返回 token，再跑一次测试。',
  ),
  ToolEvent(uuid: row(3), at: _start + 4000, id: 'share-round-read', name: 'Read', summary: 'src/login.ts'),
  ResultEvent(uuid: row(4), at: _start + 6000, id: 'share-round-read', ok: true),
  ToolEvent(uuid: row(5), at: _start + 8000, id: 'share-round-edit', name: 'Edit', summary: 'src/login.ts'),
  ResultEvent(uuid: row(6), at: _start + 10000, id: 'share-round-edit', ok: true, added: 2, removed: 1),
  AssistantEvent(uuid: row(7), at: _start + 12000, text: '改好了，再跑一次测试确认。', model: 'claude-opus-5-5'),
  ToolEvent(
    uuid: row(8),
    at: _start + 14000,
    id: 'share-round-test',
    name: 'Bash',
    summary: 'npm test',
    detail: 'npm test',
    description: '运行测试',
  ),
  ResultEvent(uuid: row(9), at: _start + 16000, id: 'share-round-test', ok: true, text: '13 passed'),
  ToolEvent(uuid: row(10), at: _start + 18000, id: 'share-round-shot', name: 'Read', summary: 'screenshot.png'),
  ResultEvent(uuid: row(11), at: _start + 20000, id: 'share-round-shot', ok: true, image: true, images: 1),
  AssistantEvent(
    uuid: row(12),
    at: _start + 22000,
    text: '修好了：\n\n- `login()` 现在同时返回名字与 token\n- 13 项测试全部通过\n\n```ts\nreturn { name: id, token: token() };\n```\n\n截图里的登录页显示正常。',
    model: 'claude-opus-5-5',
  ),
  TurnEvent(at: _start + 23000, ms: 83400, cost: 0.07),
];

/// 假的 Claude Code 收到「公式与图表」時的回覆（app/tool/preview/fake-claude.mjs 的 PLUGIN_SAMPLE，改了兩邊一起改）：
/// 程式碼、行內與單獨成段的公式、金額、Mermaid 的流程圖與時序圖、寫法有誤的 Mermaid。
const pluginSample = r'''## 代码

```ts
export function login(name: string): string {
  // 去掉名字前后的空格
  return name.trim();
}
```

```python
def greet(name: str = "世界") -> str:
    return f"你好，{name}"  # 注释
```

```diff
- 旧的一行
+ 新的一行
```

## 公式

质能方程 $E=mc^2$ 写在句子里；价格是 $5 和 $10，不算公式。单独成段的：

$$
\int_0^1 x^2\,dx = \frac{1}{3}
$$

## 图表

```mermaid
graph TD
  A[收到需求] --> B{要改接口吗}
  B -->|是| C[先改后端]
  B -->|否| D[只改页面]
  C --> E[两边一起测试]
  D --> E
```

```mermaid
sequenceDiagram
  participant 手机
  participant 后端
  手机->>后端: 发送消息
  后端-->>手机: 回复
```

写法有误的图表：

```mermaid
graph TD
  A[没有结尾 --> B
```''';

/// 標題列（網頁端量的時候把匯出的時刻固定在本機的 2026/11/12 10:30）。
final shareMeta = ExportMeta(
  title: '跑一下测试，看看哪里有问题',
  agent: 'Claude Code',
  project: 'web-app',
  model: 'Opus 5.5',
  exportedAt: DateTime(2026, 11, 12, 10, 30).millisecondsSinceEpoch,
);

final _photo = File('test/fixtures/normal.png').readAsBytesSync();

/// 固定的對話紀錄；圖一律是那張測試圖，記下要過哪幾張。
class _Feed extends ChangeNotifier implements TranscriptSource {
  _Feed(List<TranscriptEvent> list) : events = EventLog.of(list), timeline = buildTimeline(list);

  final asked = <String>[];

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => false;
  @override
  bool get older => false;
  @override
  final EventLog events;
  @override
  final Timeline timeline;
  @override
  List<Subagent> get subagents => const [];
  @override
  Future<void> loadOlder() async {}
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) async {
    asked.add('${ref.key}${thumb ? '' : ' 原图'}');
    return _photo;
  }
}

/// 這一輪照設定挑出來的塊。
List<CardTurn> cardsOf(ImageParts parts) => [
  for (final turn in exportTurns(buildTimeline(shareRound).items)) ?cardTurn(turn, parts),
];

/// 全部開著（含過程與圖片）。
final everything = ImageParts.fromJson({for (final part in SharePart.values) part.name: true});

Future<ui.Image> decode(WidgetTester tester, Uint8List bytes) async => (await tester.runAsync(() async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  codec.dispose();
  return frame.image;
}))!;

const card = ValueKey('share-card');

/// 卡片照原寸（640 寬）畫在左上角，畫面放得下整張（比 [height] 高的卡片把畫面拉高）。
Future<void> showCard(WidgetTester tester, Widget child, Brightness brightness, {double height = 1400}) async {
  tester.view.physicalSize = Size(700, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    wrap(
      Align(
        alignment: Alignment.topLeft,
        child: RepaintBoundary(key: card, child: child),
      ),
      brightness,
    ),
  );
}

/// 卡片裡某段字的位置（相對卡片的左上角）。
Rect inCard(WidgetTester tester, Finder finder) => tester.getRect(finder).shift(-tester.getTopLeft(find.byKey(card)));

/// 假的「复制为图片」：畫出來的是 [image]（每次給一份複本，小框收起時會釋放它），記下畫了幾次、用什麼設定；複製
/// 交給 [copy]。
class FakeShare {
  FakeShare(this.image, {this.copy});

  final RenderedImage image;
  final Future<ImageCopy> Function(Uint8List png, String name)? copy;
  final renders = <ImageParts>[];
  final copied = <(Uint8List, String)>[];
  Object? error;

  TurnShare get share => TurnShare(
    render: (key, parts) async {
      renders.add(parts);
      if (error != null) throw error!;
      return RenderedImage(png: image.png, image: image.image.clone(), kept: 1, total: 1);
    },
    name: () => exportName(shareMeta, 'png'),
    prefs: prefs,
    copy: (png, name) async {
      final bytes = await png;
      copied.add((bytes, name));
      return copy == null ? ImageCopy.copied : copy!(bytes, name);
    },
  );

  final prefs = Prefs.memory();
}

const shot = ValueKey('share-shot');

/// 整個畫面（402×874，1 倍）：收尾列「复制为图片」那顆按鈕在網頁端量到的位置（左 45、上 635.6，40 見方），小框從它
/// 上方冒出來。小框畫在這一塊自己的 Overlay 裡，才截得到。
Widget scene(
  FakeShare fake, {
  ValueNotifier<bool>? open,
  ValueNotifier<ShareResult?>? done,
  Rect anchor = const Rect.fromLTWH(45, 635.6, 40, 40),
}) => RepaintBoundary(
  key: shot,
  child: Overlay(
    initialEntries: [
      OverlayEntry(
        builder: (context) => ValueListenableBuilder(
          valueListenable: open ?? ValueNotifier(true),
          builder: (context, on, _) => Stack(
            children: [
              // 頁面的底色（App 裡小框底下是對話）。
              Positioned.fill(child: ColoredBox(color: TapTheme.colorsOf(context).bg)),
              Positioned(
                left: anchor.left,
                top: anchor.top,
                width: anchor.width,
                height: anchor.height,
                child: ShareImageMenu(
                  open: on,
                  share: fake.share,
                  turn: 'turn',
                  onDone: (result) => done?.value = result,
                  onClose: () => open?.value = false,
                  child: const SizedBox.expand(),
                ),
              ),
            ],
          ),
        ),
      ),
    ],
  ),
);

/// 打開小框、等預覽畫好、冒出來的過場走完。
Future<void> openMenu(WidgetTester tester, FakeShare fake, {Brightness brightness = Brightness.light}) async {
  await phone(tester);
  await tester.pumpWidget(wrap(scene(fake), brightness));
  // 下一格才打開（_sync），再下一格開始畫（計時器），畫好了再一格。
  await tester.pump();
  await tester.pump();
  await tester.pump();
  await tester.pumpAndSettle();
}

/// 真的畫一張（在畫面外排版、畫成 PNG）。
Future<RenderedImage> render(WidgetTester tester, ImageParts parts, {Brightness brightness = Brightness.light}) async {
  final dark = brightness == Brightness.dark;
  final theme = TapTheme(
    colors: dark ? TapColors.dark : TapColors.light,
    shadows: dark ? TapShadows.dark : TapShadows.light,
    dark: dark,
    child: const SizedBox(),
  );
  final feed = _Feed(shareRound);
  return (await tester.runAsync(
    () => renderShareImage(
      meta: shareMeta,
      turns: exportTurns(feed.timeline.items),
      parts: parts,
      theme: theme,
      load: (ref) => feed.image(ref),
    ),
  ))!;
}

void main() {
  group('卡片', () {
    for (final brightness in Brightness.values) {
      testWidgets('預設的部分：標題、提問、回覆、用時與花費（${brightness.name}）', (tester) async {
        await showCard(tester, ShareCard(meta: shareMeta, turns: cardsOf(ImageParts.defaults)), brightness);
        expect(find.text('Claude Code · Opus 5.5 · 项目 web-app · 导出于 2026-11-12 10:30'), findsOneWidget);
        expect(find.text('附图 1 张'), findsOneWidget);
        expect(find.text('用时 1m 23s · \$0.07 · +2 −1'), findsOneWidget);
        await expectLater(find.byKey(card), matchesGoldenFile('goldens/share_card_${brightness.name}.png'));
      });

      testWidgets('全部開著：過程（思考、步驟、中途說的話）與圖片（${brightness.name}）', (tester) async {
        final photo = await decode(tester, _photo);
        addTearDown(photo.dispose);
        final images = {
          ChatImageRef(uuid: row(1), index: 0).key: photo,
          ChatImageRef(uuid: row(11), tool: 'share-round-shot', index: 0).key: photo,
        };
        await showCard(tester, ShareCard(meta: shareMeta, turns: cardsOf(everything), images: images), brightness);
        expect(find.text('思考'), findsOneWidget);
        expect(find.text('附图 1 张'), findsNothing);
        await expectLater(find.byKey(card), matchesGoldenFile('goldens/share_card_all_${brightness.name}.png'));
      });
    }

    testWidgets('位置照網頁端量的（share-card-phone-light.txt；行高取整數，往下差一點點）', (tester) async {
      await showCard(tester, ShareCard(meta: shareMeta, turns: cardsOf(ImageParts.defaults)), Brightness.light);
      final whole = tester.getSize(find.byKey(card));
      expect(whole.width, 640);
      // 網頁端 400.3：標題 23（22.95）、正文的行 22（22.4）各差一點。
      expect(whole.height, moreOrLessEquals(400.3, epsilon: 3));
      final title = inCard(tester, find.text('跑一下测试，看看哪里有问题'));
      expect(title.topLeft, const Offset(28, 26));
      final meta = inCard(tester, find.text('Claude Code · Opus 5.5 · 项目 web-app · 导出于 2026-11-12 10:30'));
      expect(meta.top, moreOrLessEquals(52.9, epsilon: 0.2));
      expect(meta.height, 18);
      // 氣泡 [374,105.9 238×39]：靠右，內距 9 14。
      final bubble = inCard(tester, find.text('修好登录的测试，再截图看看页面'));
      expect(bubble.right, moreOrLessEquals(612 - 14, epsilon: 0.5));
      expect(bubble.top, moreOrLessEquals(105.9 + 9, epsilon: 0.5));
      // 附图 1 张 [564,148.9 48×17.3]：靠右，跟氣泡隔 4。
      final attached = inCard(tester, find.text('附图 1 张'));
      expect(attached.right, moreOrLessEquals(612, epsilon: 0.5));
      expect(attached.top, moreOrLessEquals(148.9, epsilon: 0.5));
      // 收尾一行 [28,354.3 584×18]。
      final end = inCard(tester, find.text('用时 1m 23s · \$0.07 · +2 −1'));
      expect(end.left, 28);
      expect(end.top, moreOrLessEquals(354.3, epsilon: 2));
    });

    testWidgets('過程的位置（share-all-card-phone-light.txt）：左邊 2 的線，裡面左縮 14，一行一行隔 7', (tester) async {
      await showCard(tester, ShareCard(meta: shareMeta, turns: cardsOf(everything)), Brightness.light);
      final thinking = inCard(tester, find.text('思考'));
      expect(thinking.left, 42);
      final read = inCard(tester, find.textContaining('src/login.ts').first);
      expect(read.left, 42);
      // 「编辑 src/login.ts +2 −1」：粗體動詞、外距 6、一個空白接摘要，再一個空白接 12 的淡字。
      expect(find.textContaining('+2 −1', findRichText: true), findsWidgets);
      // 沒拿到的圖不畫：附圖那一排整個拿掉，也不寫「附图 1 张」。
      expect(find.byType(RawImage), findsNothing);
      expect(find.text('附图 1 张'), findsNothing);
    });

    group('插件開著：回覆裡的程式碼、公式與圖表照對話裡的畫法畫進卡片', () {
      setUpAll(loadKatexFonts);
      tearDown(() => markdownPlugins.value = const MarkdownPlugins());
      // 網頁端（chatImage.ts）與 App 截圖前都等「图表与公式」把公式與圖表畫好。
      final events = <TranscriptEvent>[
        UserEvent(uuid: 'plugins-1', at: _start, text: '公式与图表'),
        AssistantEvent(uuid: 'plugins-2', at: _start + 400, text: pluginSample, model: 'claude-opus-5-5'),
        TurnEvent(at: _start + 500, ms: 500),
      ];
      for (final brightness in Brightness.values) {
        testWidgets('「公式与图表」的回覆（${brightness.name}）', (tester) async {
          markdownPlugins.value = const MarkdownPlugins(
            highlight: highlightCode,
            math: mathView,
            blocks: {'mermaid': mermaidBlock},
          );
          final turns = [
            for (final turn in exportTurns(buildTimeline(events).items)) ?cardTurn(turn, ImageParts.defaults),
          ];
          await showCard(tester, ShareCard(meta: shareMeta, turns: turns), brightness, height: 2000);
          expect(find.byType(Math), findsNWidgets(2));
          // 兩張圖，寫法有誤的那一段照原文、底下一行說明（跟對話裡一樣）。
          expect(find.byType(MermaidFigure), findsNWidgets(3));
          expect(find.text('写法有误，先显示原文'), findsOneWidget);
          expect(find.text('用时 0.5s'), findsOneWidget);
          // 位置照網頁端量的（share.mjs 的 rects，手機淺色）：第一張圖的卡片從 604.5 開始（前面的程式碼、公式排得一樣），
          // 寫法有誤的說明在那一段的 66.7（原文 58.5，再隔 `.md pre` 的下外距 0.7em 與說明的上外距 4 合併成的 8.2）。
          // 圖本身照 mermaid_flutter 排，比網頁端的 mermaid.js 矮（流程圖 488 對 548、時序圖 275 對 373）。
          final figures = find.byType(MermaidFigure);
          expect(inCard(tester, figures.first).top, moreOrLessEquals(604.5, epsilon: 1));
          final broken = inCard(tester, figures.last);
          expect(inCard(tester, find.text('写法有误，先显示原文')).top - broken.top, moreOrLessEquals(66.7, epsilon: 1));
          await expectLater(find.byKey(card), matchesGoldenFile('goldens/share_card_plugins_${brightness.name}.png'));
        });
      }
    });

    testWidgets('沒選標題：沒有標題列；太長時的說明寫在最上面', (tester) async {
      await showCard(
        tester,
        ShareCard(turns: cardsOf(ImageParts.defaults.toggled(SharePart.title)), note: '对话较长，图片只包含最后 1 轮'),
        Brightness.light,
      );
      expect(find.text('跑一下测试，看看哪里有问题'), findsNothing);
      // 說明（`.share-card-note`）：上外距 4，在卡片的上內距 26 裡面。
      expect(inCard(tester, find.text('对话较长，图片只包含最后 1 轮')).top, 30);
    });
  });

  group('畫成 PNG', () {
    testWidgets('照 2 倍畫：640 寬的卡片是 1280 像素寬，開了圖片時拿這一輪的兩張圖', (tester) async {
      final feed = _Feed(shareRound);
      final image = (await tester.runAsync(
        () => renderShareImage(
          meta: shareMeta,
          turns: exportTurns(feed.timeline.items),
          parts: everything,
          theme: const TapTheme(colors: TapColors.light, shadows: TapShadows.light, dark: false, child: SizedBox()),
          load: (ref) => feed.image(ref),
        ),
      ))!;
      addTearDown(image.dispose);
      expect(image.image.width, 1280);
      // 網頁端畫的是 1280×2329（卡片 1164.5 高）。
      expect(image.image.height, closeTo(2329, 12));
      expect((image.kept, image.total), (1, 1));
      expect(image.png.sublist(1, 4), 'PNG'.codeUnits);
      expect(feed.asked..sort(), [
        ChatImageRef(uuid: row(1), index: 0).key,
        ChatImageRef(uuid: row(11), tool: 'share-round-shot', index: 0).key,
      ]);
    });

    testWidgets('表格格子裡的圖：分享圖片照樣畫得出來', (tester) async {
      final events = <TranscriptEvent>[
        UserEvent(uuid: 'u1', at: 1000, text: '表格配图'),
        AssistantEvent(
          uuid: 'b1',
          at: 1300,
          text: '| 名称 | 截图 |\n| --- | --- |\n| 首页 | ![截图](shot.png) |',
          model: 'claude-opus-5-5',
        ),
      ];
      final feed = _Feed(events);
      final image = (await tester.runAsync(
        () => renderShareImage(
          meta: shareMeta,
          turns: exportTurns(feed.timeline.items),
          parts: everything,
          theme: const TapTheme(colors: TapColors.light, shadows: TapShadows.light, dark: false, child: SizedBox()),
          load: (ref) => feed.image(ref),
        ),
      ))!;
      addTearDown(image.dispose);
      expect(tester.takeException(), isNull);
      expect(feed.asked, ['b1:src:shot.png']);
    });

    testWidgets('太長時從最早的一輪拿掉，至少留一輪', (tester) async {
      final long = List.filled(60, '很长的一段回答').join('\n\n');
      final events = [
        for (var round = 0; round < 6; round++) ...[
          UserEvent(uuid: 'u$round', at: round * 10, text: '第 $round 轮'),
          AssistantEvent(uuid: 'a$round', at: round * 10 + 5, text: long),
          TurnEvent(at: round * 10 + 6, ms: 5000),
        ],
      ];
      final image = (await tester.runAsync(
        () => renderShareImage(
          meta: shareMeta,
          turns: exportTurns(buildTimeline(events).items),
          parts: ImageParts.defaults,
          theme: const TapTheme(colors: TapColors.light, shadows: TapShadows.light, dark: false, child: SizedBox()),
        ),
      ))!;
      addTearDown(image.dispose);
      expect(image.total, 6);
      expect(image.kept, inInclusiveRange(1, 5));
      // 留下的不超過 9000 高（加上標題底下的說明一行），照 1600 萬像素的上限縮小。
      expect(image.image.height / image.image.width * 640, lessThan(9000 + 30));
      // 寬高往上取整數像素，可能多一點點。
      expect(image.image.width * image.image.height, lessThan(shareMaxPixels * 1.001));
    });
  });

  group('小框', () {
    for (final brightness in Brightness.values) {
      testWidgets('打開就畫預覽（${brightness.name}）', (tester) async {
        final real = await render(tester, ImageParts.defaults, brightness: brightness);
        addTearDown(real.dispose);
        final fake = FakeShare(real);
        await openMenu(tester, fake, brightness: brightness);
        expect(fake.renders, [ImageParts.defaults]);
        expect(find.bySemanticsLabel('将要复制的图片'), findsOneWidget);
        await expectLater(find.byKey(shot), matchesGoldenFile('goldens/share_menu_${brightness.name}.png'));
      });
    }

    testWidgets('手機底部 Sheet 版面與大小：寬度滿幅（左右內距 12）、標籤 36 高照設定打勾，含「复制图片」與「分享 / 保存」', (tester) async {
      final fake = FakeShare(await blank(tester));
      await openMenu(tester, fake);
      final box = tester.getRect(find.bySemanticsLabel('复制为图片').first);
      expect(box.left, moreOrLessEquals(12, epsilon: 0.5));
      expect(box.width, moreOrLessEquals(402 - 24, epsilon: 0.5));
      expect(box.bottom, moreOrLessEquals(874 - 14, epsilon: 0.5));
      // 標籤：觸控 36 高；開著的（标题、提问、回复、用时与花费）有勾。
      expect(tester.getSize(find.bySemanticsLabel('标题')).height, 36);
      expect(
        tester.getSemantics(find.bySemanticsLabel('标题')).flagsCollection.isSelected.toString(),
        endsWith('isTrue'),
      );
      expect(
        tester.getSemantics(find.bySemanticsLabel('过程')).flagsCollection.isSelected.toString(),
        endsWith('isFalse'),
      );
      // 「复制图片」與「分享 / 保存」：並排、42 高。
      final copy = tester.getRect(find.bySemanticsLabel('复制图片'));
      expect(copy.height, 42);
      expect(copy.width, greaterThan(180));
      final shareBtn = tester.getRect(find.bySemanticsLabel('分享 / 保存'));
      expect(shareBtn.height, 42);
    });

    testWidgets('改了設定：記在這台裝置，300ms 後照新的設定重畫（連點只畫最後一次），舊的先淡淡地留著', (tester) async {
      final fake = FakeShare(await blank(tester));
      await openMenu(tester, fake);
      await tester.tap(find.bySemanticsLabel('过程'));
      await tester.pump();
      expect(fake.prefs.shareImage, {...ImageParts.defaults.toJson(), 'process': true});
      // 重畫中：右上角轉圈，預覽照舊在。
      expect(find.bySemanticsLabel('正在更新预览'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.bySemanticsLabel('图片'));
      await tester.pump(const Duration(milliseconds: 299));
      expect(fake.renders, hasLength(1));
      await tester.pump(const Duration(milliseconds: 2));
      await tester.pump();
      expect(fake.renders, [ImageParts.defaults, everything]);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.bySemanticsLabel('正在更新预览'), findsNothing);
    });

    testWidgets('提问、回复、过程都沒選：寫說明，「复制图片」按不下', (tester) async {
      final fake = FakeShare(await blank(tester));
      await openMenu(tester, fake);
      await tester.tap(find.bySemanticsLabel('提问'));
      await tester.tap(find.bySemanticsLabel('回复'));
      await tester.pumpAndSettle();
      expect(find.text('提问、回复、过程至少选一样'), findsOneWidget);
      expect(find.bySemanticsLabel('将要复制的图片'), findsNothing);
      expect(enabled(tester, '复制图片'), isFalse);
      // 不畫：只有打開時那一次。
      expect(fake.renders, hasLength(1));
    });

    testWidgets('畫不出來：寫原因（紅字）', (tester) async {
      final fake = FakeShare(await blank(tester))..error = const ShareImageError('找不到这一轮的内容');
      await openMenu(tester, fake);
      expect(find.text('找不到这一轮的内容'), findsOneWidget);
      fake.error = StateError('別的錯');
      await tester.tap(find.bySemanticsLabel('过程'));
      await tester.pump(const Duration(milliseconds: 301));
      await tester.pump();
      expect(find.text('没能生成图片'), findsOneWidget);
    });

    testWidgets('複製：用預覽那一張，打勾寫「已复制」，0.9 秒後自己收起；收尾列的按鈕跟著打勾', (tester) async {
      final fake = FakeShare(await blank(tester, Uint8List.fromList([1, 2, 3])));
      final open = ValueNotifier(true);
      final done = ValueNotifier<ShareResult?>(null);
      await phone(tester);
      await tester.pumpWidget(wrap(scene(fake, open: open, done: done), Brightness.light));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('复制图片'));
      await tester.pump();
      expect(fake.copied.single.$1, [1, 2, 3]);
      expect(fake.copied.single.$2, '跑一下测试，看看哪里有问题-20261112-1030.png');
      // 沒有重畫：預覽就是照現在的設定畫的。
      expect(fake.renders, hasLength(1));
      expect(find.bySemanticsLabel('已复制'), findsOneWidget);
      expect(done.value, ShareResult.copied);
      await tester.pump(const Duration(milliseconds: 899));
      expect(open.value, isTrue);
      await tester.pump(const Duration(milliseconds: 2));
      expect(open.value, isFalse);
    });

    testWidgets('改了設定還沒重畫好就按複製：照現在的設定畫一張再複製；網頁版改成下載時寫「已保存图片」', (tester) async {
      final fake = FakeShare(await blank(tester), copy: (_, _) async => ImageCopy.saved);
      final done = ValueNotifier<ShareResult?>(null);
      await phone(tester);
      await tester.pumpWidget(wrap(scene(fake, done: done), Brightness.light));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('过程'));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('复制图片'));
      await tester.pump();
      expect(fake.renders.last, ImageParts.defaults.toggled(SharePart.process));
      expect(find.bySemanticsLabel('已保存图片'), findsOneWidget);
      expect(done.value, ShareResult.saved);
      await tester.pumpAndSettle();
    });

    testWidgets('放不進剪貼簿：寫「没能复制，再试一次」，可以再按', (tester) async {
      final fake = FakeShare(await blank(tester), copy: (_, _) => Future.error(PlatformException(code: 'x')));
      final done = ValueNotifier<ShareResult?>(null);
      await phone(tester);
      await tester.pumpWidget(wrap(scene(fake, done: done), Brightness.light));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('复制图片'));
      await tester.pump();
      expect(find.bySemanticsLabel('没能复制，再试一次'), findsOneWidget);
      expect(enabled(tester, '没能复制，再试一次'), isTrue);
      expect(done.value, ShareResult.failed);
    });

    testWidgets('點外面、按 Esc 收起；點小框裡面不收', (tester) async {
      final fake = FakeShare(await blank(tester));
      final open = ValueNotifier(true);
      await phone(tester);
      await tester.pumpWidget(wrap(scene(fake, open: open), Brightness.light));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制为图片'));
      await tester.pump();
      expect(open.value, isTrue);
      // 手機底部 Sheet 貼近底部，點擊上方遮罩收起。
      await tester.tapAt(const Offset(200, 100));
      await tester.pump();
      expect(open.value, isFalse);
      await tester.pumpAndSettle();
      expect(find.text('复制为图片'), findsNothing);

      open.value = true;
      await tester.pump();
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('复制为图片'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(open.value, isFalse);
    });
  });

  testWidgets('電腦（滑鼠）：寬 360、標籤 32 高、「复制图片」34 高，位置照網頁端（share-desktop-light.txt：[396.9,65.2 360×537.4]）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final fake = FakeShare(await blank(tester));
    // 網頁端的按鈕在 (400.9, 608.6)、26 見方；電腦上整個畫面放大 14/13，這裡照放大前的座標擺。
    const scale = 13 / 14;
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: scene(fake, anchor: const Rect.fromLTWH(400.9 * scale, 608.6 * scale, 26 * scale, 26 * scale)),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();
    final box = tester.getRect(find.bySemanticsLabel('复制为图片').first);
    expect(box.left, moreOrLessEquals(396.9, epsilon: 0.1));
    expect(box.width, moreOrLessEquals(360, epsilon: 0.1));
    expect(box.bottom, moreOrLessEquals(602.6, epsilon: 0.1));
    expect(box.height, moreOrLessEquals(537.4, epsilon: 1));
    // 畫面上的大小（放大之後）。
    expect(tester.getRect(find.bySemanticsLabel('标题')).height, moreOrLessEquals(32, epsilon: 0.01));
    final copy = tester.getRect(find.bySemanticsLabel('复制图片'));
    expect(copy.height, moreOrLessEquals(34, epsilon: 0.01));
    expect(copy.width, moreOrLessEquals(342, epsilon: 0.1));
  });

  testWidgets('從收尾列打開：真的畫一張（標題列照會話），複製進剪貼簿，收尾列的按鈕打勾 1.8 秒', (tester) async {
    await phone(tester);
    final feed = _Feed(shareRound);
    final copied = <Uint8List>[];
    final prefs = Prefs.memory();
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => ColoredBox(
            color: TapTheme.colorsOf(context).bg,
            child: Conversation(
              feed: feed,
              agent: 'claude',
              live: false,
              onMissing: (_) {},
              share: ShareSetup(
                meta: () => shareMeta,
                prefs: prefs,
                copy: (png, name) async {
                  copied.add(await png);
                  return ImageCopy.copied;
                },
              ),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('把这一轮复制为图片…'));
    await tester.pump();
    await tester.pump();
    expect(find.text('复制为图片'), findsOneWidget);
    // 畫圖要真的等（在畫面外排版、畫成 PNG）。
    for (var tries = 0; tries < 20 && find.bySemanticsLabel('将要复制的图片').evaluate().isEmpty; tries++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      // 推一點時間：小框開始畫是下一個計時器（不推時間不會到）。
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(find.bySemanticsLabel('将要复制的图片'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('复制图片'));
    await tester.pump();
    await tester.pump();
    expect(copied.single.sublist(1, 4), 'PNG'.codeUnits);
    expect(find.bySemanticsLabel('已复制为图片'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 950));
    await tester.pumpAndSettle();
    expect(find.text('复制为图片'), findsNothing);
    await tester.pump(const Duration(milliseconds: 1000));
    expect(find.bySemanticsLabel('把这一轮复制为图片…'), findsOneWidget);
  });

  testWidgets('Markdown 不畫的圖整個拿掉：只有這張圖的段落不留空行', (tester) async {
    await phone(tester);
    Future<double> height(String text) async {
      await tester.pumpWidget(
        wrap(
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox(width: 300, child: MarkdownView(text, image: (_, _, _) => null)),
          ),
          Brightness.light,
        ),
      );
      return tester.getSize(find.byType(MarkdownView)).height;
    }

    expect(await height('前面\n\n![图](shot.png)\n\n后面'), await height('前面\n\n后面'));
  });

  testWidgets('分享圖回覆圖片：同段相鄰圖片並排隔 6 且上緣對齊，清單與引用內大圖不超出內容寬度', (tester) async {
    final small = await tester.runAsync(() async {
      final rec = ui.PictureRecorder();
      Canvas(rec).drawRect(const Rect.fromLTWH(0, 0, 120, 60), Paint()..color = const Color(0xff5588bb));
      return rec.endRecording().toImage(120, 60);
    });
    final wide = await tester.runAsync(() async {
      final rec = ui.PictureRecorder();
      Canvas(rec).drawRect(const Rect.fromLTWH(0, 0, 960, 240), Paint()..color = const Color(0xff779966));
      return rec.endRecording().toImage(960, 240);
    });
    addTearDown(() {
      small!.dispose();
      wide!.dispose();
    });

    final feed = _Feed([
      UserEvent(uuid: row(1), at: 1000, text: '测试分享并排与缩进宽图'),
      AssistantEvent(
        uuid: row(2),
        at: 2000,
        text: '说明文字\n![小甲](a.png) ![小乙](b.png)\n\n- 清单缩进内大图\n  ![宽图](wide.png)',
        model: 'claude-opus-5-5',
      ),
    ]);
    final images = {
      ChatImageRef(uuid: row(2), src: 'a.png').key: small!,
      ChatImageRef(uuid: row(2), src: 'b.png').key: small,
      ChatImageRef(uuid: row(2), src: 'wide.png').key: wide!,
    };
    await showCard(
      tester,
      ShareCard(
        meta: shareMeta,
        turns: [for (final turn in exportTurns(feed.timeline.items)) ?cardTurn(turn, everything)],
        images: images,
      ),
      Brightness.light,
    );

    final rawImgs = find.descendant(of: find.byKey(card), matching: find.byType(RawImage)).evaluate().toList();
    expect(rawImgs.length, 3);
    final rectA = tester.getRect(find.byWidget(rawImgs[0].widget));
    final rectB = tester.getRect(find.byWidget(rawImgs[1].widget));
    final rectWide = tester.getRect(find.byWidget(rawImgs[2].widget));
    final cardRect = tester.getRect(find.byKey(card));
    // 同段兩張小圖並排在同一行、上緣對齊；含各 1px 邊框後外框間距 6（RawImage 間距 6 + 2 = 8）。
    expect(rectB.top, closeTo(rectA.top, 0.1));
    expect(rectB.left - rectA.right, closeTo(8.0, 0.1));
    // 清單縮排內的寬圖右緣（含 1px 邊框）不得超出卡片內容右界（640 - 28 = 612）。
    expect(rectWide.right + 1, lessThanOrEqualTo(cardRect.right - 28 + 0.1));
  });

  test('原生版：未支援系統圖片剪貼簿的平台安全回落保存並回傳 saved，不拋出 UnsupportedError', () async {
    const name = 'tap-code-copy-png-test.png';
    addTearDown(() {
      final file = File('${Directory.systemTemp.path}${Platform.pathSeparator}$name');
      if (file.existsSync()) file.deleteSync();
    });
    expect(await copyPng(Future.value(Uint8List(4)), name), ImageCopy.saved);
  }, skip: !Platform.isLinux);
}

/// 一張空白的小圖（小框的行為測試用；截圖用真的畫的那一張）。
ui.Image? _blank;

/// 假的畫好的圖：空白的小圖、[png] 是複製時交出去的內容。
Future<RenderedImage> blank(WidgetTester tester, [Uint8List? png]) async {
  _blank ??= await tester.runAsync(() async {
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 64, 40), Paint()..color = const Color(0xffdddddd));
    return recorder.endRecording().toImage(64, 40);
  });
  return RenderedImage(png: png ?? Uint8List(0), image: _blank!.clone(), kept: 1, total: 1);
}
