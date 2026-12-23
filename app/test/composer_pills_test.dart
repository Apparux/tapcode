// 輸入卡裡的上傳小膠囊（lib/pages/session/composer_pills.dart）：上傳引用畫成行內的小膠囊、點了交出那一個（不搶焦點）、退格
// 整顆刪掉、游標不停在中間、打字與拼音組字時草稿跟著輸入框、貼上的引用變成小膠囊、拷貝與剪下拷出引用本身、送出前在引用
// 前後補空白、縮圖，以及截圖（淺色、深色，跟網頁端 app/tool/spec/measure.mjs 的 pill 情境比）。
import 'dart:ui' as ui;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/composer.dart' show Pill;
import 'package:tap_code/pages/session/composer_pills.dart';
import 'package:tap_code/ui/option_menu.dart' show ChipLook, OptionChip;

import 'composer_test.dart' show Harness, shot;
import 'golden_tones.dart';
import 'login_test.dart' show enabled, phone, wrap;

const image = '@.tap-code/uploads/shot-1a2b3c.png';
const file = '@.tap-code/uploads/notes-4d5e6f.txt';

/// 一張 48×32 的假截圖（淺灰底、一塊紫色）。
Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(const Rect.fromLTWH(0, 0, 48, 32), Paint()..color = const Color(0xffeef0f3));
  canvas.drawRect(const Rect.fromLTWH(8, 8, 24, 16), Paint()..color = const Color(0xff7c8cff));
  final picture = await recorder.endRecording().toImage(48, 32);
  final data = await picture.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

/// 輸入框自己的字（小膠囊是一個字元）。
String fieldText(WidgetTester tester) =>
    tester.state<EditableTextState>(find.byType(EditableText)).textEditingValue.text;

TextSelection fieldSelection(WidgetTester tester) =>
    tester.state<EditableTextState>(find.byType(EditableText)).textEditingValue.selection;

void main() {
  testWidgets('上傳引用畫成小膠囊：圖片寫「图片 N」、檔案寫原本的檔名；草稿照舊是路徑', (tester) async {
    await phone(tester);
    final h = Harness();
    h.controller.text = '比较 $image 和 $file 的差别';
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump();
    final pills = find.byType(ComposerPill);
    expect(pills, findsNWidgets(2));
    expect(find.descendant(of: pills.first, matching: find.text('图片 1')), findsOneWidget);
    expect(find.descendant(of: pills.last, matching: find.text('notes.txt')), findsOneWidget);
    expect(fieldText(tester).length, '比较  和  的差别'.length + 2);
    expect(h.controller.text, '比较 $image 和 $file 的差别');
    expect(find.bySemanticsLabel('图片 1，点击标注或移除'), findsOneWidget);
    expect(find.bySemanticsLabel('notes.txt，点击移除'), findsOneWidget);
  });

  testWidgets('點小膠囊交出那一個引用與它的範圍，不搶焦點、不移游標；點別的字照常聚焦', (tester) async {
    await phone(tester);
    final h = Harness();
    final opened = <(Pill, Rect)>[];
    h.controller.text = '看 $image 这里';
    await tester.pumpWidget(wrap(h.build(onPill: (pill, rect) => opened.add((pill, rect))), Brightness.light));
    await tester.pump();
    final pill = find.byType(ComposerPill);
    await tester.tap(pill);
    await tester.pump();
    expect(opened.single.$1.ref, image);
    expect(opened.single.$1.image, isTrue);
    expect(opened.single.$1.label, '图片 1');
    expect(opened.single.$1.from, 2);
    expect(opened.single.$2, tester.getRect(pill));
    expect(h.focus.hasFocus, isFalse);
    // 點別的字：輸入框拿到焦點，不算點小膠囊。
    final editable = tester.state<EditableTextState>(find.byType(EditableText)).renderEditable;
    final first = editable.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 1)).first.toRect();
    await tester.tapAt(editable.localToGlobal(first.center));
    await tester.pump();
    expect(opened, hasLength(1));
    expect(h.focus.hasFocus, isTrue);
    // 有焦點時點小膠囊：焦點與游標都留著。
    final caret = fieldSelection(tester);
    await tester.tap(pill);
    await tester.pump();
    expect(opened, hasLength(2));
    expect(h.focus.hasFocus, isTrue);
    expect(fieldSelection(tester), caret);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('退格先選中膠囊再刪掉整顆；游標落在引用中間時放到近的那一邊', (tester) async {
    await phone(tester);
    final h = Harness();
    h.controller.text = '看 $image 这里';
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.tap(find.byType(CupertinoTextField));
    await tester.pump();
    // 草稿裡的游標在引用中間（插件、會話畫面給的位置）：輸入框裡在小膠囊前面或後面。
    h.controller.selection = const TextSelection.collapsed(offset: 5);
    await tester.pump();
    expect(fieldSelection(tester).baseOffset, 2);
    h.controller.selection = TextSelection.collapsed(offset: 2 + image.length - 3);
    await tester.pump();
    expect(fieldSelection(tester).baseOffset, 3);
    // 第一次退格先選中附件膠囊防誤刪，原文與膠囊仍保留。
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(h.controller.text, '看 $image 这里');
    expect(find.byType(ComposerPill), findsOneWidget);
    expect(fieldSelection(tester), const TextSelection(baseOffset: 2, extentOffset: 3));
    // 第二次退格一次刪掉整顆膠囊。
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(h.controller.text, '看  这里');
    expect(find.byType(ComposerPill), findsNothing);
    expect(h.controller.selection, const TextSelection.collapsed(offset: 2));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('打字與拼音組字：草稿跟著輸入框，組字的範圍換成草稿裡的位置', (tester) async {
    await phone(tester);
    final h = Harness();
    h.controller.text = '看 $image';
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.showKeyboard(find.byType(CupertinoTextField));
    final base = fieldText(tester);
    // 組字中（iOS 的拼音在字母之間插入 U+2006）。
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: '${base}ni\u2006hao',
        selection: TextSelection.collapsed(offset: base.length + 6),
        composing: TextRange(start: base.length, end: base.length + 6),
      ),
    );
    await tester.pump();
    final draft = '看 $image';
    expect(h.controller.text, '${draft}ni\u2006hao');
    expect(h.controller.value.composing, TextRange(start: draft.length, end: draft.length + 6));
    expect(find.byType(ComposerPill), findsOneWidget);
    // 選了候選字。
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: '$base你好',
        selection: TextSelection.collapsed(offset: base.length + 2),
      ),
    );
    await tester.pump();
    expect(h.controller.text, '$draft你好');
    expect(h.controller.value.composing.isValid, isFalse);
    expect(h.controller.selection, TextSelection.collapsed(offset: draft.length + 2));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('貼上帶著上傳引用的字：引用變成小膠囊；一個字一個字打的照樣是字', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.showKeyboard(find.byType(CupertinoTextField));
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: '看 $image 好',
        selection: TextSelection.collapsed(offset: 4 + image.length),
      ),
    );
    await tester.pump();
    expect(find.byType(ComposerPill), findsOneWidget);
    expect(fieldText(tester).length, 5);
    expect(fieldSelection(tester), const TextSelection.collapsed(offset: 5));
    expect(h.controller.text, '看 $image 好');
    // 逐字打出來的：打完了也不換（網頁端也是，等草稿從外面換掉時才換）。
    h.controller.clear();
    await tester.pump();
    for (var length = 1; length <= image.length; length++) {
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: image.substring(0, length),
          selection: TextSelection.collapsed(offset: length),
        ),
      );
      await tester.pump();
    }
    expect(find.byType(ComposerPill), findsNothing);
    expect(h.controller.text, image);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('拷貝、剪下：剪貼簿裡是引用本身', (tester) async {
    await phone(tester);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final h = Harness();
    h.controller.text = '看 $image 这里';
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.tap(find.byType(CupertinoTextField));
    await tester.pump();
    h.controller.selection = TextSelection(baseOffset: 0, extentOffset: 3 + image.length);
    await tester.pump();
    expect(fieldSelection(tester), const TextSelection(baseOffset: 0, extentOffset: 4));
    final context = tester.element(find.byType(EditableText));
    Actions.invoke(context, CopySelectionTextIntent.copy);
    await tester.pump();
    expect(copied, '看 $image ');
    expect(h.controller.text, '看 $image 这里');
    Actions.invoke(context, CopySelectionTextIntent.cut(SelectionChangedCause.keyboard));
    await tester.pump();
    expect(copied, '看 $image ');
    expect(h.controller.text, '这里');
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('送出前在引用前後補上空白；從外面換掉草稿時引用換成小膠囊', (tester) async {
    await phone(tester);
    final h = Harness();
    h.controller.text = '比较$image和';
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump();
    expect(find.byType(ComposerPill), findsOneWidget);
    expect(enabled(tester, '发送'), isTrue);
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();
    expect(h.sent, [('比较 $image 和', true)]);
    expect(h.controller.text, '');
    // 會話畫面接上引用（上傳完、標注換圖）：小膠囊跟著出現，游標在最後。
    h.controller.value = TextEditingValue(
      text: '$image $file ',
      selection: TextSelection.collapsed(offset: image.length + file.length + 2),
    );
    await tester.pump();
    expect(find.byType(ComposerPill), findsNWidgets(2));
    expect(fieldText(tester).length, 4);
    expect(fieldSelection(tester), const TextSelection.collapsed(offset: 4));
  });

  testWidgets('縮圖：讀到了換上圖，同一張只讀一次；讀不到的照舊是圖片的圖示', (tester) async {
    await phone(tester);
    final h = Harness();
    final png = (await tester.runAsync(_png))!;
    final asked = <String>[];
    h.controller.text = '$image ${image.replaceFirst('shot', 'gone')}';
    await tester.pumpWidget(
      wrap(
        h.build(
          pillImage: (path) async {
            asked.add(path);
            if (path.contains('gone')) throw StateError('读不到');
            return png;
          },
        ),
        Brightness.light,
      ),
    );
    await tester.pump();
    await tester.pump();
    final pills = tester.widgetList<ComposerPill>(find.byType(ComposerPill)).toList();
    expect(pills.first.image, png);
    expect(pills.last.image, isNull);
    // 打字（小膠囊重畫）不再讀。
    await tester.enterText(find.byType(EditableText), '${fieldText(tester)}好');
    await tester.pump();
    expect(asked, ['.tap-code/uploads/shot-1a2b3c.png', '.tap-code/uploads/gone-1a2b3c.png']);
    expect(find.byType(ComposerPill), findsNWidgets(2));
  });

  for (final brightness in lightOnly) {
    testWidgets('輸入卡的小膠囊（${brightness.name}）：圖片與檔案；選取蓋到時', (tester) async {
      await phone(tester);
      final h = Harness();
      final png = (await tester.runAsync(_png))!;
      const lead = OptionChip(text: 'Manual', label: '审批模式：Manual', look: ChipLook.mode, onTap: _noop);
      const trail = OptionChip(text: 'Opus 5.5', label: '模型：Opus 5.5', look: ChipLook.model, onTap: _noop);
      h.controller.text = '比较 $image 和 $file 的差别';
      await tester.pumpWidget(wrap(h.build(lead: lead, trail: trail, pillImage: (_) async => png), brightness));
      await tester.pump();
      // 解碼縮圖要真的時間。
      for (var round = 0; round < 10; round++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/composer_pills_${brightness.name}.png'));
      if (brightness == Brightness.light) {
        h.controller.selection = TextSelection(baseOffset: 0, extentOffset: h.controller.text.length);
        await tester.pump();
        await expectLater(find.byKey(shot), matchesGoldenFile('goldens/composer_pills_selected_light.png'));
      }
    });
  }
}

void _noop() {}
