// 設定存的偏好接到畫面上（lib/ui/view_prefs.dart）：對話字號與字體、回车发送與提示、像素小圖、終端閱讀版的長按選字。
// 對話欄寬度的算法在 test/logic/view_prefs_test.dart。「显示终端按键」沒有元件測試：鍵帽要拿到輸入權才出現，測試裡的
// 會話串流連不上。
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/agent_icon.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/pet.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'composer_test.dart' show Harness;
import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone, wrap;
import 'new_draft_test.dart' show DraftApi, FakeWorkspace, draft;
import 'terminal_view_test.dart' show bytes, demo, stage;

/// 電腦：1280×860、滑鼠操作（整個畫面放大 14/13）；[data] 是設定存的偏好，不給時照沒設定過的預設。
Future<void> desktop(WidgetTester tester, Widget page, {ViewPrefsData? data}) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => UiScale(
        touch: false,
        child: TapThemeScope(
          brightness: Brightness.light,
          child: data == null ? child! : ViewPrefs(data: data, child: child!),
        ),
      ),
      home: page,
    ),
  );
  await tester.pump();
}

String? placeholder(WidgetTester tester) =>
    tester.widget<CupertinoTextField>(find.byType(CupertinoTextField)).placeholder;

TextInputAction? action(WidgetTester tester) =>
    tester.widget<CupertinoTextField>(find.byType(CupertinoTextField)).textInputAction;

Future<void> withShift(WidgetTester tester, LogicalKeyboardKey modifier, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(modifier);
  await tester.pump();
}

void main() {
  test('照存著的偏好：沒存過的照裝置挑預設', () {
    final prefs = Prefs.memory({'chatSize': 18, 'mascots': false, 'chatWidth': 'wide', 'chatFont': 'fira'});
    final data = ViewPrefs.from(prefs, touch: true, child: const SizedBox()).data;
    expect((data.uiSize, data.chatSize, data.chatFont, data.mascots, data.chatWidth), (13, 18, 'fira', false, 'wide'));
    expect((data.enterSends, data.keybar, data.chatText), (false, true, 18));
    final mouse = ViewPrefs.from(Prefs.memory(), touch: false, child: const SizedBox()).data;
    expect(mouse, const ViewPrefsData.defaults(touch: false));
  });

  group('回车发送', () {
    testWidgets('電腦：提示寫出怎麼送出，回車送出、Shift+回車換行', (tester) async {
      final harness = Harness();
      await desktop(tester, harness.build());
      expect(placeholder(tester), '下一步要做什么…（回车发送 · Shift+回车换行）');
      // 實體鍵盤的回車由按鍵處理，輸入框的動作照舊是換行。
      expect(action(tester), TextInputAction.newline);
      harness.focus.requestFocus();
      await tester.pump();
      // 空的不送。
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(harness.sent, isEmpty);
      harness.controller.text = '跑测试';
      await withShift(tester, LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.enter);
      expect(harness.sent, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(harness.sent, [('跑测试', true)]);
      expect(harness.controller.text, isEmpty);
    });

    testWidgets('電腦：工作中提示寫排隊；關掉回车发送時 Ctrl+回車才送', (tester) async {
      final harness = Harness();
      await desktop(tester, harness.build(working: true, busy: true));
      expect(placeholder(tester), '工作中，发送会排队…（回车排队 · Shift+回车换行）');
      await desktop(
        tester,
        harness.build(),
        data: const ViewPrefsData(uiSize: 14, chatSize: 15, enterSends: false, keybar: false),
      );
      // 測試的平台不是蘋果的裝置：寫 Ctrl。
      expect(placeholder(tester), '下一步要做什么…（Ctrl+回车发送）');
      harness.focus.requestFocus();
      await tester.pump();
      harness.controller.text = '第二句';
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(harness.sent, isEmpty);
      await withShift(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.enter);
      expect(harness.sent, [('第二句', true)]);
    });

    testWidgets('手機：不寫提示；打開回车发送後螢幕鍵盤是「发送」，按了送出、鍵盤不收', (tester) async {
      await phone(tester);
      final harness = Harness();
      await tester.pumpWidget(wrap(harness.build(), Brightness.light));
      expect(placeholder(tester), '下一步要做什么…');
      expect(action(tester), TextInputAction.newline);
      await tester.pumpWidget(
        wrap(
          ViewPrefs(
            data: const ViewPrefsData(uiSize: 13, chatSize: 14, enterSends: true, keybar: true),
            child: harness.build(),
          ),
          Brightness.light,
        ),
      );
      expect(placeholder(tester), '下一步要做什么…');
      expect(action(tester), TextInputAction.send);
      await tester.showKeyboard(find.byType(CupertinoTextField));
      await tester.enterText(find.byType(CupertinoTextField), '你好');
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
      expect(harness.sent, [('你好', true)]);
      expect(harness.focus.hasFocus, isTrue);
      // 實體鍵盤的 Shift+回車：自己插入換行（輸入框的動作是「发送」）。
      harness.controller.value = const TextEditingValue(text: 'ab', selection: TextSelection.collapsed(offset: 1));
      await withShift(tester, LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.enter);
      expect(harness.controller.text, 'a\nb');
      expect(harness.controller.selection.baseOffset, 2);
    });

    testWidgets('新會話首頁：滑鼠操作時提示寫出怎麼送出，觸控不寫', (tester) async {
      await desktop(tester, draft(FakeWorkspace(api: DraftApi()), TextEditingController(), plugins: const []));
      await tester.pump(const Duration(milliseconds: 300));
      expect(placeholder(tester), '第一句话…（回车发送 · Shift+回车换行）');
      await desktop(
        tester,
        draft(FakeWorkspace(api: DraftApi()), TextEditingController(), plugins: const []),
        data: const ViewPrefsData(uiSize: 14, chatSize: 15, enterSends: false, keybar: false),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(placeholder(tester), '第一句话…（Ctrl+回车发送）');
    });
  });

  group('像素小图', () {
    testWidgets('新會話首頁：開啟時標題區僅畫 MascotView（無重複 Pet），關掉後改畫 CLI 圖示', (tester) async {
      await phone(tester);
      Widget page(bool mascots) => wrap(
        ViewPrefs(
          data: ViewPrefsData(uiSize: 13, chatSize: 14, enterSends: false, keybar: true, mascots: mascots),
          child: draft(FakeWorkspace(api: DraftApi()), TextEditingController(), plugins: const []),
        ),
        Brightness.light,
      );
      final heroIcon = find.byWidgetPredicate((w) => w is AgentIcon && w.size == 30);
      await tester.pumpWidget(page(true));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(Pet), findsNothing);
      expect(find.byType(MascotView), findsOneWidget);
      expect(heroIcon, findsNothing);
      await tester.pumpWidget(page(false));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(Pet), findsNothing);
      expect(find.byType(MascotView), findsNothing);
      expect(heroIcon, findsOneWidget);
    });

    testWidgets('產品的圖示：20×20、圓角', (tester) async {
      await tester.pumpWidget(wrap(const Center(child: BrandIcon(size: 20)), Brightness.light));
      expect(tester.getSize(find.byType(BrandIcon)), const Size(20, 20));
      final clip = tester.widget<ClipRRect>(
        find.descendant(of: find.byType(BrandIcon), matching: find.byType(ClipRRect)),
      );
      expect(clip.borderRadius, BorderRadius.circular(TapSizes.radiusXs));
    });
  });

  group('对话字号与字体', () {
    double? sizeOf(WidgetTester tester, String text) {
      final rich = tester.widget<RichText>(
        find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText() == text),
      );
      double? found;
      rich.text.visitChildren((span) {
        if (span is TextSpan && span.text == text) found = (span.style ?? rich.text.style)?.fontSize;
        return found == null;
      });
      return found ?? rich.text.style?.fontSize;
    }

    String? familyOf(WidgetTester tester, String text) {
      final rich = tester.widget<RichText>(
        find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText() == text),
      );
      String? found;
      rich.text.visitChildren((span) {
        if (span is TextSpan && span.text == text) found = (span.style ?? rich.text.style)?.fontFamily;
        return found == null;
      });
      return found ?? rich.text.style?.fontFamily;
    }

    testWidgets('回覆照外層的對話字號與字體；外面沒有時是 14 與內文字', (tester) async {
      await tester.pumpWidget(wrap(const MarkdownView('一段回复'), Brightness.light));
      expect(sizeOf(tester, '一段回复'), 14);
      expect(familyOf(tester, '一段回复'), TapText.sansFamily);
      await tester.pumpWidget(
        wrap(const ChatText(size: 18, face: TapFaces.inconsolata, child: MarkdownView('一段回复')), Brightness.light),
      );
      expect(sizeOf(tester, '一段回复'), 18);
      expect(familyOf(tester, '一段回复'), monoFamily);
      // 宋體：思源宋體。
      await tester.pumpWidget(
        wrap(ChatText(size: 18, face: TapFaces.bundled['serif'], child: const MarkdownView('一段回复')), Brightness.light),
      );
      expect(familyOf(tester, '一段回复'), 'NotoSerifSC');
      // 指定了字級的（「复制为图片」的卡片）不跟著變。
      await tester.pumpWidget(
        wrap(const ChatText(size: 18, child: MarkdownView('一段回复', fontSize: 13)), Brightness.light),
      );
      expect(sizeOf(tester, '一段回复'), 13);
    });

    testWidgets('照偏好：字級除掉介面的縮放', (tester) async {
      late double size;
      late TapFace face;
      await desktop(
        tester,
        Builder(
          builder: (context) => ChatText.fromPrefs(
            context,
            child: Builder(
              builder: (context) {
                size = ChatText.sizeOf(context);
                face = ChatText.faceOf(context);
                return const SizedBox();
              },
            ),
          ),
        ),
        data: const ViewPrefsData(uiSize: 16, chatSize: 20, chatFont: 'maple', enterSends: true, keybar: false),
      );
      expect(size, 20 * 13 / 16);
      expect((face.family, face.mono), ('MapleMono', true));
    });
  });

  group('終端閱讀版', () {
    testWidgets('長按是選字，選單另有「复制输出」；一般的終端畫面長按浮出同一個選單', (tester) async {
      await phone(tester);
      final terminal = SessionTerminal(cols: 120, rows: 40)..write(bytes(demo()));
      var pressed = 0;
      await tester.pumpWidget(
        wrap(stage(terminal: terminal, size: (cols: 120, rows: 40), onCopyOutput: () => pressed++), Brightness.light),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(SelectionArea), findsOneWidget);
      // 閱讀版的每一列是 RichText（框線、方塊自己畫的 _ReaderText）。
      await tester.longPress(find.textContaining('中文寬字：你好', findRichText: true));
      await tester.pump();
      expect(pressed, 0);
      // 選到了字（長按選一個詞）。
      final line = tester.renderObject<RenderParagraph>(
        find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('中文寬字：你好')),
      );
      expect(line.selections, isNotEmpty);
      // 選單照預設，另加「粘贴」「复制输出」（見 terminal_touch_test.dart，要照 App 的語系才排得下）。
      await tester.pumpWidget(const SizedBox());
      // 同樣寬的終端不是閱讀版：長按浮出網格自己的選單（terminal_touch.dart），一樣有「复制输出」。
      final plain = SessionTerminal(cols: 62, rows: 48)..write(bytes(demo()));
      await tester.pumpWidget(wrap(stage(terminal: plain, onCopyOutput: () => pressed++), Brightness.light));
      await tester.pump();
      expect(find.byType(SelectionArea), findsNothing);
      await tester.longPress(find.byType(TerminalStage));
      await tester.pump();
      await tester.tap(find.text('复制输出'));
      expect(pressed, 1);
    });
  });
}
