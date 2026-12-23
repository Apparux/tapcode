// 選項選單在電腦上（滑鼠操作，lib/ui/option_menu.dart）：網頁端寫死的 CSS 像素（內距、框、圓角、圖示、開關、滑桿的方塊）
// 乘 desktopPx，列高照滑鼠的 --hit（一行的 32、兩行的 32 + 6），確認鍵 30、「确认切换」28。數字是網頁端 1280×860 量的
// （app/tool/spec/measure.mjs 的 session 情境加 `CLICK=审批模式`、`CLICK=模型：`、`CLICK=思考强度`，ROOT=.option-menu；
// 輸入卡底部那一排是 `ROOT=".session.is-visible .composer"`）。
// 膠囊放在網頁端量到的位置（畫面上的座標）；寬照內容的選單，字寬跟網頁端的系統字不同，寬度容許差一點。
// 截圖：審批模式、模型、思考強度（會話裡），淺色、深色，整個畫面 1280×860，跟 session-*-desktop-*.png 比。
// 焦點：滑鼠或無障礙的點按打開時放進選單、輸入框失焦（網頁端 OptionMenu 在不是觸控的裝置上），Esc 收起後回到輸入框。
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'option_menu_test.dart' show bypass, effortMenu, menu, modeMenu, modelMenu, modes, track;

// 網頁端量到的膠囊（畫面上的座標）：審批模式 [421.9,783 89.2×28]、模型 [940.1,781.6]、思考強度 [1007.7,782.6]。
const _mode = Offset(421.9, 783);
const _model = Offset(940.1, 781.6);
const _effort = Offset(1007.7, 782.6);

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 整個畫面（電腦 1280×860、滑鼠操作）：膠囊照畫面上的座標放（換回放大前的單位），選單浮在這一層自己的 Overlay 裡。
Widget _stage(Brightness brightness, Offset at, Widget chip) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: false,
    child: TapThemeScope(
      brightness: brightness,
      child: DefaultTextStyle.merge(
        style: const TextStyle(fontFamily: testSans),
        child: child!,
      ),
    ),
  ),
  home: Overlay(
    initialEntries: [
      OverlayEntry(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Stack(
            children: [Positioned(left: at.dx * desktopPx, top: at.dy * desktopPx, child: chip)],
          ),
        ),
      ),
    ],
  ),
);

/// 用滑鼠點膠囊打開選單，等出現的動畫做完。
Future<void> _open(WidgetTester tester, String chip) async {
  await tester.tap(find.bySemanticsLabel(chip), kind: PointerDeviceKind.mouse);
  await tester.pumpAndSettle();
}

/// 那一列裡的某個東西。
Finder _in(String row, Finder what) => find.descendant(of: find.bySemanticsLabel(row), matching: what);

Rect _rect(WidgetTester tester, Finder finder) => tester.getRect(finder);

void main() {
  group('截圖', () {
    for (final brightness in lightOnly) {
      final name = brightness.name;
      testWidgets('審批模式（電腦，$name）', (tester) async {
        await _desktop(tester);
        await tester.pumpWidget(_stage(brightness, _mode, modeMenu(value: ValueNotifier('default'))));
        await _open(tester, '审批模式：Manual');
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/option_menu_desktop_mode_$name.png'));
      });

      testWidgets('模型（電腦，$name）', (tester) async {
        await _desktop(tester);
        await tester.pumpWidget(_stage(brightness, _model, modelMenu()));
        await _open(tester, '模型：Opus');
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/option_menu_desktop_model_$name.png'));
      });

      testWidgets('思考強度：會話裡（電腦，$name）', (tester) async {
        await _desktop(tester);
        await tester.pumpWidget(_stage(brightness, _effort, effortMenu(value: ValueNotifier('medium'), confirm: true)));
        await _open(tester, '思考强度：Medium');
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/option_menu_desktop_effort_$name.png'));
      });
    }
  });

  // 網頁端的 OptionMenu（審批模式、模型、思考強度）在電腦上打開時把焦點放進選單（方向鍵才有作用），輸入卡
  // 失焦、框變回一般的顏色；收起時放回原處。「+」選單（DropMenu）不搶焦點。網頁版的語意層把點擊變成無障礙的點按（沒有
  // 指標事件），以前被當成手指，輸入卡一直亮著。
  testWidgets('電腦：滑鼠或無障礙的點按打開，焦點放進選單、輸入框失焦；Esc 收起後回到輸入框', (tester) async {
    await _desktop(tester);
    final field = FocusNode(debugLabel: '輸入框');
    addTearDown(field.dispose);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      _stage(
        Brightness.light,
        _model,
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(width: 200, child: CupertinoTextField(focusNode: field)),
            modelMenu(),
          ],
        ),
      ),
    );
    field.requestFocus();
    await tester.pump();
    await _open(tester, '模型：Opus');
    expect(field.hasFocus, isFalse);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'OptionMenu 选单');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(field.hasFocus, isTrue);
    // 無障礙的點按（沒有指標事件）：電腦上一樣當成滑鼠。
    tester.semantics.tap(find.semantics.byLabel('模型：Opus'));
    await tester.pumpAndSettle();
    expect(find.text('Sonnet'), findsOneWidget);
    expect(field.hasFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(field.hasFocus, isTrue);
    semantics.dispose();
  });

  testWidgets('膠囊：28 高，左右 8、框 1、圖示 14 與字隔 4，小箭頭 12 吃掉 3 的內距', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(_stage(Brightness.light, _mode, modeMenu(value: ValueNotifier('default'))));
    await tester.pump();
    // session-composer-desktop-light.txt：button.option-chip.is-inline.is-mode [421.9,783 89.2×28]，盾牌 [430.9 14×14]，
    // 字從 448.9，小箭頭 [493.1,791 12×12]（右緣 505.1，離膠囊右緣 6）。
    final chip = _rect(tester, find.bySemanticsLabel('审批模式：Manual'));
    expect(chip.left, moreOrLessEquals(421.9, epsilon: 0.05));
    expect(chip.height, moreOrLessEquals(28, epsilon: 0.01));
    final icons = find.descendant(of: find.bySemanticsLabel('审批模式：Manual'), matching: find.byType(TapIconView));
    final shield = _rect(tester, icons.first);
    expect(shield.width, moreOrLessEquals(14, epsilon: 0.01));
    expect(shield.left - chip.left, moreOrLessEquals(9, epsilon: 0.05));
    final text = _rect(
      tester,
      find.descendant(of: find.bySemanticsLabel('审批模式：Manual'), matching: find.text('Manual')),
    );
    expect(text.left - shield.right, moreOrLessEquals(4, epsilon: 0.05));
    final caret = _rect(tester, icons.last);
    expect(caret.width, moreOrLessEquals(12, epsilon: 0.01));
    expect(chip.right - caret.right, moreOrLessEquals(6, epsilon: 0.05));
    expect(caret.left - text.right, moreOrLessEquals(4, epsilon: 0.05));
  });

  testWidgets('審批模式：兩行的一項 46.5 高（內距 5.5 29 5.5 9），標題 24.5 高，勾在右邊 9；浮在膠囊上方 6、左緣對齊', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(_stage(Brightness.light, _mode, modeMenu(value: ValueNotifier('default'))));
    final chip = _rect(tester, find.bySemanticsLabel('审批模式：Manual'));
    await _open(tester, '审批模式：Manual');
    final box = _rect(tester, menu);
    expect(box.left, moreOrLessEquals(421.9, epsilon: 0.05));
    expect(chip.top - box.bottom, moreOrLessEquals(6, epsilon: 0.05));
    expect(box.width, moreOrLessEquals(244.1, epsilon: 1.5));
    expect(box.height, moreOrLessEquals(219.5, epsilon: 2.0));
    final first = _rect(tester, find.bySemanticsLabel('Manual'));
    expect(first.left - box.left, moreOrLessEquals(4.5, epsilon: 0.05));
    expect(first.width, moreOrLessEquals(box.width - 9, epsilon: 0.05));
    expect(first.top - box.top, moreOrLessEquals(28.95, epsilon: 0.6));
    expect(first.height, moreOrLessEquals(46.52, epsilon: 0.5));
    final second = _rect(tester, find.bySemanticsLabel('Accept edits'));
    expect(second.top, moreOrLessEquals(first.bottom, epsilon: 0.05));
    expect(_rect(tester, _in('Manual', find.text('Manual'))).left - first.left, moreOrLessEquals(9, epsilon: 0.05));
    final check = _rect(tester, _in('Manual', find.byType(TapIconView)));
    expect(check.width, moreOrLessEquals(13.5, epsilon: 0.01));
    expect(first.right - check.right, moreOrLessEquals(9, epsilon: 0.05));
    expect(check.center.dy, moreOrLessEquals(first.center.dy, epsilon: 0.05));
    expect(_rect(tester, find.text('审批模式')).left - box.left, moreOrLessEquals(13.5, epsilon: 0.05));
  });

  testWidgets('模型（精簡）：一項一行 30 高、說明隔 7，分隔線上下 3.5，開關列與動作 30 高；選單 292×265', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(_stage(Brightness.light, _model, modelMenu()));
    final chip = _rect(tester, find.bySemanticsLabel('模型：Opus'));
    await _open(tester, '模型：Opus');
    final box = _rect(tester, menu);
    expect(box.left, moreOrLessEquals(940.1, epsilon: 0.05));
    expect(chip.top - box.bottom, moreOrLessEquals(6, epsilon: 0.05));
    expect(box.width, moreOrLessEquals(292, epsilon: 0.05));
    expect(box.height, moreOrLessEquals(263, epsilon: 1));
    final opus = _rect(tester, find.bySemanticsLabel('Opus'));
    expect(opus.top - box.top, moreOrLessEquals(4.5, epsilon: 0.05));
    expect(opus.left - box.left, moreOrLessEquals(4.5, epsilon: 0.05));
    expect(opus.height, moreOrLessEquals(30, epsilon: 0.01));
    expect(_rect(tester, find.bySemanticsLabel('Sonnet')).top, moreOrLessEquals(opus.bottom, epsilon: 0.05));
    final name = _rect(tester, _in('Opus', find.text('Opus')));
    expect(name.left - opus.left, moreOrLessEquals(9, epsilon: 0.05));
    expect(
      _rect(tester, _in('Opus', find.text('最新的 Opus，适合复杂推理'))).left - name.right,
      moreOrLessEquals(7, epsilon: 0.05),
    );
    final last = _rect(tester, find.bySemanticsLabel('默认模型'));
    final toggle = _rect(tester, find.bySemanticsLabel('快速模式'));
    expect(toggle.height, moreOrLessEquals(30, epsilon: 0.01));
    expect(toggle.top - last.bottom, moreOrLessEquals(8, epsilon: 0.05));
    final knob = _rect(
      tester,
      find.descendant(of: find.bySemanticsLabel('快速模式'), matching: find.byType(AnimatedContainer)),
    );
    expect(knob.width, moreOrLessEquals(28, epsilon: 0.01));
    expect(knob.height, moreOrLessEquals(16, epsilon: 0.01));
    expect(toggle.right - knob.right, moreOrLessEquals(9, epsilon: 0.05));
    final action = _rect(tester, find.bySemanticsLabel('其他模型…'));
    expect(action.height, moreOrLessEquals(30, epsilon: 0.01));
    expect(action.top - toggle.bottom, moreOrLessEquals(8, epsilon: 0.05));
    final icon = _rect(tester, _in('其他模型…', find.byType(TapIconView)));
    expect(icon.width, moreOrLessEquals(14, epsilon: 0.01));
    expect(icon.left - action.left, moreOrLessEquals(9, epsilon: 0.05));
    expect(_rect(tester, _in('其他模型…', find.text('其他模型…'))).left - icon.right, moreOrLessEquals(8, epsilon: 0.05));
  });

  testWidgets('思考強度（會話裡）：內距 9 12 8、滑桿 246×28、「Auto」上面隔 5、確認鍵 28 高；放不下時貼著右邊 8', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(
      _stage(Brightness.light, _effort, effortMenu(value: ValueNotifier('medium'), confirm: true)),
    );
    final chip = _rect(tester, find.bySemanticsLabel('思考强度：Medium'));
    await _open(tester, '思考强度：Medium');
    final box = _rect(tester, menu);
    expect(box.left, moreOrLessEquals(1280 - 8 - 272, epsilon: 0.05));
    expect(chip.top - box.bottom, moreOrLessEquals(6, epsilon: 0.05));
    expect(box.width, moreOrLessEquals(272, epsilon: 0.05));
    expect(box.height, moreOrLessEquals(201, epsilon: 2.0));
    final slider = _rect(tester, track);
    expect(slider.left - box.left, moreOrLessEquals(13, epsilon: 0.05));
    expect(slider.width, moreOrLessEquals(246, epsilon: 0.05));
    expect(slider.height, moreOrLessEquals(28, epsilon: 0.01));
    expect(slider.top - box.top, moreOrLessEquals(53.1, epsilon: 1.0));
    final auto = _rect(tester, find.bySemanticsLabel('Auto'));
    // 「Auto」那一顆連上面隔的 5：5 + 28。
    expect(auto.height, moreOrLessEquals(33, epsilon: 0.05));
    expect(auto.left - box.left, moreOrLessEquals(13, epsilon: 0.05));
    final go = _rect(tester, find.bySemanticsLabel('确认切换'));
    expect(go.height, moreOrLessEquals(28, epsilon: 0.01));
    expect(box.right - go.right, moreOrLessEquals(13, epsilon: 0.05));
    expect(go.top - auto.bottom, moreOrLessEquals(13, epsilon: 0.05));
    expect(box.bottom - go.bottom, moreOrLessEquals(7.5, epsilon: 1.0));
  });

  // 網頁端 desk 情境加 `HOVER=审批模式：Manual`、`HOVER=思考强度：Medium` 量的：滑過的那一顆 bg=#f3f3f5（--muted）、字
  // #090910（--fg），圖示與小箭頭照舊 #686871；思考強度平常是淡的字，滑過也變深（`.option-chip.is-inline:hover` 比它具體）。
  testWidgets('膠囊：滑鼠移上去淡灰底、字變深（思考強度也是），圖示照舊淡；移開恢復', (tester) async {
    await _desktop(tester);
    const c = TapColors.light;
    Color? background(String chip) =>
        (tester
                    .widget<Container>(
                      find.descendant(of: find.bySemanticsLabel(chip), matching: find.byType(Container)).first,
                    )
                    .decoration
                as BoxDecoration?)
            ?.color;
    Color? color(String text) => tester.widget<Text>(find.text(text)).style?.color;
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    await tester.pumpWidget(_stage(Brightness.light, _mode, modeMenu(value: ValueNotifier('default'))));
    expect(background('审批模式：Manual'), const Color(0x00000000));
    expect(color('Manual'), c.fg2);
    await mouse.moveTo(tester.getCenter(find.bySemanticsLabel('审批模式：Manual')));
    await tester.pump();
    expect(background('审批模式：Manual'), c.muted);
    expect(color('Manual'), c.fg);
    expect(
      tester
          .widget<TapIconView>(
            find.descendant(of: find.bySemanticsLabel('审批模式：Manual'), matching: find.byType(TapIconView)).first,
          )
          .color,
      c.mutedFg,
    );
    await mouse.moveTo(Offset.zero);
    await tester.pump();
    expect(background('审批模式：Manual'), const Color(0x00000000));
    expect(color('Manual'), c.fg2);

    // Overlay 的 initialEntries 只在第一次建立時放進去：先拆掉再換上思考強度。
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      _stage(Brightness.light, _effort, effortMenu(value: ValueNotifier('medium'), confirm: true)),
    );
    expect(color('Medium'), c.mutedFg);
    await mouse.moveTo(tester.getCenter(find.bySemanticsLabel('思考强度：Medium')));
    await tester.pump();
    expect(background('思考强度：Medium'), c.muted);
    expect(color('Medium'), c.fg);
  });

  testWidgets('思考強度（會話裡，手機）：選單 232 高，滑桿在它下面 59.2（網頁端 [97,567.4 297.1×232]，滑桿 626.6）', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: true,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (context) => ColoredBox(
                color: TapTheme.colorsOf(context).bg,
                child: Stack(
                  children: [
                    Positioned(left: 250, top: 790, child: effortMenu(value: ValueNotifier('medium'), confirm: true)),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.tap(find.bySemanticsLabel('思考强度：Medium'));
    await tester.pumpAndSettle();
    final box = _rect(tester, menu);
    expect(box.height, moreOrLessEquals(194, epsilon: 0.5));
    expect(_rect(tester, track).top - box.top, moreOrLessEquals(50.6, epsilon: 0.6));
  });

  testWidgets('危險的選項先確認：248 寬、內距 9 9 7，「取消」「确认切换」28 高、隔 8', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(
      _stage(Brightness.light, _mode, modeMenu(value: ValueNotifier('default'), options: [...modes, bypass])),
    );
    await _open(tester, '审批模式：Manual');
    await tester.tap(find.bySemanticsLabel('Bypass permissions'), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();
    final box = _rect(tester, menu);
    expect(box.width, moreOrLessEquals(248 + 9, epsilon: 0.05));
    final go = _rect(tester, find.bySemanticsLabel('确认切换'));
    final cancel = _rect(tester, find.bySemanticsLabel('取消'));
    expect(go.height, moreOrLessEquals(28, epsilon: 0.01));
    expect(cancel.height, moreOrLessEquals(28, epsilon: 0.01));
    expect(go.left - cancel.right, moreOrLessEquals(8, epsilon: 0.05));
    expect(box.right - go.right, moreOrLessEquals(13.5, epsilon: 0.05));
    expect(_rect(tester, find.text('切换到Bypass permissions？')).left - box.left, moreOrLessEquals(13.5, epsilon: 0.05));
    expect(box.bottom - go.bottom, moreOrLessEquals(9.3, epsilon: 1.0));
  });
}
