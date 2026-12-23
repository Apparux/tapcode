// 拼音組字的分隔字元（ui/ime_commit.dart）：組字沒選字就結束時拿掉，選了字、範圍外的不動；輸入框失去焦點時實際清掉。
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/ime_commit.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;

const _sep = '\u2006';

TextEditingValue _typing(String before, String marked) => TextEditingValue(
  text: before + marked,
  selection: TextSelection.collapsed(offset: before.length + marked.length),
  composing: TextRange(start: before.length, end: before.length + marked.length),
);

void main() {
  test('組字範圍裡的分隔字元拿掉，範圍外的照舊', () {
    expect(committedText(_typing('a${_sep}b ', 'ni${_sep}hao')), 'a${_sep}b nihao');
    expect(committedText(const TextEditingValue(text: 'ni${_sep}hao')), 'ni${_sep}hao');
    expect(committedText(_typing('', 'nihao')), 'nihao');
  });

  test('組字沒換字就結束：清掉分隔字元、游標往前挪；選了字或還在組字不動', () {
    final before = _typing('x ', 'o${_sep}n');
    final cleared = before.copyWith(composing: TextRange.empty);
    final fixed = settleComposing(before, cleared)!;
    expect(fixed.text, 'x on');
    expect(fixed.selection, const TextSelection.collapsed(offset: 4));
    expect(fixed.composing, TextRange.empty);
    // 選了候選字：整段換掉了，不動。
    expect(settleComposing(before, const TextEditingValue(text: 'x 哦')), isNull);
    // 還在組字：不動。
    expect(settleComposing(before, _typing('x ', 'o${_sep}n${_sep}g')), isNull);
    // 原本就不在組字：不動。
    expect(settleComposing(cleared, cleared), isNull);
  });

  testWidgets('組字中失去焦點（點「收起键盘」、點別處）：欄位裡不留分隔字元', (tester) async {
    await phone(tester);
    ImeCommit.install();
    final controller = TextEditingController();
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      wrap(
        Align(
          alignment: Alignment.topCenter,
          child: CupertinoTextField(controller: controller, focusNode: focus),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.byType(CupertinoTextField));
    await tester.pump();
    expect(focus.hasFocus, isTrue);
    // 系統送來的組字（iOS 的拼音：音節之間是 U+2006）。
    tester.testTextInput.updateEditingValue(_typing('', 'o${_sep}n'));
    await tester.pump();
    expect(controller.text, 'o${_sep}n');
    focus.unfocus();
    await tester.pump();
    expect(controller.text, 'on');
    expect(controller.value.composing, TextRange.empty);
    // 之後再拿到焦點、選了候選字：照系統給的。
    await tester.tap(find.byType(CupertinoTextField));
    await tester.pump();
    tester.testTextInput.updateEditingValue(_typing('on', 'ni${_sep}hao'));
    await tester.pump();
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: 'on你好', selection: TextSelection.collapsed(offset: 4)),
    );
    await tester.pump();
    focus.unfocus();
    await tester.pump();
    expect(controller.text, 'on你好');
  });

  testWidgets('組字中點了輸入框以外（離開就存的欄位、按鈕）：存下與讀到的都不帶分隔字元', (tester) async {
    await phone(tester);
    ImeCommit.install();
    final controller = TextEditingController();
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    final saved = <String>[];
    // 頁面「離開輸入框就存」：監聽比 EditableText 的 clearComposing 先跑（設定頁的 AutoText 就是這樣）。
    focus.addListener(() {
      if (!focus.hasFocus) saved.add(controller.text);
    });
    final pressed = <String>[];
    await tester.pumpWidget(
      wrap(
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          // 點頁面的空白處收起鍵盤（ui/page_sheet.dart）。
          onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
          child: Column(
            children: [
              CupertinoTextField(controller: controller, focusNode: focus),
              GestureDetector(
                onTap: () => pressed.add(controller.text),
                child: const SizedBox(width: 120, height: 40, child: Text('添加')),
              ),
              const SizedBox(height: 400),
            ],
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.byType(CupertinoTextField));
    await tester.pump();
    tester.testTextInput.updateEditingValue(_typing('', 'o${_sep}n'));
    await tester.pump();
    // 按鈕不拿焦點：按下時已確認，讀到的是字母。
    await tester.tap(find.text('添加'));
    await tester.pump();
    expect(pressed, ['on']);
    expect(focus.hasFocus, isTrue);
    // 再組一次字，點空白處：離開就存的監聽讀到的是字母。
    tester.testTextInput.updateEditingValue(_typing('on', 'ni${_sep}hao'));
    await tester.pump();
    await tester.tapAt(const Offset(200, 600));
    await tester.pump();
    expect(focus.hasFocus, isFalse);
    expect(saved, ['onnihao']);
    expect(controller.text, 'onnihao');
  });

  testWidgets('組字中點輸入框裡面（移游標）：交給系統，不確認組字', (tester) async {
    await phone(tester);
    ImeCommit.install();
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      wrap(
        Align(
          alignment: Alignment.topCenter,
          child: CupertinoTextField(controller: controller),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.byType(CupertinoTextField));
    await tester.pump();
    tester.testTextInput.updateEditingValue(_typing('', 'ni${_sep}hao'));
    await tester.pump();
    final down = await tester.startGesture(tester.getCenter(find.byType(EditableText)));
    await tester.pump();
    expect(controller.value.composing.isCollapsed, isFalse);
    expect(controller.text, 'ni${_sep}hao');
    await down.up();
  });
}
