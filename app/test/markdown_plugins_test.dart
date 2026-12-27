// 插件給 Markdown 加的畫法（lib/ui/markdown_plugins.dart）：公式的語法搬自 web/src/markdown.test.ts 的「插件加的畫法」（同樣的
// 預期值，佔位換成 App 的 math、mathblock 元素），程式碼上色與公式接上 MarkdownView 之後的樣子；截圖跟網頁端量的 markdown
// 情境比（測試後端的「代码高亮」開著，參考圖裡的程式碼有上色）。
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_math_fork/flutter_math.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:tap_code/plugins/code_highlight/spans.dart';
import 'package:tap_code/plugins/diagrams/math.dart';
import 'package:tap_code/plugins/diagrams/mermaid.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/code_tones.dart' show codeTones;
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/markdown_plugins.dart';

import 'login_test.dart' show phone, wrap;
import 'markdown_test.dart' show reply, sample, shot;

/// 照網頁端的寫法寫出 HTML：行內的公式是 `<span class="md-math">`（`$$`、`\[` 的加 is-display），單獨成段的是
/// `<div class="md-math is-display">`。
String render(String text) => md.HtmlRenderer()
    .render(parseMarkdown(text, math: true))
    .replaceAllMapped(
      RegExp(r'<math display="(1?)">([\s\S]*?)</math>'),
      (m) => '<span class="md-math${m[1] == '1' ? ' is-display' : ''}">${m[2]}</span>',
    )
    .replaceAllMapped(
      RegExp(r'<mathblock>([\s\S]*?)</mathblock>'),
      (m) => '<div class="md-math is-display">${m[1]}</div>',
    );

/// KaTeX 的字型（flutter_math_fork 帶的）：截圖裡的公式才不是方塊（share_image_test 的卡片也用）。
Future<void> loadKatexFonts() async {
  const fonts = {
    'Main': ['Regular', 'Bold', 'Italic', 'BoldItalic'],
    'Math': ['Italic', 'BoldItalic'],
    'AMS': ['Regular'],
    'Size1': ['Regular'],
    'Size2': ['Regular'],
    'Size3': ['Regular'],
    'Size4': ['Regular'],
  };
  for (final MapEntry(key: family, value: styles) in fonts.entries) {
    final loader = FontLoader('packages/flutter_math_fork/KaTeX_$family');
    for (final style in styles) {
      loader.addFont(rootBundle.load('packages/flutter_math_fork/lib/katex_fonts/fonts/KaTeX_$family-$style.ttf'));
    }
    await loader.load();
  }
}

/// 跟 tool/spec/mermaid.mjs 的網頁端參考圖同一份。
const _flow = 'graph TD\n  A[收到需求] --> B{要改接口吗}\n  B -->|是| C[先改后端]\n  B -->|否| D[只改页面]\n  C --> E[两边一起测试]\n  D --> E';
const _sequence = 'sequenceDiagram\n  participant 手机\n  participant 后端\n  手机->>后端: 发送消息\n  后端-->>手机: 回复';

void main() {
  setUpAll(loadKatexFonts);
  tearDown(() => markdownPlugins.value = const MarkdownPlugins());

  group('公式的語法', () {
    test('公式畫成 math，金額不會被當成公式', () {
      expect(render('質能 \$E=mc^2\$ 成立'), contains('<span class="md-math">E=mc^2</span>'));
      expect(render('价格是 \$5 和 \$10'), isNot(contains('md-math')));
      expect(render('区间 \$5-\$10 都行'), isNot(contains('md-math')));
      expect(render('环境变量 \$HOME 和 \$PATH'), isNot(contains('md-math')));
      expect(render(r'行内 \(a+b\) 与 \[c\]'), contains('<span class="md-math">a+b</span>'));
      expect(render(r'行内 \(a+b\) 与 \[c\]'), contains('<span class="md-math is-display">c</span>'));
      expect(
        render('\$\$\n\\int_0^1 x\\,dx\n\$\$'),
        contains('<div class="md-math is-display">\\int_0^1 x\\,dx</div>'),
      );
      expect(render('`\$a\$` 是代码'), isNot(contains('md-math')));
    });

    test('沒開插件時照原文', () {
      expect(md.HtmlRenderer().render(parseMarkdown('\$E=mc^2\$')), startsWith('<p>\$E=mc^2\$</p>'));
    });

    test('單獨成段的公式：同一行結尾、跨好幾行、可以打斷段落；找不到結尾的照段落', () {
      expect(render('\$\$a+b\$\$'), startsWith('<div class="md-math is-display">a+b</div>'));
      expect(
        render('前一段\n\$\$\nx\n\$\$'),
        allOf(startsWith('<p>前一段</p>'), contains('<div class="md-math is-display">x</div>')),
      );
      expect(render('\$\$\nx\n\ny\n\$\$'), startsWith('<div class="md-math is-display">x\n\ny</div>'));
      expect(render('\$\$ 没有结尾'), isNot(contains('md-math is-display')));
    });
  });

  testWidgets('接上「代码高亮」：程式碼區塊照語言上色，換了插件就重畫', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(reply('```ts\nconst a = 1;\n```'), Brightness.light));
    InlineSpan code() => tester
        .widgetList<RichText>(find.byType(RichText))
        .firstWhere((rich) => rich.text.toPlainText().contains('const a'))
        .text;
    expect((code() as TextSpan).text, 'const a = 1;');
    markdownPlugins.value = const MarkdownPlugins(highlight: highlightCode);
    await tester.pump();
    final colored = <Color?>[];
    code().visitChildren((span) {
      if (span is TextSpan && span.text == 'const') colored.add(span.style?.color);
      return true;
    });
    // 官方配色用淡底的一組語法色（ui/code_tones.dart）。
    expect(colored, [codeTones(TapColors.light, dark: false).hlKeyword]);
  });

  testWidgets('接上「图表与公式」：公式畫成數學式，寫法有誤時照原文、紅字', (tester) async {
    await phone(tester);
    markdownPlugins.value = const MarkdownPlugins(math: mathView);
    await tester.pumpWidget(wrap(reply('質能 \$E=mc^2\$ 成立\n\n\$\$\n\\frac{a}{b\n\$\$'), Brightness.light));
    await tester.pump();
    expect(find.byType(Math), findsNWidgets(2));
    final error = tester.widget<Text>(find.text('\\frac{a}{b'));
    expect(error.style?.color, mathErrorColor);
  });

  testWidgets('接上「图表与公式」：```mermaid 畫成圖（點了放大看），寫法有誤時照原文', (tester) async {
    await phone(tester);
    markdownPlugins.value = const MarkdownPlugins(blocks: {'mermaid': mermaidBlock});
    await tester.pumpWidget(wrap(reply('```mermaid\ngraph TD\n  A[开始] --> B{能用吗}\n```'), Brightness.light));
    await tester.pump();
    expect(find.byType(MermaidFigure), findsOneWidget);
    expect(find.bySemanticsLabel('放大看图'), findsOneWidget);
    expect(find.text('写法有误，先显示原文'), findsNothing);
    await tester.pumpWidget(wrap(reply('```mermaid\ngraph TD\n  A[开始 --> \n```'), Brightness.light));
    await tester.pump();
    expect(find.text('写法有误，先显示原文'), findsOneWidget);
    // 其他語言照程式碼區塊。
    await tester.pumpWidget(wrap(reply('```js\nlet a\n```'), Brightness.light));
    expect(find.byType(MermaidFigure), findsNothing);
  });

  for (final brightness in Brightness.values) {
    testWidgets('Mermaid 圖表（${brightness.name}）', (tester) async {
      await phone(tester);
      markdownPlugins.value = const MarkdownPlugins(blocks: {'mermaid': mermaidBlock});
      await tester.pumpWidget(
        wrap(reply('流程：\n\n```mermaid\n$_flow\n```\n\n时序：\n\n```mermaid\n$_sequence\n```'), brightness),
      );
      await tester.pump();
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/markdown_mermaid_${brightness.name}.png'));
    });

    testWidgets('格式示例（插件開著：程式碼上色、公式）（${brightness.name}）', (tester) async {
      await phone(tester);
      markdownPlugins.value = const MarkdownPlugins(highlight: highlightCode, math: mathView);
      await tester.pumpWidget(
        wrap(
          reply(
            '$sample\n\n'
            '## 公式\n\n'
            '质能方程 \$E=mc^2\$ 写在句子里，单独成段的：\n\n'
            '\$\$\n\\int_0^1 x^2\\,dx = \\frac{1}{3}\n\$\$\n\n'
            '```diff\n- 旧的一行\n+ 新的一行\n```',
          ),
          brightness,
        ),
      );
      await tester.pump();
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/markdown_plugins_${brightness.name}.png'));
    });
  }
}
