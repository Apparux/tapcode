// 對話模式程式碼區塊的快捷複製按鈕與折行精準對齊行號測試（含桌面／手機、淺色／深色截圖驗收）。
import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, SelectionArea, ThemeData;
import 'package:tap_code/plugins/code_highlight/spans.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart' show MarkdownView, codeBlockLineStarts;

import 'flutter_test_config.dart' show testSans;

Widget _host(Widget child, {required Brightness brightness}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(fontFamily: testSans, brightness: brightness),
    builder: (context, inner) => TapThemeScope(
      brightness: brightness,
      child: DefaultTextStyle.merge(
        style: const TextStyle(fontFamily: testSans, decoration: TextDecoration.none),
        child: inner ?? const SizedBox.shrink(),
      ),
    ),
    home: Builder(
      builder: (context) => ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: SelectionArea(child: child),
      ),
    ),
  );
}

const _sampleMarkdown = '''
下面是一个带自动折行与空行的 Rust 示例：

```rust
fn main() {
    let greeting = "这是一段故意写得很长的字符串，用来验证手机窄屏自动折行时左侧行号依然精准对齐到下一逻辑行";
    println!("{greeting}");

    for idx in 1..=10 {
        let squared = idx * idx;
        println!("line {idx}: {squared}");
    }
    let done = true;
    assert!(done);
}
```

以及一段未标注语言的命令输出：

```
cargo test --lib teams::tests
flutter test test/markdown_code_block_test.dart
```
''';

void main() {
  test('codeBlockLineStarts 精準計算各邏輯行起點偏移', () {
    expect(codeBlockLineStarts(''), isEmpty);
    expect(codeBlockLineStarts('single'), [0]);
    expect(codeBlockLineStarts('a\nb\nc'), [0, 2, 4]);
    expect(codeBlockLineStarts('a\n\nc'), [0, 2, 3]);
    expect(codeBlockLineStarts('a\n'), [0, 2]);
  });

  testWidgets('代码块支持快捷复制原始代码、状态反馈，且顶栏不参与文字选取', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

    const md = '''
```dart
void main() {
\tprint('hello');
}
```

```
echo ok
```

```txt
```
''';

    await tester.pumpWidget(
      _host(
        const Padding(
          padding: EdgeInsets.all(20),
          child: MarkdownView(md, codeBlockTools: true),
        ),
        brightness: Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    // 兩個非空程式碼塊各自有標頭與複製按鈕；空程式碼塊不顯示標頭。
    expect(find.text('dart'), findsOneWidget);
    expect(find.text('代码'), findsOneWidget);
    expect(find.text('txt'), findsNothing);
    expect(find.text('复制'), findsNWidgets(2));

    // 標頭文字與「复制」按鈕皆包在 SelectionContainer.disabled 裡，不參與文字選取。
    final headerParagraph = tester.renderObject<RenderParagraph>(
      find.descendant(of: find.text('dart'), matching: find.byType(RichText)),
    );
    expect(headerParagraph.registrar, isNull);
    final copyParagraph = tester.renderObject<RenderParagraph>(
      find.descendant(of: find.text('复制').first, matching: find.byType(RichText)),
    );
    expect(copyParagraph.registrar, isNull);

    // 點擊第一個「复制」按鈕，驗證寫入剪貼簿的是原始程式碼（保留 tab、不含行號與語言名稱）。
    await tester.tap(find.text('复制').first);
    await tester.pump();
    expect(copied, "void main() {\n\tprint('hello');\n}");
    expect(find.text('已复制'), findsOneWidget);
    expect(find.text('复制'), findsOneWidget);

    // 逾時後自動恢復為「复制」。
    await tester.pump(const Duration(milliseconds: 1900));
    expect(find.text('已复制'), findsNothing);
    expect(find.text('复制'), findsNWidgets(2));

    // 點擊第二個無語言程式碼塊的「复制」。
    await tester.tap(find.text('复制').last);
    await tester.pump();
    expect(copied, 'echo ok');
    expect(tester.takeException(), isNull);
  });

  for (final desktop in [true, false]) {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets('多视口渲染代码块行号与快捷复制（${desktop ? 'desktop' : 'mobile'}-${brightness.name}）', (tester) async {
        final size = desktop ? const Size(920, 680) : const Size(390, 844);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          _host(
            SingleChildScrollView(
              padding: EdgeInsets.all(desktop ? 24 : 14),
              child: const MarkdownView(
                _sampleMarkdown,
                codeBlockTools: true,
                highlight: highlightCode,
              ),
            ),
            brightness: brightness,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('rust'), findsOneWidget);
        expect(find.text('代码'), findsOneWidget);
        expect(find.text('复制'), findsNWidgets(2));

        if (Platform.environment['TAP_CODE_BLOCK_SHOTS'] case final dir?) {
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('$dir/${desktop ? 'desktop' : 'mobile'}-${brightness.name}.png'),
          );
        }
        expect(tester.takeException(), isNull);
      });
    }
  }
}
