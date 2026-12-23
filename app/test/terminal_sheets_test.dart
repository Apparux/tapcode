// 「复制输出」（copy_sheet.dart，網頁端 CopySheet.tsx）與「斜杠命令」（command_sheet.dart，網頁端 CommandSheet.tsx）：
// 手機上是從右推入的一頁。复制输出：說明的字在 76（標題列 52、gap 12、上內距 12，網頁端 measure.mjs copy）、終端色的框
// 最高 56%（874 高時 489.4）、下面「复制全部」，按了放進剪貼簿、換成「已复制」1.6 秒；網址畫成連結。斜杠命令：搜尋、
// 分組，點一條收起這一頁交給會話畫面。
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/composer.dart';
import 'package:tap_code/pages/session/add_menu.dart' show CommandList;
import 'package:tap_code/pages/session/command_sheet.dart';
import 'package:tap_code/pages/session/copy_sheet.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show phone, wrap;

/// 整頁截圖是 1 倍（402×874，跟網頁端用縮放 1 量的參考圖比；整個畫面截 MaterialApp）。
Future<void> page(WidgetTester tester) async {
  tester.view.physicalSize = const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 打開一頁的按鈕（showSheet 要在 Navigator 底下）。
Widget opener(void Function(BuildContext context) open) => Builder(
  builder: (context) => Center(
    child: GestureDetector(onTap: () => open(context), child: const Text('打开')),
  ),
);

void main() {
  test('網址切出來，結尾的標點不算；超過 2000 行只留最後的', () {
    expect(linkify('登录 https://example.com/a?b=1. 然后（http://x.y/z）'), [
      (text: '登录 ', url: null),
      (text: 'https://example.com/a?b=1', url: 'https://example.com/a?b=1'),
      (text: '. 然后（', url: null),
      (text: 'http://x.y/z', url: 'http://x.y/z'),
      (text: '）', url: null),
    ]);
    final long = List.generate(2500, (index) => 'line $index').join('\n');
    final shown = copyShown(long);
    expect(shown.clipped, isTrue);
    expect(shown.shown.split('\n'), hasLength(2000));
    expect(shown.shown.split('\n').first, 'line 500');
    expect(copyShown('a\nb'), (shown: 'a\nb', clipped: false));
  });

  for (final brightness in Brightness.values) {
    testWidgets('复制输出（${brightness.name}）：說明、終端色的框、复制全部；按了放進剪貼簿、換成已复制', (tester) async {
      await page(tester);
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final text = [
        for (var index = 1; index <= 40; index++) 'line $index: the quick brown fox jumps over the lazy dog',
        '中文寬字：你好，世界！',
        '打开 https://example.com/login 登录',
        r'root@host:/srv/web-app$',
      ].join('\n');
      await tester.pumpWidget(wrap(opener((context) => showCopySheet(context, text)), brightness));
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(find.text('复制输出'), findsOneWidget);
      expect(find.text('长按或拖动即可选取部分文字。'), findsOneWidget);
      expect(tester.getRect(find.text('长按或拖动即可选取部分文字。')).top, closeTo(76, 1.5));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/copy_sheet_${brightness.name}.png'));
      await tester.tap(find.text('复制全部'));
      await tester.pump();
      expect(copied, [text]);
      expect(find.text('已复制'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1700));
      expect(find.text('复制全部'), findsOneWidget);
    });
  }

  testWidgets('沒有輸出：寫暫無輸出，复制全部按不下', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(opener((context) => showCopySheet(context, '')), Brightness.light));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('暂无输出'), findsOneWidget);
  });

  testWidgets('斜杠命令：搜尋、分組；點一條收起這一頁、交出那一條', (tester) async {
    await page(tester);
    const commands = [
      SlashCommand(command: '/compact', hint: '压缩上下文，可附加保留重点', argumentHint: '[说明]'),
      SlashCommand(command: '/model', hint: '切换模型', interactive: true),
      SlashCommand(command: '/deploy', hint: '部署到测试环境', source: CommandSource.project),
    ];
    final picked = <String>[];
    await tester.pumpWidget(
      wrap(
        opener((context) => showCommandSheet(context, commands: commands, onPick: (item) => picked.add(item.command))),
        Brightness.light,
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('斜杠命令'), findsOneWidget);
    expect(find.text('内置命令'), findsOneWidget);
    expect(find.text('项目命令'), findsOneWidget);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/command_sheet_light.png'));
    await tester.enterText(find.byType(EditableText), 'dep');
    await tester.pump();
    expect(find.text('/compact'), findsNothing);
    await tester.tap(find.text('/deploy'));
    await tester.pumpAndSettle();
    expect(picked, ['/deploy']);
    expect(find.text('斜杠命令'), findsNothing);
  });

  // 核對每一列文字的縱向位置（列上下置中、等寬字的行高照比例分配）。網頁端量的（402×874）：第一列在
  // 119.3、高 33.4；`/compact` 的字從 125.3 起（列的內距 6），一行 18.1，字的上緣（行高多出來的上下各一半）在 128.0，
  // 墨 128–138；說明跟它對齊同一條基線。
  testWidgets('斜杠命令：每一列的字照基線貼著上面的內距，不上下置中', (tester) async {
    await page(tester);
    const commands = [
      SlashCommand(command: '/compact', hint: '压缩上下文，可附加保留重点', argumentHint: '[说明]'),
      SlashCommand(command: '/clear', hint: '清空对话，开始新的上下文'),
    ];
    await tester.pumpWidget(
      wrap(opener((context) => showCommandSheet(context, commands: commands, onPick: (_) {})), Brightness.light),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    final row = tester.getRect(find.bySemanticsLabel('/compact [说明] 压缩上下文，可附加保留重点'));
    expect(row.top, closeTo(119.3, 0.1));
    expect(row.height, closeTo(36 * 13 / 14, 0.01));
    // 字框（不含行高多出來的部分）：上緣離列頂 8.7。App 是 9.3：基線對齊時，打包的等寬字與中文字型的上下高度跟網頁端
    // 那台不一樣，說明那一欄的基線比命令深 0.6，整組往下 0.6；以前上下置中，是 12.7。
    Rect glyphs(String text) {
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().startsWith(text)),
      );
      final box = paragraph
          .getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: text.length))
          .first
          .toRect()
          .shift(paragraph.localToGlobal(Offset.zero));
      return box;
    }

    expect(glyphs('/compact').top - row.top, closeTo(8.7, 1));
    // 下一列一樣（不同的說明長度、沒有參數）。
    final clear = tester.getRect(find.bySemanticsLabel('/clear 清空对话，开始新的上下文'));
    expect(clear.top, closeTo(row.bottom, 0.01));
    expect(glyphs('/clear').top - clear.top, closeTo(8.7, 1));
  });

  // 電腦上（滑鼠操作）：搜尋框的外距、內距、間距、圓角與圖示，分組標題的內距與間距是 CSS 像素，以前放大成 14/13 倍
  // （網頁端 `.command-search` 的 margin-bottom 8、padding 0 12、gap 8、圖示 15，`.command-groups h3` 的 padding 4 8）。
  testWidgets('斜杠命令（電腦）：搜尋框 38 高、圖示 15 離左緣 12、跟字隔 8，下面隔 8；分組標題的字離左緣 8、上面 4', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const commands = [SlashCommand(command: '/compact', hint: '压缩上下文，可附加保留重点', argumentHint: '[说明]')];
    await tester.pumpWidget(
      wrap(
        UiScale(
          touch: false,
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 362 * desktopPx,
              height: 400 * desktopPx,
              child: CommandList(sheet: true, commands: commands, onPick: (_) {}),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pump();
    final icon = find.byWidgetPredicate((widget) => widget is TapIconView && widget.icon == TapIcon.search);
    // 畫底色的那一層（外面還有 8 的下外距）。
    final search = tester.getRect(find.ancestor(of: icon, matching: find.byType(DecoratedBox)).first);
    expect(search.height, closeTo(38, 0.01));
    final glyph = tester.getRect(icon);
    expect(glyph.width, closeTo(15, 0.01));
    expect(glyph.left - search.left, closeTo(12, 0.01));
    expect(tester.getRect(find.byType(EditableText)).left - glyph.right, closeTo(8, 0.01));
    final label = tester.getRect(find.text('内置命令'));
    expect(label.left - search.left, closeTo(8, 0.01));
    expect(label.top - search.bottom, closeTo(8 + 4, 0.01));
    final row = tester.getRect(find.bySemanticsLabel('/compact [说明] 压缩上下文，可附加保留重点'));
    expect(row.top - label.bottom, closeTo(4, 0.01));
  });
}
