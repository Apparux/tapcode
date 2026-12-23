// 程式碼編輯器（ui/code_editor.dart）：輸入法打字（換行照縮排、括號補另一半、行首退格接回上一行、行首空白退一層）、拼音
// 組字沒選字就失去焦點或按在外面時拿掉 U+2006、實體鍵盤的移動與快捷鍵、復原、雙擊選字與「拷贝／粘贴」選單、iOS 長按
// 移游標、滑鼠拖選、搜尋與取代、幾千行的檔只排看得到的行；設定檔原文編輯器的截圖（對照網頁端 CodeMirror）。
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/agent_files.dart';
import 'package:tap_code/pages/config_editor.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/code_editor.dart';
import 'package:tap_code/ui/code_editor_view.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart';
import 'pages_fakes.dart' show Opener, phone1x;

const sample = '{\n  "model": "opus",\n  "env": {\n    "A": "1"\n  }\n}\n';

/// 量網頁端用的同一份設定檔（tool/preview/editor-samples.mjs 的 settings.json）。
const settingsJson =
    '{\n  "\$schema": "https://json.schemastore.org/claude-code-settings.json",\n  "model": "opus",\n'
    '  "env": {\n    "ANTHROPIC_BASE_URL": "https://example.invalid",\n    "DISABLE_AUTOUPDATER": "1"\n  },\n'
    '  "permissions": {\n    "allow": [\n      "Bash(npm run test:*)",\n      "Read(./src/**)"\n    ],\n'
    '    "deny": [\n      "Bash(rm -rf:*)"\n    ],\n    "defaultMode": "acceptEdits"\n  },\n'
    '  "hooks": {},\n  "includeCoAuthoredBy": false,\n  "cleanupPeriodDays": 30,\n  "statusLine": null\n}\n';

/// 編輯器加上下面一塊「外面」（點它是點在編輯器外面；點的時候記下編輯器裡的字）。
Widget host(
  CodeEditorController controller, {
  bool desktop = false,
  Brightness brightness = Brightness.dark,
  String? language = 'json',
  VoidCallback? onSave,
  bool readOnly = false,
  List<String>? outside,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  locale: const Locale('zh', 'SG'),
  supportedLocales: const [Locale('zh', 'SG')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => desktop
      ? UiScale(
          touch: false,
          child: TapThemeScope(brightness: brightness, child: child!),
        )
      : TapThemeScope(brightness: brightness, child: child!),
  home: Material(
    child: Column(
      children: [
        Expanded(
          child: CodeEditor(
            controller: controller,
            language: language,
            readOnly: readOnly,
            label: 'settings.json',
            onSave: onSave,
          ),
        ),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => outside?.add(controller.text),
          child: const SizedBox(height: 80, width: double.infinity, child: Text('外面')),
        ),
      ],
    ),
  ),
);

/// 假的輸入法手上的值：編輯器送過來的（TestTextInput 記著），或是這邊最後送出去、編輯器沒有改回來的。
Map<String, dynamic>? _seen;
TextEditingValue? _mine;

TextEditingValue ime(WidgetTester tester) {
  final state = tester.testTextInput.editingState;
  if (_mine != null && identical(state, _seen)) return _mine!;
  return TextEditingValue.fromJSON(state!);
}

/// 輸入法送一個新的值給編輯器（像系統的輸入法那樣，之後以它為準，除非編輯器改回來）。
Future<void> send(WidgetTester tester, TextEditingValue value) async {
  _seen = tester.testTextInput.editingState;
  _mine = value;
  tester.testTextInput.updateEditingValue(value);
  await tester.pump();
}

/// 在輸入法手上的值裡把選取換成 [text]（打字），可以帶組字的範圍（相對於打進去的字）。
Future<void> type(WidgetTester tester, String text, {TextRange? composing}) async {
  final value = ime(tester);
  final start = value.composing.isValid && !value.composing.isCollapsed ? value.composing.start : value.selection.start;
  final end = value.composing.isValid && !value.composing.isCollapsed ? value.composing.end : value.selection.end;
  await send(
    tester,
    TextEditingValue(
      text: value.text.replaceRange(start, end, text),
      selection: TextSelection.collapsed(offset: start + text.length),
      composing: composing == null
          ? TextRange.empty
          : TextRange(start: start + composing.start, end: start + composing.end),
    ),
  );
}

/// 輸入法的退格：刪掉游標前面一個字。
Future<void> backspace(WidgetTester tester) async {
  final value = ime(tester);
  final at = value.selection.baseOffset;
  await send(
    tester,
    TextEditingValue(
      text: value.text.replaceRange(at - 1, at, ''),
      selection: TextSelection.collapsed(offset: at - 1),
    ),
  );
}

/// 點一下編輯器拿到焦點，游標放在 [offset]。
Future<void> focusAt(WidgetTester tester, CodeEditorController controller, int offset) async {
  await tester.tap(find.byType(CodeEditor));
  await tester.pump();
  controller.select(TextSelection.collapsed(offset: offset));
  await tester.pump();
}

Future<void> key(WidgetTester tester, LogicalKeyboardKey key, {bool shift = false, bool control = false}) async {
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  if (control) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  if (control) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.pump();
}

Future<void> settle(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  setUp(() {
    _seen = null;
    _mine = null;
  });

  testWidgets('輸入法只拿到游標那一行（前面一個看不見的字）；換行照縮排、引號補另一半、跳過補上的那一半', (tester) async {
    await phone1x(tester);
    final controller = CodeEditorController(text: sample);
    await tester.pumpWidget(host(controller));
    final endOfModel = sample.indexOf(',') + 1;
    await focusAt(tester, controller, endOfModel);
    expect(ime(tester).text, '\u200b  "model": "opus",');
    expect(ime(tester).selection, const TextSelection.collapsed(offset: 19));
    await type(tester, '\n');
    expect(controller.text, sample.replaceFirst('"opus",', '"opus",\n  '));
    expect(ime(tester).text, '\u200b  ');
    await type(tester, '"');
    await type(tester, 'x');
    await type(tester, '"');
    expect(controller.text, sample.replaceFirst('"opus",', '"opus",\n  "x"'));
    expect(controller.selection, TextSelection.collapsed(offset: endOfModel + 6));
    // 復原：換行與緊接著打的字是同一步（CodeMirror：500 毫秒內接著打的併進上一步）。
    await key(tester, LogicalKeyboardKey.keyZ, control: true);
    expect(controller.text, sample);
    // 隔了一下再打的字自己一步。
    await key(tester, LogicalKeyboardKey.keyZ, control: true, shift: true);
    expect(controller.text, sample.replaceFirst('"opus",', '"opus",\n  "x"'));
    await tester.pump(const Duration(seconds: 1));
    await type(tester, 'y');
    await key(tester, LogicalKeyboardKey.keyZ, control: true);
    expect(controller.text, sample.replaceFirst('"opus",', '"opus",\n  "x"'));
    await settle(tester);
  });

  testWidgets('行首按退格：輸入法刪掉看不見的字，接回上一行，再把看不見的字補回去；行首空白裡退一層縮排', (tester) async {
    await phone1x(tester);
    final controller = CodeEditorController(text: sample);
    await tester.pumpWidget(host(controller));
    final line = sample.indexOf('    "A"');
    await focusAt(tester, controller, line + 4);
    await backspace(tester);
    expect(controller.text, sample.replaceFirst('    "A"', '  "A"'));
    await focusAt(tester, controller, line);
    expect(ime(tester).selection.baseOffset, 1);
    await backspace(tester);
    expect(controller.text, sample.replaceFirst('{\n    "A"', '{  "A"'));
    expect(ime(tester).text.startsWith('\u200b  "env": {'), isTrue);
    await settle(tester);
  });

  testWidgets('拼音組字：組字中的字照原樣；沒選字就失去焦點時拿掉音節之間的 U+2006', (tester) async {
    await phone1x(tester);
    final controller = CodeEditorController(text: '');
    final outside = <String>[];
    await tester.pumpWidget(host(controller, language: null, outside: outside));
    await focusAt(tester, controller, 0);
    await type(tester, 'ni\u2006hao', composing: const TextRange(start: 0, end: 6));
    expect(controller.text, 'ni\u2006hao');
    expect(controller.isComposing, isTrue);
    // 點在外面（像點「保存」）：按下去那一刻先確認組字，點的時候拿到的已經是確認過的字。
    await tester.tap(find.text('外面'));
    await tester.pump();
    expect(outside, ['nihao']);
    expect(controller.text, 'nihao');
    expect(controller.isComposing, isFalse);
    await settle(tester);
  });

  testWidgets('選了候選字：照輸入法換上的字，不留分隔字元', (tester) async {
    await phone1x(tester);
    final controller = CodeEditorController(text: 'a');
    await tester.pumpWidget(host(controller, language: null));
    await focusAt(tester, controller, 1);
    await type(tester, 'ni\u2006hao', composing: const TextRange(start: 0, end: 6));
    expect(ime(tester).composing, const TextRange(start: 2, end: 8));
    await type(tester, '你好');
    expect(controller.text, 'a你好');
    expect(controller.isComposing, isFalse);
    await settle(tester);
  });

  testWidgets('實體鍵盤：方向鍵、Shift 選取、Ctrl+A、Tab 縮排、Ctrl+Z、Ctrl+S、Esc 收起選取', (tester) async {
    await phone1x(tester);
    final controller = CodeEditorController(text: 'ab\ncd');
    var saved = 0;
    await tester.pumpWidget(host(controller, language: null, onSave: () => saved++));
    await focusAt(tester, controller, 0);
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(controller.selection, const TextSelection.collapsed(offset: 1));
    await key(tester, LogicalKeyboardKey.arrowDown);
    expect(controller.selection.baseOffset, 4);
    await key(tester, LogicalKeyboardKey.arrowLeft, shift: true);
    expect(controller.selection, const TextSelection(baseOffset: 4, extentOffset: 3));
    await key(tester, LogicalKeyboardKey.escape);
    expect(controller.selection, const TextSelection.collapsed(offset: 3));
    await key(tester, LogicalKeyboardKey.tab);
    expect(controller.text, 'ab\n  cd');
    await key(tester, LogicalKeyboardKey.keyZ, control: true);
    expect(controller.text, 'ab\ncd');
    await key(tester, LogicalKeyboardKey.keyA, control: true);
    expect(controller.selection, const TextSelection(baseOffset: 0, extentOffset: 5));
    await key(tester, LogicalKeyboardKey.keyS, control: true);
    expect(saved, 1);
    await key(tester, LogicalKeyboardKey.backspace);
    expect(controller.text, '');
    await settle(tester);
  });

  testWidgets('系統的復原（iOS 搖一搖、三指手勢）：接上 UndoManager，告訴系統能不能復原，系統叫復原時照做', (tester) async {
    await phone1x(tester);
    final states = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.undoManager, (call) async {
      if (call.method == 'UndoManager.setUndoState') states.add(call.arguments);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.undoManager, null));
    final controller = CodeEditorController(text: 'ab');
    await tester.pumpWidget(host(controller, language: null));
    await focusAt(tester, controller, 2);
    await type(tester, 'c');
    expect(controller.text, 'abc');
    expect(states.last, {'canUndo': true, 'canRedo': false});
    Future<void> platform(String direction) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        SystemChannels.undoManager.name,
        SystemChannels.undoManager.codec.encodeMethodCall(MethodCall('UndoManagerClient.handleUndo', [direction])),
        (_) {},
      );
      await tester.pump();
    }

    await platform('undo');
    expect(controller.text, 'ab');
    expect(states.last, {'canUndo': false, 'canRedo': true});
    await platform('redo');
    expect(controller.text, 'abc');
    await settle(tester);
  });

  testWidgets('雙擊選字，選單有「复制」「全选」，复制放進剪貼簿', (tester) async {
    await phone1x(tester);
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
      if (call.method == 'Clipboard.hasStrings') return {'value': true};
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final controller = CodeEditorController(text: sample);
    await tester.pumpWidget(host(controller));
    await tester.pump();
    final render = tester.renderObject<RenderCodeEditor>(find.byType(CodeEditorView));
    final at = sample.indexOf('model') + 2;
    final caret = render.caretRect(TextPosition(offset: at));
    final point = render.localToGlobal(caret.center);
    await tester.tapAt(point);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(point);
    await tester.pump();
    expect(controller.selection.textInside(controller.text), 'model');
    // 選單的字照 Flutter 的 iOS 選單（App 其他輸入框一樣：剪切、复制、粘贴、全选）。
    expect(find.text('复制'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);
    await tester.tap(find.text('复制'));
    await tester.pump();
    expect(copied, ['model']);
    await settle(tester);
  });

  testWidgets('iOS：有焦點時長按是移游標（不選字）；放開出現選單', (tester) async {
    await phone1x(tester);
    final controller = CodeEditorController(text: sample);
    await tester.pumpWidget(host(controller));
    await focusAt(tester, controller, 0);
    final render = tester.renderObject<RenderCodeEditor>(find.byType(CodeEditorView));
    final at = sample.indexOf('opus') + 2;
    final point = render.localToGlobal(render.caretRect(TextPosition(offset: at)).center);
    final gesture = await tester.startGesture(point);
    await tester.pump(const Duration(milliseconds: 600));
    expect(controller.selection.isCollapsed, isTrue);
    expect(controller.selection.baseOffset, at);
    await gesture.up();
    await tester.pump();
    expect(find.text('全选'), findsOneWidget);
    await settle(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('滑鼠：按下放游標、拖著選取、Shift 點擊延伸', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = CodeEditorController(text: sample);
    await tester.pumpWidget(host(controller, desktop: true));
    await tester.pump();
    final render = tester.renderObject<RenderCodeEditor>(find.byType(CodeEditorView));
    Offset point(int offset) => render.localToGlobal(render.caretRect(TextPosition(offset: offset)).center);
    final from = sample.indexOf('model');
    final gesture = await tester.startGesture(point(from), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await gesture.moveTo(point(from + 3));
    await tester.pump();
    await gesture.moveTo(point(from + 5));
    await tester.pump();
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.selection, TextSelection(baseOffset: from, extentOffset: from + 5));
    await settle(tester);
  });

  testWidgets('搜尋：Ctrl+F 打開搜尋列（帶上選的字）、標出找到的、Enter 跳下一個、取代全部', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = CodeEditorController(text: 'a1 b a2 a3');
    await tester.pumpWidget(host(controller, desktop: true, language: null));
    await focusAt(tester, controller, 0);
    controller.select(const TextSelection(baseOffset: 0, extentOffset: 1));
    await tester.pump();
    await key(tester, LogicalKeyboardKey.keyF, control: true);
    await tester.pump();
    expect(find.text('下一个'), findsOneWidget);
    expect(find.text('全部替换'), findsOneWidget);
    final find0 = tester.widget<EditableText>(find.byType(EditableText).first);
    expect(find0.controller.text, 'a');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(controller.selection, const TextSelection(baseOffset: 5, extentOffset: 6));
    await tester.enterText(find.byType(EditableText).last, 'A');
    await tester.pump();
    await tester.tap(find.text('全部替换'));
    await tester.pump();
    expect(controller.text, 'A1 b A2 A3');
    await tester.tap(find.bySemanticsLabel('关闭查找'));
    await tester.pump();
    expect(find.text('下一个'), findsNothing);
    await settle(tester);
  });

  testWidgets('Tab 畫到下一個 4 欄的位置（CodeMirror 的 tab-size 4），游標照樣一個字一個字走', (tester) async {
    await phone1x(tester);
    final controller = CodeEditorController(text: '\tx\nab\ty');
    await tester.pumpWidget(host(controller, language: null));
    final render = tester.renderObject<RenderCodeEditor>(find.byType(CodeEditorView));
    final advance = render.metrics.advance;
    double x(int offset) => render.caretRect(TextPosition(offset: offset)).left;
    expect(x(1) - x(0), moreOrLessEquals(4 * advance, epsilon: 0.01));
    // 第二行：ab 後面的 Tab 只到第 4 欄。
    expect(x(6) - x(3), moreOrLessEquals(4 * advance, epsilon: 0.01));
    expect(render.positionAt(Offset(x(1) + 1, render.caretRect(const TextPosition(offset: 1)).center.dy)).offset, 1);
    await settle(tester);
  });

  testWidgets('字型換了（Flutter 網頁版向後端要的後備字型到了）：快取的每一行與行號丟掉重排，後備字型的字不會一直空白', (tester) async {
    await phone1x(tester);
    final controller = CodeEditorController(text: '{\n  "prompt": "❯ ⏸ 中文",\n  "a": 1\n}\n');
    await tester.pumpWidget(host(controller, language: null));
    await tester.pump();
    final render = tester.renderObject<RenderCodeEditor>(find.byType(CodeEditorView));
    final before = render.debugLayouts;
    expect(before, greaterThan(0));
    // 引擎說字型換了（網頁版的後備字型下載好、登記了）：下一格看得到的每一行重排。
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/system',
      SystemChannels.system.codec.encodeMessage(const <String, dynamic>{'type': 'fontsChange'}),
      (_) {},
    );
    await tester.pump();
    await tester.pump();
    expect(render.debugLayouts - before, greaterThanOrEqualTo(5), reason: '五行都重排');
    await settle(tester);
  });

  testWidgets('幾千行的檔：只排看得到的幾行；打一個字只重排那一行', (tester) async {
    await phone1x(tester);
    final text = List.generate(3000, (index) => '  "key$index": "value $index",').join('\n');
    final controller = CodeEditorController(text: text);
    // 不上色（上色在背景算好時看得到的幾行會重排，這裡只看打字）。
    await tester.pumpWidget(host(controller, language: null));
    final render = tester.renderObject<RenderCodeEditor>(find.byType(CodeEditorView));
    expect(render.debugLayouts, lessThan(150));
    // 空檔把其他行量完。
    for (var round = 0; round < 400 && render.debugUnmeasured > 0; round++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(render.debugUnmeasured, 0);
    await focusAt(tester, controller, text.indexOf('"key20"') + 1);
    final before = render.debugLayouts;
    await type(tester, 'x');
    expect(controller.text.contains('"xkey20"'), isTrue);
    expect(render.debugLayouts - before, lessThan(6));
    await settle(tester);
  });

  testWidgets('電腦（深色）：字 12.5、行高 20，行號那一欄照位數（對照網頁端 editor-desktop-dark 的程式碼區）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = CodeEditorController(text: settingsJson);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.dark),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.dark, child: child!),
        ),
        home: Builder(
          builder: (context) {
            final c = TapTheme.colorsOf(context);
            // 網頁端右側欄的程式碼區：402×656，code-border 的框。
            return Align(
              alignment: Alignment.topLeft,
              child: RepaintBoundary(
                key: const ValueKey('editor-box'),
                child: Container(
                  width: 402 * desktopPx,
                  height: 656 * desktopPx,
                  decoration: BoxDecoration(
                    color: c.codeBg,
                    border: Border.all(color: c.codeBorder, width: desktopPx),
                  ),
                  padding: const EdgeInsets.all(desktopPx),
                  child: CodeEditor(controller: controller, language: 'json', label: 'settings.json'),
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();
    await focusAt(tester, controller, 0);
    // 上色在背景算好（Timer 之後）。
    await tester.pump(const Duration(milliseconds: 200));
    final render = tester.renderObject<RenderCodeEditor>(find.byType(CodeEditorView));
    // 行號那一欄：兩位數 2 個字寬加左右 5、3，摺疊記號一個字寬加 2，線 1（網頁端的 ui-monospace 字寬 7.5：23 + 9.5 + 1；
    // 這裡是 Inconsolata，字寬窄一些）。
    final advance = render.metrics.advance;
    expect(render.gutterWidth, moreOrLessEquals(3 * advance + 11 * desktopPx, epsilon: 0.01));
    await expectLater(
      find.byKey(const ValueKey('editor-box')),
      matchesGoldenFile('goldens/code_editor_desktop_dark.png'),
    );
    await settle(tester);
  });

  for (final brightness in Brightness.values) {
    testWidgets('設定檔原文（${brightness.name}）：行號、上色、目前那一行', (tester) async {
      await phone1x(tester);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans, brightness: brightness),
          builder: (context, child) => TapThemeScope(brightness: brightness, child: child!),
          home: Opener(
            open: (context) => showConfigEditor(
              context,
              file: const AgentFile(
                id: 'local',
                label: '.claude/settings.local.json',
                path: '~/work/web-app/.claude/settings.local.json',
                note: '这个项目只给自己的设置',
              ),
              load: () async => const AgentFileOpened(path: '', content: settingsJson, etag: 'e1', exists: true),
              save: (content, etag, force) async => 'e2',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CodeEditor), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/config_editor_${brightness.name}.png'));
      await settle(tester);
    });
  }
}
