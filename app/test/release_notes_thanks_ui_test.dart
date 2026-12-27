// App 內更新日誌中感謝貢獻者連結的畫面測試：
// 驗證點擊 `@帳號` 呼叫 openUrl 開啟固定 GitHub 主頁、讀屏具連結語意、反例維持純文字、換行後次要顏色保留；
// 設定 EXPORT_THANKS_SHOTS_DIR 時另匯出電腦／手機 × 淺色／深色四張真實 UpdatePage 更新日誌截圖。
import 'dart:io' show Directory, File, Platform;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/pages/settings/update_page.dart' show buildReleaseNoteText;
import 'package:tap_code/platform/open_url.dart';
import 'package:tap_code/theme/theme.dart';

import 'settings_test.dart' show open, openCoreTab, tapText;

const _now = 1800000000000;

const _notes = '''
### Changelog

## pre-0.0.9 · Dec 24
- Fixed terminal paste issue (thanks to @rikkely)
- Improved multi-author attribution (thanks to @alice-dev, @bob2, and @carol)
- Support typing @ to reference files and upgraded @types/node

### 更新日志

## pre-0.0.9 · 12月24日
- 修复终端粘贴问题（感谢 @rikkely 的贡献）
- 支持多位贡献者致谢（感谢 @alice-dev、@bob2 和 @carol 的贡献）
- 支持输入 @ 引用文件并升级 @types/node，联系 support@example.com 获取帮助
''';

Map<String, Object?> _updateResponse(String notes) => {
  'available': true,
  'channel': 'preview',
  'installed': {'version': '0.0.9-preview.1', 'channel': 'preview', 'web': '480', 'server': '280'},
  'check': {'checkedAt': _now - 60000},
  'latest': {'version': '0.0.9-preview.1', 'channel': 'preview', 'notes': notes, 'releaseNotes': notes, 'newer': false},
  'download': {'state': 'idle'},
};

List<TextSpan> _collectSpans(InlineSpan root) {
  final out = <TextSpan>[];
  root.visitChildren((span) {
    if (span is TextSpan) out.add(span);
    return true;
  });
  return out;
}

void main() {
  testWidgets('更新日誌點擊感謝的貢獻者開啟對應 GitHub 主頁，讀屏念成連結，反例維持純文字且保留換行次要顏色', (tester) async {
    final opened = <Uri>[];
    final original = urlLauncher;
    addTearDown(() => urlLauncher = original);
    urlLauncher = (uri) async {
      opened.add(uri);
      return true;
    };

    final semanticsHandle = tester.ensureSemantics();
    try {
      await open(
        tester,
        desktop: true,
        section: SectionId.update,
        extra: (method, path, _) => switch ((method, path)) {
          ('GET', '/system/update') => _updateResponse(_notes),
          _ => null,
        },
      );
      await openCoreTab(tester);

      // 確認單人與多人感謝條目皆呈現為可點擊連結，點擊後開啟對應 GitHub 主頁。
      final singleFinder = find.textContaining('修复终端粘贴问题', findRichText: true);
      expect(singleFinder, findsOneWidget);
      final singleRich = tester.widget<RichText>(singleFinder);
      final singleLinks = _collectSpans(singleRich.text).where((s) => s.recognizer != null).toList();
      expect(singleLinks.map((s) => s.text), ['@rikkely']);

      // 透過 RenderParagraph 計算連結文字的實際螢幕位置並以真實點擊觸發。
      final paragraph = tester.renderObject<RenderParagraph>(singleFinder);
      final plain = singleRich.text.toPlainText();
      final idx = plain.indexOf('@rikkely');
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: idx, extentOffset: idx + '@rikkely'.length),
      );
      expect(boxes, isNotEmpty);
      final tapPoint = paragraph.localToGlobal(boxes.first.toRect().center);
      await tester.tapAt(tapPoint);
      await tester.pump();
      expect(opened, [Uri.parse('https://github.com/rikkely')]);

      // 讀屏節點標記為連結（isLink）。
      final linkNode = tester.getSemantics(singleFinder);
      var hasLinkChild = false;
      linkNode.visitChildren((child) {
        final data = child.getSemanticsData();
        if (data.label == '@rikkely' && data.flagsCollection.isLink) {
          hasLinkChild = true;
        }
        return true;
      });
      expect(hasLinkChild, isTrue);

      // 多人感謝條目：每位貢獻者皆可開啟對應主頁。
      final multiFinder = find.textContaining('支持多位贡献者致谢', findRichText: true);
      expect(multiFinder, findsOneWidget);
      final multiLinks = _collectSpans(tester.widget<RichText>(multiFinder).text)
          .where((s) => s.recognizer != null)
          .toList();
      expect(multiLinks.map((s) => s.text), ['@alice-dev', '@bob2', '@carol']);
      (multiLinks[1].recognizer! as TapGestureRecognizer).onTap!();
      await tester.pump();
      expect(opened.last, Uri.parse('https://github.com/bob2'));

      // 反例條目（输入 @ 引用文件、@types/node、support@example.com）無任何可點擊連結。
      final plainFinder = find.textContaining('支持输入 @ 引用文件', findRichText: true);
      expect(plainFinder, findsOneWidget);
      final plainWidget = tester.widget(plainFinder);
      if (plainWidget is RichText) {
        expect(_collectSpans(plainWidget.text).where((s) => s.recognizer != null), isEmpty);
      }

      // 切換到 English：英文 thanks to 同樣可點擊。
      await tapText(tester, 'English');
      final enFinder = find.textContaining('Fixed terminal paste issue', findRichText: true);
      expect(enFinder, findsOneWidget);
      final enLinks = _collectSpans(tester.widget<RichText>(enFinder).text).where((s) => s.recognizer != null).toList();
      expect(enLinks.map((s) => s.text), ['@rikkely']);
      (enLinks.single.recognizer! as TapGestureRecognizer).onTap!();
      await tester.pump();
      expect(opened.last, Uri.parse('https://github.com/rikkely'));
    } finally {
      semanticsHandle.dispose();
    }
  });

  testWidgets('舊版中英雙行更新記錄保留換行後次要顏色，且兩行貢獻者皆為連結顏色', (tester) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: TapThemeScope(
          brightness: Brightness.light,
          child: Builder(
            builder: (context) {
              final c = TapTheme.colorsOf(context);
              return buildReleaseNoteText(
                '修复连接恢复（感谢 @rikkely 的贡献）\nFixed reconnect flow (thanks to @rikkely)',
                TapText.sans(12, height: 18, color: c.fg2),
                c.mutedFg,
              );
            },
          ),
        ),
      ),
    );

    final bilingualFinder = find.textContaining('Fixed reconnect flow', findRichText: true);
    expect(bilingualFinder, findsOneWidget);
    final ctx = tester.element(bilingualFinder);
    final colors = TapTheme.colorsOf(ctx);
    final spans = _collectSpans(tester.widget<RichText>(bilingualFinder).text);
    final firstLinePlain = spans.firstWhere((s) => (s.text ?? '').contains('修复连接恢复'));
    expect(firstLinePlain.style?.color, colors.fg2);
    final secondLinePlain = spans.firstWhere((s) => (s.text ?? '').contains('Fixed reconnect flow'));
    expect(secondLinePlain.style?.color, colors.mutedFg);
    final linked = spans.where((s) => s.recognizer != null).toList();
    expect(linked, hasLength(2));
    for (final span in linked) {
      expect(span.style?.color, colors.link);
    }
    // 卸載時釋放手勢辨識器，無例外。
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  final shotDir = Platform.environment['EXPORT_THANKS_SHOTS_DIR'];
  if (shotDir != null && shotDir.isNotEmpty) {
    for (final desktop in [true, false]) {
      for (final brightness in Brightness.values) {
        final name = '${desktop ? 'desktop' : 'phone'}-${brightness.name}';
        testWidgets('匯出更新日誌截圖：$name', (tester) async {
          final size = desktop ? const Size(1280, 860) : const Size(390, 844);
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);

          await open(
            tester,
            desktop: desktop,
            brightness: brightness,
            section: SectionId.update,
            extra: (method, path, _) => switch ((method, path)) {
              ('GET', '/system/update') => _updateResponse(_notes),
              _ => null,
            },
          );
          await openCoreTab(tester);
          // 捲動使「更新日志」區塊完整落在畫面中。
          final logFinder = find.text('更新日志');
          if (logFinder.evaluate().isNotEmpty) {
            await tester.ensureVisible(logFinder);
            await tester.pump(const Duration(milliseconds: 200));
          }

          final image = await tester.runAsync(() => captureImage(find.byType(MaterialApp).evaluate().single));
          final bytes = await tester.runAsync(() => image!.toByteData(format: ui.ImageByteFormat.png));
          image!.dispose();
          final dir = Directory(shotDir);
          if (!dir.existsSync()) dir.createSync(recursive: true);
          File('$shotDir/release-notes-thanks-$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
        });
      }
    }
  }
}
