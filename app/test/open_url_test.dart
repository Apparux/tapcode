// 打開外部網址（lib/platform/open_url.dart）：交給系統打開；打不開或不能交出去的網址複製並提示。對話裡的連結
// （MarkdownView 沒給 onLink 時）也走這裡。
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/platform/open_url.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';

import 'flutter_test_config.dart';

// 提示畫在 Navigator 的 Overlay：主題包在 builder 裡，提示才拿得到。
Widget _app(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, navigator) => TapThemeScope(
    brightness: Brightness.light,
    child: DefaultTextStyle.merge(
      style: const TextStyle(fontFamily: testSans),
      child: navigator!,
    ),
  ),
  home: child,
);

/// 換掉交給系統的那一步：記下要打開的網址，照 [result] 回答（丟錯就是 null）。
List<Uri> _launches(bool? result) {
  final opened = <Uri>[];
  final original = urlLauncher;
  addTearDown(() => urlLauncher = original);
  urlLauncher = (uri) async {
    opened.add(uri);
    if (result == null) throw PlatformException(code: 'failed');
    return result;
  };
  return opened;
}

/// 記下放進剪貼簿的字。
List<String> _clipboard(WidgetTester tester) {
  final copied = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return copied;
}

/// 一顆按了就打開 [url] 的鍵。
Widget _opener(String url) => Builder(
  builder: (context) => Center(
    child: GestureDetector(onTap: () => openUrl(context, url), child: const Text('打开')),
  ),
);

void main() {
  test('能交給系統的網址：要有協定；//主機 補上 https:；會在本機執行或讀檔的協定不交出去', () {
    expect(externalUri('https://github.com/a/b/pull/12'), Uri.parse('https://github.com/a/b/pull/12'));
    expect(externalUri(' http://100.64.0.1:3001/x '), Uri.parse('http://100.64.0.1:3001/x'));
    expect(externalUri('//example.com/docs'), Uri.parse('https://example.com/docs'));
    expect(externalUri('mailto:someone@example.com'), Uri.parse('mailto:someone@example.com'));
    expect(externalUri('#段落'), isNull);
    expect(externalUri('docs/README.md'), isNull);
    expect(externalUri('https:foo'), isNull);
    expect(externalUri('javascript:alert(1)'), isNull);
    expect(externalUri('JavaScript:alert(1)'), isNull);
    expect(externalUri('data:text/html,hi'), isNull);
    expect(externalUri('file:///etc/passwd'), isNull);
    expect(externalUri('vbscript:x'), isNull);
  });

  testWidgets('打開了就不複製、不提示', (tester) async {
    final opened = _launches(true);
    final copied = _clipboard(tester);
    await tester.pumpWidget(_app(_opener('https://example.com/docs')));
    await tester.tap(find.text('打开'));
    await tester.pump();
    expect(opened, [Uri.parse('https://example.com/docs')]);
    expect(copied, isEmpty);
    expect(find.text(openFailedNotice), findsNothing);
  });

  for (final (name, result) in [('系統說打不開', false), ('交給系統時出錯', null)]) {
    testWidgets('$name：複製網址並提示', (tester) async {
      final opened = _launches(result);
      final copied = _clipboard(tester);
      await tester.pumpWidget(_app(_opener('https://example.com/docs')));
      await tester.tap(find.text('打开'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(opened, hasLength(1));
      expect(copied, ['https://example.com/docs']);
      expect(find.text(openFailedNotice), findsOneWidget);
      // 提示 3.2 秒後淡掉。
      await tester.pump(const Duration(seconds: 4));
    });
  }

  testWidgets('不能交出去的網址不交給系統，直接複製', (tester) async {
    final opened = _launches(true);
    final copied = _clipboard(tester);
    await tester.pumpWidget(_app(_opener('javascript:alert(1)')));
    await tester.tap(find.text('打开'));
    await tester.pump();
    expect(opened, isEmpty);
    expect(copied, ['javascript:alert(1)']);
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('對話裡的連結：沒給 onLink 時交給系統打開', (tester) async {
    final opened = _launches(true);
    await tester.pumpWidget(_app(const SingleChildScrollView(child: MarkdownView('看 https://example.com/docs 的说明'))));
    final rich = tester.widgetList<RichText>(find.byType(RichText));
    TapGestureRecognizer? link;
    for (final text in rich) {
      text.text.visitChildren((span) {
        if (span is TextSpan && span.text == 'https://example.com/docs' && span.recognizer is TapGestureRecognizer) {
          link = span.recognizer as TapGestureRecognizer;
        }
        return true;
      });
    }
    expect(link, isNotNull);
    link!.onTap!();
    await tester.pump();
    expect(opened, [Uri.parse('https://example.com/docs')]);
  });
}
