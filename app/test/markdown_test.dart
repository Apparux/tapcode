// CLI 的回覆（app/lib/ui/markdown.dart）：解析照網頁端 web/src/markdown.ts（web/src/markdown.test.ts 能搬的案例照搬、
// 預期值不改）、檔案小膠囊與連結、清單編號的寬度、選字拷貝，以及截圖（淺色、深色，378 寬：402 寬的手機左右各留 12），
// 跟網頁端用 app/tool/spec/measure.mjs 量的 markdown 情境比。
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderParagraph, RenderRepaintBoundary, SelectedContent;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ChatText;

import 'login_test.dart' show phone, wrap;

/// 解析結果畫成 markdown-it 寫法的 HTML（刪除線是 <s>、空元素不加斜線、表格的對齊寫在 style），網頁端的預期值才能照搬。
String render(String text) => '${md.HtmlRenderer().render(parseMarkdown(text))}\n'
    .replaceAll(' />', '>')
    .replaceAll('<del>', '<s>')
    .replaceAll('</del>', '</s>')
    .replaceAllMapped(RegExp(r' align="(left|right|center)"'), (m) => ' style="text-align:${m[1]}"');

/// 跟 app/tool/preview/fake-claude.mjs 的 MARKDOWN_SAMPLE 同一份（網頁端的參考圖畫的就是它），改了兩邊一起改。
const sample = r'''# 格式示例

这是一段正文：**粗体**、*斜体*、~~删除线~~与行内代码 `npm test`。**原因：**接着写原因，全角标点结尾的粗体照样生效。

## 文件与链接

- 入口在 `web/src/App.tsx`，后端在 `server/src/main.rs:42`。
- `process.env` 是代码，不是文件。
- 文档见 https://example.com/docs
- 计划写在 [plan.md](file:///tmp/plan.md)，代码在 [Tap-Code](https://github.com/tapaixx/tapcode)。
  - 第二层的圆点
    - 第三层的圆点

### 发布步骤

1. 拉取最新代码
2. 安装依赖
   - 先清除缓存
   - 再执行 `npm ci`
3. 运行测试
4. 构建前端
5. 构建后端
6. 打包
7. 上传
8. 生成说明
9. 通知测试
10. 等待确认
11. 发布正式版
12. 归档

#### 引用

> 引用的文字：这一段是引用，
> 第二行接在后面。

##### 代码

```ts
// 登录：去掉名字前后的空格
export function login(name: string) {
  const message = '这一行很长，用来看代码块在手机上怎么换行：超过宽度就折到下一行';
  return name.trim();
}
```

| 文件 | 改动 | 说明 |
| --- | ---: | --- |
| `web/src/App.tsx` | +12 | 登录页的入口 |
| `server/src/main.rs` | -3 | 删除不再使用的路由，顺便整理错误信息与日志的格式 |

---

最后一段：**完成**，详情见 [发布说明](https://example.com/release)。''';

/// 截圖的那一塊：回覆本身（378 寬、主題的底色），比畫面高也整塊截下來。
const shot = ValueKey('markdown-shot');

Widget reply(String text, {ValueChanged<String>? onFile, ValueChanged<String>? onLink, CodeHighlighter? highlight}) =>
    Align(
      alignment: Alignment.topLeft,
      child: OverflowBox(
        alignment: Alignment.topLeft,
        minHeight: 0,
        maxHeight: double.infinity,
        child: RepaintBoundary(
          key: shot,
          child: Builder(
            builder: (context) => ColoredBox(
              color: TapTheme.colorsOf(context).bg,
              child: SizedBox(
                width: 378,
                child: MarkdownView(text, onFile: onFile, onLink: onLink, highlight: highlight),
              ),
            ),
          ),
        ),
      ),
    );

/// 390 寬的手機上回覆的正文寬度（左右各留 22）。
const narrow = 346.0;

/// 表格的字是正文的 0.92 倍，一個中文字就是這麼寬。
const cellEm = 14 * 0.92;

/// 一格的左右內距。
const cellPad = 22.0;

/// 正文 [width] 寬的回覆；[size] 是對話字級，[scale] 是系統的文字縮放。
Widget replyAt(double width, String text, {double size = 14, double scale = 1, ValueChanged<String>? onFile}) =>
    SingleChildScrollView(
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: width,
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
              child: MarkdownView(text, fontSize: size, onFile: onFile),
            ),
          ),
        ),
      ),
    );

/// 畫面上那張表格每一欄的寬度（含內距）。
List<double> columnsOf(WidgetTester tester) => [
  for (final width in tester.widget<Table>(find.byType(Table)).columnWidths!.values) (width as FixedColumnWidth).value,
];

/// 左右捲動的那一層（表格放得下時沒有）。
Finder get sideways =>
    find.byWidgetPredicate((widget) => widget is SingleChildScrollView && widget.scrollDirection == Axis.horizontal);

/// [text] 在畫面上折成幾行。
int linesOf(WidgetTester tester, String text) {
  final finder = find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().contains(text));
  final paragraph = tester.renderObject<RenderParagraph>(finder.first);
  final at = paragraph.text.toPlainText().indexOf(text);
  return {
    for (final box in paragraph.getBoxesForSelection(TextSelection(baseOffset: at, extentOffset: at + text.length)))
      box.bottom.round(),
  }.length;
}

/// 畫面上含有這段字、可以點的字段的點擊。
TapGestureRecognizer? recognizerFor(WidgetTester tester, String text) {
  for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
    TapGestureRecognizer? found;
    rich.text.visitChildren((span) {
      if (span is TextSpan && span.text == text && span.recognizer is TapGestureRecognizer) {
        found = span.recognizer! as TapGestureRecognizer;
        return false;
      }
      return true;
    });
    if (found != null) return found;
  }
  return null;
}

/// 含有這段字的那一段（RichText）左緣離回覆左緣多遠。
double leftOf(WidgetTester tester, String text) =>
    tester.getTopLeft(find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(text)).first).dx -
    tester.getTopLeft(find.byType(MarkdownView)).dx;

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('回覆的 Markdown（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(reply(sample, onFile: (_) {}, onLink: (_) {}), brightness));
      await tester.pumpAndSettle();
      expect(find.byType(MarkdownView), findsOneWidget);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/markdown_${brightness.name}.png'));
    });
  }

  // ── web/src/markdown.test.ts ──

  group('Markdown', () {
    test('粗體以全形標點結尾、後面直接接文字時照樣是粗體', () {
      expect(render('**原因：**iPhone 的鍵盤'), contains('<strong>原因：</strong>iPhone'));
      expect(render('- **插件市場改成清單：**每列是插件'), contains('<strong>插件市場改成清單：</strong>每列是插件'));
      expect(render('「**引號裡**」與 **English** text'), contains('「<strong>引號裡</strong>」與 <strong>English</strong> text'));
    });

    test('只把帶協定的網址變成連結：檔名不會變成 http:// 網址；file:// 連結照樣畫出來', () {
      final html = render('看 README.md、main.rs 與 https://example.com/a');
      expect(html, contains('<a href="https://example.com/a"'));
      expect(html, isNot(contains('http://README.md')));
      expect(html, isNot(contains('http://main.rs')));
      expect(render('[计划](file:///tmp/plan.md)'), contains('<a href="file:///tmp/plan.md"'));
      expect(render('[x](javascript:alert(1))'), isNot(contains('<a ')));
    });

    // 網頁端對話裡先畫成縮圖的位置（md-image）；這裡還沒有縮圖，畫成拿不到圖時的樣子（見下面的元件測試）。
    test('圖片：網址與說明照原文', () {
      expect(render('![截圖](docs/shot.png)'), contains('<img src="docs/shot.png" alt="截圖">'));
    });
  });

  group('插件加的畫法', () {
    // 數學公式、mermaid 這類圍欄區塊的插件還沒有 Dart 版：照網頁端沒開插件時的樣子。
    test('沒開插件時照原文', () {
      expect(render(r'$E=mc^2$'), '<p>\$E=mc^2\$</p>\n');
      expect(render('```mermaid\nA\n```'), contains('language-mermaid'));
    });

    testWidgets('程式碼上色：照語言上色，認不得的照原樣', (tester) async {
      TextSpan? highlight(String code, String language, TapColors colors, {int? limit}) => language == 'ts'
          ? TextSpan(
              text: code.trim(),
              style: const TextStyle(fontWeight: FontWeight.w700),
            )
          : null;
      InlineSpan codeOf(String text) => tester
          .widgetList<RichText>(find.byType(RichText))
          .firstWhere((rich) => rich.text.toPlainText().contains('let a'))
          .text;
      await tester.pumpWidget(wrap(reply('```ts\nlet a\n```', highlight: highlight), Brightness.light));
      final colored = codeOf('let a') as TextSpan;
      expect(colored.children, hasLength(1));
      expect((colored.children!.single as TextSpan).style?.fontWeight, FontWeight.w700);
      await tester.pumpWidget(wrap(reply('```zzz\nlet a\n```', highlight: highlight), Brightness.light));
      expect((codeOf('let a') as TextSpan).text, 'let a');
    });
  });

  group('有序清單的編號寬度', () {
    String list(int from, int count) => [for (var i = 0; i < count; i++) '${from + i}. 項目${from + i}'].join('\n');

    // markdown.ts 標的 md-ol-2、md-ol-3 是左邊內距 2.6em、3.3em（一位數 1.9em），14 號字是 36.4、46.2、26.6。
    testWidgets('照最大的編號有幾位數標上寬度', (tester) async {
      await phone(tester);
      for (final (text, indent) in [
        (list(1, 9), 26.6),
        (list(1, 12), 36.4),
        (list(13, 6), 36.4),
        (list(98, 3), 46.2),
      ]) {
        await tester.pumpWidget(wrap(reply(text), Brightness.light));
        final first = RegExp(r'^\d+').firstMatch(text)![0];
        expect(leftOf(tester, '項目$first'), moreOrLessEquals(indent, epsilon: 0.01), reason: text);
      }
    });

    testWidgets('巢狀的清單各算各的', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(reply('${list(1, 3)}\n   1. 子項甲\n   2. 子項乙'), Brightness.light));
      expect(leftOf(tester, '項目1'), moreOrLessEquals(26.6, epsilon: 0.01));
      expect(leftOf(tester, '子項甲'), moreOrLessEquals(26.6 * 2, epsilon: 0.01));
    });
  });

  // ── markdown-it 與它的外掛的行為（預期值是網頁端那一套設定畫出來的） ──

  group('跟 markdown-it 一樣', () {
    test('中日韓的字前後的粗體、斜體照 cjk-friendly；底線照 CommonMark', () {
      expect(render('中文**粗体**中文'), '<p>中文<strong>粗体</strong>中文</p>\n');
      expect(render('这是**一句话。**然后'), '<p>这是<strong>一句话。</strong>然后</p>\n');
      expect(render('*斜体*，与_下划线_与__粗__'), '<p><em>斜体</em>，与_下划线_与__粗__</p>\n');
      expect(render('snake_case_name 与 a*b*c'), '<p>snake_case_name 与 a<em>b</em>c</p>\n');
    });

    test('刪除線只認兩個 ~', () {
      expect(render('~单~ 与 ~~双~~ 与 ~~~三~~~'), '<p>~单~ 与 <s>双</s> 与 ~<s>三</s>~</p>\n');
    });

    test('自動連結：帶協定的網址、// 開頭的網址與電子郵件；www. 不算；網址路徑接著的全形標點與字照 linkify-it 算進去', () {
      expect(
        render('联系 foo@bar.com 或 www.example.com'),
        '<p>联系 <a href="mailto:foo@bar.com">foo@bar.com</a> 或 www.example.com</p>\n',
      );
      expect(render('看 https://example.com/a，然后'), contains('>https://example.com/a，然后</a>'));
      expect(render('链接 https://example.com/path?x=1&y=2.'), contains('>https://example.com/path?x=1&y=2</a>.'));
      expect(
        render('//example.com 与 ftp://a.b/c'),
        contains('<a href="//example.com">//example.com</a> 与 <a href="ftp://a.b/c">'),
      );
      expect(render('**https://a.com/x**'), '<p><strong><a href="https://a.com/x">https://a.com/x</a></strong></p>\n');
      expect(render('[https://a.com](https://b.com)'), '<p><a href="https://b.com">https://a.com</a></p>\n');
    });

    test('原始 HTML 照字顯示；段落裡的換行是空格，行尾兩個空格或反斜線是換行', () {
      expect(render('<b>粗</b>'), '<p><b>粗</b></p>\n');
      expect(
        parseMarkdown('<b>粗</b>').single,
        isA<md.Element>().having((e) => e.children!.single, 'children', isA<md.Text>()),
      );
      expect(render('<br class="x">'), '<p><br class="x"></p>\n');
      expect(
        parseMarkdown('<br class="x">').single,
        isA<md.Element>().having((e) => e.children!.single, 'children', isA<md.Text>()),
      );
      expect(render('a  \nb\\\nc'), '<p>a<br>\nb<br>\nc</p>\n');
    });

    test('安全換行標籤 <br>／<br/> 在表格與正文皆解析為換行，程式碼與跳脫寫法維持原樣', () {
      expect(render('第一行<br>第二行<br/>第三行<br />第四行<BR>第五行'), '<p>第一行<br>\n第二行<br>\n第三行<br>\n第四行<br>\n第五行</p>\n');
      final tableHtml = render('| 項目 | 说明 |\n| --- | --- |\n| A | 第一行<br>第二行<br />`code` |');
      expect(tableHtml, contains('<td>第一行<br>\n第二行<br>\n<code>code</code></td>'));
      // 行內程式碼、圍欄程式碼與跳脫寫法不應轉成換行元素。
      expect(render('行内 `<br>` 与 \\<br>'), '<p>行内 <code><br></code> 与 <br></p>\n');
      expect(parseMarkdown('`<br>`').single.textContent, '<br>');
      expect(
        parseMarkdown(r'\<br>').single,
        isA<md.Element>().having((e) => e.children!.every((n) => n is md.Text), 'allText', true),
      );
      expect(render('```html\n<br>\n```'), contains('class="language-html"><br>\n</code>'));
    });
  });

  group('檔案路徑（Conversation.tsx 的 previewPath）', () {
    test('可預覽的路徑去掉行號；程式碼、網址、資料夾不算', () {
      expect(previewPath('web/src/App.tsx'), 'web/src/App.tsx');
      expect(previewPath('server/src/main.rs:42'), 'server/src/main.rs');
      expect(previewPath('docs/a.md#L3-L9'), 'docs/a.md');
      expect(previewPath('README.md'), 'README.md');
      expect(previewPath('file:///tmp/plan.md'), '/tmp/plan.md');
      expect(previewPath('process.env'), isNull);
      expect(previewPath('main.dart'), isNull);
      expect(previewPath('lib/main.dart'), 'lib/main.dart');
      expect(previewPath('https://example.com/a.md'), isNull);
      expect(previewPath('a b/c.md'), isNull);
      expect(previewPath('src/'), isNull);
      expect(previewPath('a b/c.md', strict: false), 'a b/c.md');
      expect(previewPath(r'C:\Users\demo\Desktop\main.rs:42'), r'C:\Users\demo\Desktop\main.rs');
      expect(previewPath(r'app\lib\main.dart'), r'app\lib\main.dart');
      expect(previewPath('file:///C:/Users/demo/plan.md#L3-L9'), 'C:/Users/demo/plan.md');
      expect(previewPath(r'src\'), isNull);
    });
  });

  // 檔案路徑小膠囊改採連結色字、surface 柔底與 1px border 細邊框，不再繪製點狀底線。
  testWidgets('檔案小膠囊：連結色文字與連續細邊框，不繪製品牌色點線', (tester) async {
    tester.view.physicalSize = const Size(402, 200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      wrap(
        Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(
            key: shot,
            child: Builder(
              builder: (context) => ColoredBox(
                color: TapTheme.colorsOf(context).bg,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10.4, 10.3, 10, 10),
                  child: SizedBox(width: 300, child: MarkdownView('看 `login.test.ts` 的结果', onFile: (_) {})),
                ),
              ),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pump();
    final c = TapTheme.colorsOf(tester.element(find.byKey(shot)));
    final rich = tester.widget<RichText>(
      find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().contains('login.test.ts')),
    );
    TextStyle? chipStyle;
    rich.text.visitChildren((span) {
      if (span is TextSpan && span.text == 'login.test.ts') {
        chipStyle = span.style;
        return false;
      }
      return true;
    });
    expect(chipStyle?.color, c.link);

    final paragraph = tester.renderObject<RenderParagraph>(
      find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().contains('login.test.ts')),
    );
    final at = paragraph.text.toPlainText().indexOf('login.test.ts');
    final box = paragraph
        .getBoxesForSelection(TextSelection(baseOffset: at, extentOffset: at + 'login.test.ts'.length))
        .first
        .toRect()
        .shift(paragraph.localToGlobal(Offset.zero));
    final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(shot));
    final (width, data) = (await tester.runAsync(() async {
      final image = await boundary.toImage();
      final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final width = image.width;
      image.dispose();
      return (width, bytes!);
    }))!;
    Color pixel(int x, int y) {
      final offset = (y * width + x) * 4;
      return Color.fromARGB(255, data.getUint8(offset), data.getUint8(offset + 1), data.getUint8(offset + 2));
    }

    bool near(Color a, Color b) =>
        ((a.r - b.r) * 255).abs() < 12 && ((a.g - b.g) * 255).abs() < 12 && ((a.b - b.b) * 255).abs() < 12;
    final left = box.left.ceil() + 2;
    final right = box.right.floor() - 2;
    // 下緣應出現連續細邊框（c.border 疊在 c.bg 上），不出現舊的品牌色 55% 點線。
    final dotted = Color.lerp(c.bg, c.brand, 0.55)!;
    var bestBorderRowCount = 0;
    var dottedPixels = 0;
    for (var y = box.bottom.floor() - 1; y <= box.bottom.ceil() + 6; y++) {
      var borderCount = 0;
      for (var x = left; x < right; x++) {
        final px = pixel(x, y);
        if (near(px, c.border)) borderCount++;
        if (near(px, dotted)) dottedPixels++;
      }
      if (borderCount > bestBorderRowCount) bestBorderRowCount = borderCount;
    }
    expect(bestBorderRowCount, greaterThan((right - left) ~/ 2));
    expect(dottedPixels, 0);
  });

  testWidgets('點檔案小膠囊與檔案連結預覽那個檔，一般的連結交給 onLink；沒有 onFile 時行內程式碼不是小膠囊', (tester) async {
    final files = <String>[];
    final links = <String>[];
    await tester.pumpWidget(wrap(reply(sample, onFile: files.add, onLink: links.add), Brightness.light));
    recognizerFor(tester, 'web/src/App.tsx')!.onTap!();
    recognizerFor(tester, 'server/src/main.rs:42')!.onTap!();
    expect(recognizerFor(tester, 'process.env'), isNull);
    recognizerFor(tester, 'plan.md')!.onTap!();
    recognizerFor(tester, 'https://example.com/docs')!.onTap!();
    expect(files, ['web/src/App.tsx', 'server/src/main.rs', '/tmp/plan.md']);
    expect(links, ['https://example.com/docs']);

    await tester.pumpWidget(wrap(reply(sample, onLink: links.add), Brightness.light));
    expect(recognizerFor(tester, 'web/src/App.tsx'), isNull);
    // 沒有預覽時檔案連結照一般的連結。
    recognizerFor(tester, 'plan.md')!.onTap!();
    expect(links.last, 'file:///tmp/plan.md');
  });

  testWidgets('沒標語言、整段是路徑的程式碼區塊也是檔案小膠囊（網頁端 markFiles 也標它）', (tester) async {
    final files = <String>[];
    await tester.pumpWidget(
      wrap(reply('```\nweb/src/App.tsx\n```\n\n```ts\nweb/src/App.tsx\n```', onFile: files.add), Brightness.light),
    );
    final tappable = [
      for (final rich in tester.widgetList<RichText>(find.byType(RichText)))
        if (rich.text case TextSpan(:final TapGestureRecognizer recognizer)) recognizer,
    ];
    expect(tappable, hasLength(1));
    tappable.single.onTap!();
    expect(files, ['web/src/App.tsx']);
  });

  testWidgets('表格：放得下時照內容的寬度靠左；連每一欄最窄都放不下時左右捲動', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(reply('| a | b |\n|---|---|\n| 1 | 2 |'), Brightness.light));
    expect(find.byType(SingleChildScrollView), findsNothing);
    expect(tester.getSize(find.byType(Table)).width, lessThan(100));
    final wide = List.filled(16, '欄').join(' | ');
    await tester.pumpWidget(
      wrap(reply('| $wide |\n|${List.filled(16, '---').join('|')}|\n| $wide |'), Brightness.light),
    );
    expect(find.byType(SingleChildScrollView), findsOneWidget);
    expect(tester.getSize(find.byType(Table)).width, greaterThan(378));
  });

  group('表格的欄寬', () {
    const brief = '| 项目 | 状态 | 负责 |\n|---|---|---|\n| 登录 | 完成 | 小林 |';
    const labelled =
        '| 项目 | 说明 |\n|---|---|\n'
        '| 登录页面 | 去掉名字前后的空格，并在输入有误时直接在输入框下方提示原因，不再弹出对话框 |\n'
        '| 错误信息 | 统一为完整的句子，写明发生的问题与下一步可以执行的操作 |';
    const long = '这一格写了比较长的说明文字，用来确认每一行不会只剩两三个字';
    const four = '| 方案 | 优点 | 缺点 | 适用情况 |\n|---|---|---|---|\n| $long | $long | $long | $long |';

    testWidgets('全部放得下時照內容的寬度，不撐滿', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(replyAt(narrow, brief), Brightness.light));
      expect(sideways, findsNothing);
      expect(columnsOf(tester), everyElement(closeTo(2 * cellEm + cellPad, 0.5)));
    });

    testWidgets('短標籤加長說明：剛好排滿一屏，標籤不折行，不必左右滑', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(replyAt(narrow, labelled), Brightness.light));
      expect(sideways, findsNothing);
      expect(tester.getSize(find.byType(Table)).width, closeTo(narrow - 2, 0.01));
      expect(linesOf(tester, '登录页面'), 1);
      expect(columnsOf(tester).last, greaterThan(16 * cellEm));
    });

    testWidgets('四欄長內容：表格自己左右捲動，每一欄都是舒適的寬度，頁面不被撐寬；全選拷貝照格子與列分開', (tester) async {
      await phone(tester);
      SelectedContent? selected;
      await tester.pumpWidget(
        wrap(
          SelectionArea(onSelectionChanged: (content) => selected = content, child: replyAt(narrow, four)),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(sideways, findsOneWidget);
      expect(tester.getSize(sideways).width, closeTo(narrow, 0.01));
      expect(columnsOf(tester), everyElement(closeTo(14 * cellEm + cellPad, 0.01)));
      tester.state<SelectableRegionState>(find.byType(SelectableRegion)).selectAll(SelectionChangedCause.keyboard);
      await tester.pump();
      expect(selected?.plainText, '方案\t优点\t缺点\t适用情况\n$long\t$long\t$long\t$long');
    });

    testWidgets('短的欄不佔用可讀的寬度：編號、狀態照內容，剩下的給說明', (tester) async {
      await phone(tester);
      const text = '| # | 状态 | 说明 |\n|---|---|---|\n| 1 | 完成 | $long |\n| 2 | 等待 | $long |';
      await tester.pumpWidget(wrap(replyAt(narrow, text), Brightness.light));
      expect(sideways, findsNothing);
      expect(columnsOf(tester)[1], closeTo(2 * cellEm + cellPad, 0.5));
      expect(linesOf(tester, '状态'), 1);
    });

    testWidgets('英文單字與短的行內程式碼不從中間斷開；太長的一段才斷，說明仍有可讀的寬度', (tester) async {
      await phone(tester);
      const text =
          '| 名称 | 说明 |\n|---|---|\n'
          '| `server/src/main.rs` | 负责 internationalization 的部分，$long |\n'
          '| `npm run build` | $long |';
      await tester.pumpWidget(wrap(replyAt(narrow, text), Brightness.light));
      expect(sideways, findsNothing);
      for (final whole in ['server/src/main.rs', 'npm run build', 'internationalization']) {
        expect(linesOf(tester, whole), 1, reason: whole);
      }

      // 超過舒適的寬度：路徑在斜線處折行，沒有斜線的從中間斷開，都不把說明擠到畫面外。
      for (final path in ['packages/editor/src/commands/format/heading.ts', 'a' * 80]) {
        await tester.pumpWidget(wrap(replyAt(narrow, '| 名称 | 说明 |\n|---|---|\n| `$path` | $long |'), Brightness.light));
        expect(sideways, findsNothing, reason: path);
        expect(linesOf(tester, path), greaterThan(1), reason: path);
        expect(columnsOf(tester).last, greaterThanOrEqualTo(8 * cellEm + cellPad), reason: path);
      }
    });

    testWidgets('寬度跟著字級走：對話字級或系統的文字放大後，每一行的字數不變', (tester) async {
      await phone(tester);
      for (final (size, scale) in [(20.0, 1.0), (14.0, 1.4)]) {
        final em = size * scale * 0.92;
        await tester.pumpWidget(wrap(replyAt(narrow, labelled, size: size, scale: scale), Brightness.light));
        expect(sideways, findsNothing, reason: '$size × $scale');
        expect(linesOf(tester, '登录页面'), 1);
        expect(columnsOf(tester).last, greaterThan(8 * em));
        await tester.pumpWidget(wrap(replyAt(narrow, four, size: size, scale: scale), Brightness.light));
        expect(sideways, findsOneWidget);
        expect(columnsOf(tester), everyElement(closeTo(14 * em + cellPad, 0.01)));
      }
      // 字很大時一欄也不比畫面寬。
      await tester.pumpWidget(wrap(replyAt(narrow, four, size: 28), Brightness.light));
      expect(columnsOf(tester), everyElement(closeTo(narrow - 2, 0.01)));
    });

    testWidgets('輸出途中表格只會變寬，開始左右捲動後不會再變回排滿一屏', (tester) async {
      await phone(tester);
      var width = 0.0;
      var scrolled = false;
      for (var end = four.indexOf('| $long') + 2; end <= four.length; end += 3) {
        await tester.pumpWidget(wrap(replyAt(narrow, four.substring(0, end)), Brightness.light));
        final now = columnsOf(tester).fold(0.0, (sum, width) => sum + width);
        expect(now, greaterThanOrEqualTo(width - 0.01), reason: four.substring(0, end));
        final scrolls = sideways.evaluate().isNotEmpty;
        expect(scrolls || !scrolled, isTrue, reason: four.substring(0, end));
        width = now;
        scrolled = scrolls;
      }
      expect(scrolled, isTrue);
    });

    testWidgets('讀不到的圖不會被欄寬截掉', (tester) async {
      await phone(tester);
      const text = '| 名称 | 截图 |\n|---|---|\n| $long | ![登录页面在手机上输入有误时的提示画面](a.png) |';
      await tester.pumpWidget(wrap(replyAt(narrow, text), Brightness.light));
      expect(linesOf(tester, '登录页面在手机上输入有误时的提示画面'), 1);
    });

    testWidgets('畫成圖片時不捲動：每一欄一起縮到放得下', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(FitMarkdownTables(child: replyAt(narrow, four)), Brightness.light));
      expect(sideways, findsNothing);
      expect(tester.getSize(find.byType(Table)).width, closeTo(narrow - 2, 0.01));
    });
  });

  testWidgets('回覆裡的圖片畫成拿不到圖時的樣子：說明文字，沒有說明時是檔名', (tester) async {
    await tester.pumpWidget(wrap(reply('看 ![截圖](docs/shot.png) 與 ![](a/b/flow.png)'), Brightness.light));
    expect(find.text('截圖'), findsOneWidget);
    expect(find.text('flow.png'), findsOneWidget);
  });

  // `.md pre { font-size: calc(var(--chat-text, 14px) * 0.84) }`：`--chat-text` 只設在對話（`.chat`）上，其他地方（右側欄的
  // Markdown 預覽、派工的回覆）照 14px，跟正文的字級無關；內距 10 12 是固定的 CSS 像素。
  testWidgets('程式碼區塊的字：對話裡照對話字號的 0.84，其他地方固定是 14 的 0.84；電腦上連內距照 desktopPx 換算', (tester) async {
    await phone(tester);
    const text = '正文\n\n```\nreturn 1;\n```';
    final code = find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText() == 'return 1;');
    double size() => (tester.widget<RichText>(code).text as TextSpan).style!.fontSize!;
    // 右側欄的 Markdown 預覽（正文 13）：程式碼照樣是 11.76。
    await tester.pumpWidget(wrap(const MarkdownView(text, fontSize: 13), Brightness.light));
    expect(size(), closeTo(11.76, 0.001));
    // 對話裡（對話字號 16）：16 × 0.84。
    await tester.pumpWidget(wrap(const ChatText(size: 16, child: MarkdownView(text)), Brightness.light));
    expect(size(), closeTo(13.44, 0.001));
    // 電腦（滑鼠操作，畫面放大 14/13）：螢幕上照樣是 11.76，框線 1 加內距 12、10。
    tester.view.reset();
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      wrap(const UiScale(touch: false, child: MarkdownView(text, fontSize: 13)), Brightness.light),
    );
    expect(size() * 14 / 13, closeTo(11.76, 0.001));
    final box = tester.getRect(find.ancestor(of: code, matching: find.byType(Container)).first);
    final drawn = tester.getRect(code);
    expect(drawn.left - box.left, closeTo(13, 0.01));
    expect(drawn.top - box.top, closeTo(11, 0.01));
  });

  testWidgets('全選拷貝：段落、清單項之間接換行，表格的格子之間接 tab；清單的標記與黏住內距的字不會拷進去', (tester) async {
    SelectedContent? selected;
    await tester.pumpWidget(
      wrap(
        SelectionArea(
          onSelectionChanged: (content) => selected = content,
          child: reply('第一段 `web/src/App.tsx` 结尾\n\n1. 一\n2. 二\n\n| a | b |\n|---|---|\n| 1 | 2 |', onFile: (_) {}),
        ),
        Brightness.light,
      ),
    );
    // 選字容器在畫完之後才一層一層登記，等畫面停下來（使用者長按時早就停了）。
    await tester.pumpAndSettle();
    tester.state<SelectableRegionState>(find.byType(SelectableRegion)).selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    expect(selected?.plainText, '第一段 web/src/App.tsx 结尾\n一\n二\na\tb\n1\t2');
  });

  testWidgets('表格內的 <br> 與 <br /> 正常換行、不顯示原始標籤且清除換行前多餘空格', (tester) async {
    await phone(tester);
    const mdTable = '| 项 | 说明 |\n| --- | ---: |\n| 1 | 第一行 <br> 第二行<br />第三行 |';
    await tester.pumpWidget(wrap(reply(mdTable, onFile: (_) {}), Brightness.light));
    await tester.pumpAndSettle();

    final cellFinder = find.byWidgetPredicate(
      (widget) => widget is RichText && widget.text.toPlainText().contains('第一行'),
    );
    expect(cellFinder, findsOneWidget);
    final plain = tester.widget<RichText>(cellFinder).text.toPlainText();
    expect(plain, '第一行\n第二行\n第三行');
    expect(plain, isNot(contains('<br')));
    final paragraph = tester.renderObject<RenderParagraph>(cellFinder);
    final lineTops = paragraph
        .getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: plain.length))
        .map((box) => box.top.round())
        .toSet();
    expect(lineTops.length, 3);
    expect(markdownFindCount(mdTable, '第二行'), 1);

    // 表格內 <br> 折行後的寬度應顯著小於同一串文字未換行的單行寬度。
    final brokenWidth = tester.getSize(find.byType(Table)).width;
    const singleLineTable = '| 项 | 说明 |\n| --- | ---: |\n| 1 | 第一行 第二行 第三行 |';
    await tester.pumpWidget(wrap(reply(singleLineTable, onFile: (_) {}), Brightness.light));
    await tester.pumpAndSettle();
    final singleWidth = tester.getSize(find.byType(Table)).width;
    expect(brokenWidth, lessThan(singleWidth));
  });

  testWidgets('既有 excerpt（wrap: true）在「兩行文字加一張高圖」時仍完整顯示且不出現展開按鈕', (tester) async {
    await phone(tester);
    const md = '第一行文字\n\n第二行文字\n\n![圖表](chart.png)';
    await tester.pumpWidget(
      wrap(
        MarkdownView(
          md,
          richPreview: true,
          richImage: (req) => const SizedBox(key: ValueKey('tall-excerpt-image'), width: 220, height: 180),
          excerpt: (characters: 2000, lines: 6, open: false, wrap: true, toggle: const Text('展开'), fade: null),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('展开'), findsNothing, reason: '文字行數不到 lines、後接高圖時不應出現展開按鈕');
    final imgRect = tester.getRect(find.byKey(const ValueKey('tall-excerpt-image')));
    final mdRect = tester.getRect(find.byType(MarkdownView));
    expect(mdRect.bottom, greaterThanOrEqualTo(imgRect.bottom - 0.5), reason: '高圖必須完整顯示，不可在末行文字處截斷');
  });

  group('對話回覆圖片與文字分行、同段相鄰並排', () {
    Widget fakeImg(String src, {double width = 100, double height = 54}) =>
        SizedBox(key: ValueKey('img-$src'), width: width, height: height);

    Rect paragraphBox(WidgetTester tester, String prefix) {
      final finder = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().startsWith(prefix));
      final rp = tester.renderObject<RenderParagraph>(finder);
      final parent = rp.parent! as RenderBox;
      return parent.localToGlobal(Offset.zero) & parent.size;
    }

    testWidgets('文字緊接圖片、兩張並排（含換行／硬換行相鄰與上緣對齊）、句中圖片：與文字分行且沿用段落間距', (tester) async {
      await phone(tester);
      const md =
          '文字紧接下一行图片\n'
          '![第一张](one.png)\n\n'
          '![并列甲](two-a.png) ![并列乙](two-b.png)  \n![硬换行丙](two-c.png)\n\n'
          '句子前半段 ![句中图](mid.png) 句子后半段。';

      SelectedContent? selected;
      await tester.pumpWidget(
        wrap(
          SelectionArea(
            onSelectionChanged: (c) => selected = c,
            child: MarkdownView(
              md,
              fontSize: 14,
              image: (src, alt, missing) => switch (src) {
                'two-b.png' => fakeImg(src, width: 92, height: 76),
                _ => fakeImg(src, width: 96, height: 52),
              },
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();

      final pTight = paragraphBox(tester, '文字紧接下一行图片');
      final imgOne = tester.getRect(find.byKey(const ValueKey('img-one.png')));
      final imgTwoA = tester.getRect(find.byKey(const ValueKey('img-two-a.png')));
      final imgTwoB = tester.getRect(find.byKey(const ValueKey('img-two-b.png')));
      final imgTwoC = tester.getRect(find.byKey(const ValueKey('img-two-c.png')));
      final pMidBefore = paragraphBox(tester, '句子前半段');
      final imgMid = tester.getRect(find.byKey(const ValueKey('img-mid.png')));
      final pMidAfter = paragraphBox(tester, '句子后半段。');

      const expectedGap = 14 * 0.7;
      for (final r in [imgOne, imgTwoA, pMidBefore, imgMid, pMidAfter]) {
        expect(r.left, closeTo(pTight.left, 0.01));
      }
      // 同段僅隔空白、換行或硬換行的三張圖並排成一排、上緣對齊、水平間距 6。
      expect(imgTwoB.top, closeTo(imgTwoA.top, 0.01));
      expect(imgTwoC.top, closeTo(imgTwoA.top, 0.01));
      expect(imgTwoB.left - imgTwoA.right, closeTo(6.0, 0.01));
      expect(imgTwoC.left - imgTwoB.right, closeTo(6.0, 0.01));

      // 與上下文字及不同段落保持標準段落間距 0.7 * 14 = 9.8（以該排最高的 two-b 底緣起算）。
      expect(imgOne.top - pTight.bottom, closeTo(expectedGap, 0.1));
      expect(imgTwoA.top - imgOne.bottom, closeTo(expectedGap, 0.1));
      expect(pMidBefore.top - imgTwoB.bottom, closeTo(expectedGap, 0.1));
      expect(imgMid.top - pMidBefore.bottom, closeTo(expectedGap, 0.1));
      expect(pMidAfter.top - imgMid.bottom, closeTo(expectedGap, 0.1));

      // 拆開後的下段沒有行首空格，且搜尋與全選文字順序正常。
      final afterRich = tester.widget<RichText>(
        find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('句子后半段')),
      );
      expect(afterRich.text.toPlainText(), '句子后半段。');
      expect(markdownFindCount(md, '句子后半段'), 1);

      tester.state<SelectableRegionState>(find.byType(SelectableRegion)).selectAll(SelectionChangedCause.keyboard);
      await tester.pump();
      expect(selected?.plainText, '文字紧接下一行图片\n句子前半段\n句子后半段。');
    });

    testWidgets('放不下換排、圖＋文字＋圖、跨段不合併', (tester) async {
      await phone(tester);
      // 固定欄寬 320：100 寬的圖片一排最多放 3 張（100 + 6 + 100 + 6 + 100 = 312），第 4 張換到下一排。
      const md =
          '![一](w1.png) ![二](w2.png) ![三](w3.png) ![四](w4.png)\n\n'
          '![前甲](b1.png) ![前乙](b2.png) 中间夹一段文字 ![后甲](a1.png) ![后乙](a2.png)\n\n'
          '![跨段甲](s1.png)\n\n'
          '![跨段乙](s2.png)';

      await tester.pumpWidget(
        wrap(
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 320,
              child: MarkdownView(
                md,
                fontSize: 14,
                image: (src, alt, missing) => switch (src) {
                  'w2.png' => fakeImg(src, width: 100, height: 64),
                  _ => fakeImg(src, width: 100, height: 48),
                },
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();

      // 1. 放不下換排：前三張同排上緣對齊、水平隔 6；第四張換到下一排左對齊，與第一排最高的 w2 底緣隔 6。
      final w1 = tester.getRect(find.byKey(const ValueKey('img-w1.png')));
      final w2 = tester.getRect(find.byKey(const ValueKey('img-w2.png')));
      final w3 = tester.getRect(find.byKey(const ValueKey('img-w3.png')));
      final w4 = tester.getRect(find.byKey(const ValueKey('img-w4.png')));
      expect(w2.top, closeTo(w1.top, 0.01));
      expect(w3.top, closeTo(w1.top, 0.01));
      expect(w2.left - w1.right, closeTo(6.0, 0.01));
      expect(w3.left - w2.right, closeTo(6.0, 0.01));
      expect(w4.left, closeTo(w1.left, 0.01));
      expect(w4.top - w2.bottom, closeTo(6.0, 0.01));

      // 2. 圖、文字、圖：前後圖片各自並排成一排，中間文字自成一段。
      final b1 = tester.getRect(find.byKey(const ValueKey('img-b1.png')));
      final b2 = tester.getRect(find.byKey(const ValueKey('img-b2.png')));
      final midText = paragraphBox(tester, '中间夹一段文字');
      final a1 = tester.getRect(find.byKey(const ValueKey('img-a1.png')));
      final a2 = tester.getRect(find.byKey(const ValueKey('img-a2.png')));
      expect(b2.top, closeTo(b1.top, 0.01));
      expect(b2.left - b1.right, closeTo(6.0, 0.01));
      expect(midText.top - b1.bottom, closeTo(14 * 0.7, 0.1));
      expect(a1.top - midText.bottom, closeTo(14 * 0.7, 0.1));
      expect(a2.top, closeTo(a1.top, 0.01));
      expect(a2.left - a1.right, closeTo(6.0, 0.01));

      // 3. 跨段不合併：即使兩張 100 寬的圖一排放得下，中間有空行就各自成一排並隔段落間距 9.8。
      final s1 = tester.getRect(find.byKey(const ValueKey('img-s1.png')));
      final s2 = tester.getRect(find.byKey(const ValueKey('img-s2.png')));
      expect(s1.left, closeTo(w1.left, 0.01));
      expect(s2.left, closeTo(w1.left, 0.01));
      expect(s2.top - s1.bottom, closeTo(14 * 0.7, 0.1));
    });

    testWidgets('清單項目、引用與表格格子：緊湊清單與引用內相鄰圖片並排並保留縮排，表格格子內圖片留在格內', (tester) async {
      await phone(tester);
      const md =
          '- 清单说明文字\n'
          '  ![清单甲](list-a.png) ![清单乙](list-b.png)\n'
          '  清单后续说明\n\n'
          '> 引用前文 ![引用甲](quote-a.png) ![引用乙](quote-b.png) 引用后文\n\n'
          '| 栏一 | 栏二 |\n'
          '|---|---|\n'
          '| 单元格 ![格内图](cell.png) 同行 | 值 |';

      await tester.pumpWidget(
        wrap(
          MarkdownView(md, fontSize: 14, image: (src, alt, missing) => fakeImg(src, width: 48, height: 28)),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();

      final listBefore = paragraphBox(tester, '清单说明文字');
      final listImgA = tester.getRect(find.byKey(const ValueKey('img-list-a.png')));
      final listImgB = tester.getRect(find.byKey(const ValueKey('img-list-b.png')));
      final listAfter = paragraphBox(tester, '清单后续说明');
      expect(listBefore.left, greaterThan(15), reason: '清單項目具備清單縮排');
      expect(listImgA.left, closeTo(listBefore.left, 0.01), reason: '清單內圖片保留項目縮排');
      expect(listImgB.top, closeTo(listImgA.top, 0.01));
      expect(listImgB.left - listImgA.right, closeTo(6.0, 0.01));
      expect(listAfter.left, closeTo(listBefore.left, 0.01));
      expect(listImgA.top - listBefore.bottom, closeTo(14 * 0.7, 0.1));
      expect(listAfter.top - listImgA.bottom, closeTo(14 * 0.7, 0.1));

      final quoteBefore = paragraphBox(tester, '引用前文');
      final quoteImgA = tester.getRect(find.byKey(const ValueKey('img-quote-a.png')));
      final quoteImgB = tester.getRect(find.byKey(const ValueKey('img-quote-b.png')));
      final quoteAfter = paragraphBox(tester, '引用后文');
      expect(quoteBefore.left, greaterThan(10), reason: '引用具備左內距');
      expect(quoteImgA.left, closeTo(quoteBefore.left, 0.01), reason: '引用內圖片保留引用縮排');
      expect(quoteImgB.top, closeTo(quoteImgA.top, 0.01));
      expect(quoteImgB.left - quoteImgA.right, closeTo(6.0, 0.01));
      expect(quoteImgA.top - quoteBefore.bottom, closeTo(14 * 0.7, 0.1));
      expect(quoteAfter.top - quoteImgA.bottom, closeTo(14 * 0.7, 0.1));

      // 表格格子內的圖片維持在同一個單元格段落內（WidgetSpan），不拆出格子。
      final cellImg = tester.getRect(find.byKey(const ValueKey('img-cell.png')));
      final tableRect = tester.getRect(find.byType(Table));
      expect(tableRect.contains(cellImg.center), isTrue);
      final cellRich = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().contains('单元格') && w.text.toPlainText().contains('同行'),
      );
      expect(cellRich, findsOneWidget);
    });

    testWidgets('連結與粗斜體包裹圖片並排（點擊與鍵盤 Enter）、讀不到圖片同排、不畫的圖不佔位且不留多餘間距；檔案預覽保留行內徽章', (tester) async {
      await phone(tester);
      final openedLinks = <String>[];

      // 1. 連結、粗體連結、斜體與讀不到的圖片相鄰：全部排在同一排、上緣對齊、不與前後文字同行；點擊與鍵盤皆可觸發連結。
      const linkedAndMissing =
          '点击查看 [![架构甲](arch-a.png)](https://example.com/a) '
          '**[![架构乙](arch-b.png)](https://example.com/b)** '
          '*![缺失图](gone.png)* 详情';
      await tester.pumpWidget(
        wrap(
          MarkdownView(
            linkedAndMissing,
            fontSize: 14,
            onLink: openedLinks.add,
            image: (src, alt, missing) => src == 'gone.png' ? missing : fakeImg(src, width: 76, height: 40),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();

      final pClick = paragraphBox(tester, '点击查看');
      final archA = tester.getRect(find.byKey(const ValueKey('img-arch-a.png')));
      final archB = tester.getRect(find.byKey(const ValueKey('img-arch-b.png')));
      final missingBox = tester.getRect(find.ancestor(of: find.text('缺失图'), matching: find.byType(CustomPaint)).first);
      final pTail = paragraphBox(tester, '详情');
      expect(archA.top - pClick.bottom, closeTo(14 * 0.7, 0.1));
      expect(archB.top, closeTo(archA.top, 0.01));
      expect(missingBox.top, closeTo(archA.top, 0.01), reason: '讀不到的圖片替代標記與相鄰圖片同排且上緣對齊');
      expect(archB.left - archA.right, closeTo(6.0, 0.01));
      expect(missingBox.left - archB.right, closeTo(6.0, 0.01));
      expect(pTail.top - archA.bottom, closeTo(14 * 0.7, 0.1));

      await tester.tap(find.byKey(const ValueKey('img-arch-a.png')));
      await tester.pump();
      expect(openedLinks, ['https://example.com/a']);

      // 鍵盤焦點移至第二張連結圖片並按 Enter 觸發。
      final secondFocus = tester.widget<Focus>(
        find.ancestor(of: find.byKey(const ValueKey('img-arch-b.png')), matching: find.byType(Focus)).first,
      );
      secondFocus.focusNode!.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(openedLinks, ['https://example.com/a', 'https://example.com/b']);

      // 2. 不畫的圖（image 回傳 null）：夾在兩張圖中間時不佔位、不留多餘間距；整段略過時不留空行。
      await tester.pumpWidget(
        wrap(
          MarkdownView(
            '![左图](left.png) ![略过](skip.png) ![右图](right.png)',
            fontSize: 14,
            image: (src, alt, missing) => src == 'skip.png' ? null : fakeImg(src, width: 80, height: 40),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      final leftImg = tester.getRect(find.byKey(const ValueKey('img-left.png')));
      final rightImg = tester.getRect(find.byKey(const ValueKey('img-right.png')));
      expect(rightImg.top, closeTo(leftImg.top, 0.01));
      expect(rightImg.left - leftImg.right, closeTo(6.0, 0.01), reason: '被略過的圖片不得留下多餘間距');

      await tester.pumpWidget(
        wrap(MarkdownView('上段文字\n![略过图](skip.png)\n下段文字', fontSize: 14, image: (_, _, _) => null), Brightness.light),
      );
      await tester.pumpAndSettle();
      final skippedGap = paragraphBox(tester, '下段文字').top - paragraphBox(tester, '上段文字').bottom;
      expect(skippedGap, closeTo(14 * 0.7, 0.1));

      await tester.pumpWidget(
        wrap(MarkdownView('仅一段文字\n![末尾略过图](skip.png)', fontSize: 14, image: (_, _, _) => null), Brightness.light),
      );
      await tester.pumpAndSettle();
      final mdOnlyOne = tester.getRect(find.byType(MarkdownView));
      final pOnlyOne = paragraphBox(tester, '仅一段文字');
      expect(mdOnlyOne.height, closeTo(pOnlyOne.height, 0.1), reason: '末尾不畫的圖不得留下空白高度');

      // 3. 檔案預覽（richPreview: true）保留行內小徽章與文字並排在同一行。
      await tester.pumpWidget(
        wrap(
          MarkdownView(
            'Tap-Code ![CI](ci.svg) ![License](lic.svg)',
            fontSize: 14,
            richPreview: true,
            richImage: (req) => SizedBox(key: ValueKey('badge-${req.src}'), width: 52, height: 18),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      final b1 = tester.getRect(find.byKey(const ValueKey('badge-ci.svg')));
      final b2 = tester.getRect(find.byKey(const ValueKey('badge-lic.svg')));
      expect((b1.top - b2.top).abs(), lessThan(1.0), reason: '檔案預覽中的行內徽章應維持同一行並排');
      expect(b2.left, greaterThan(b1.right));
    });
  });
}
