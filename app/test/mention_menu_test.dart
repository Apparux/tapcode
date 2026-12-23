// 輸入卡的 @ 引用清單：照網頁端量的數字比（app/tool/spec/measure.mjs 的 mention 情境，手機 402×874：清單在輸入卡的框
// 裡面左右各縮 1、底邊在輸入卡上緣往上 5；一列 31.6 高，檔名離列的左緣 10，資料夾跟在檔名後面 12），點了、鍵盤上下選與
// Enter、Esc 收起，檔案清單還在讀時的那一列，與淺色、深色的截圖（goldens/mention_*：打了「@」，列出改過的兩個檔與最上層
// 的 README.md，跟 mention-phone-*.png 比；網頁端輸入框下面另有繁體轉換的預覽，App 還沒有插件槽，輸入卡矮 37.6）。
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/theme/theme.dart';

import 'golden_tones.dart';
import 'login_test.dart' show phone, wrap;

/// 截圖的那一塊：整個畫面（402×874，1 倍）。清單畫在這一塊自己的 Overlay 裡，才截得到。
const shot = ValueKey('mention-shot');

const files = ['README.md', 'package.json', 'src/login.ts', 'src/token.ts', 'web/src/composer.ts'];
const changed = ['src/login.ts', 'src/token.ts'];

/// 測試後端的專案（app/tool/preview/backend.mjs）：改過 src/login.ts、新增 src/token.ts，最上層一個 README.md。
const webFiles = ['README.md', 'src/login.ts', 'src/token.ts'];

class Bench {
  final controller = TextEditingController();
  final focus = FocusNode();
  final source = ValueNotifier<List<String>?>(null);
  var loads = 0;
  final sent = <String>[];

  Widget build() => RepaintBoundary(
    key: shot,
    child: Overlay(
      initialEntries: [
        OverlayEntry(
          builder: (context) => ColoredBox(
            color: TapTheme.colorsOf(context).bg,
            child: Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: ValueListenableBuilder(
                  valueListenable: source,
                  builder: (context, list, _) => Composer(
                    agent: 'claude',
                    controller: controller,
                    focusNode: focus,
                    canInput: true,
                    blocked: '',
                    busy: false,
                    working: false,
                    pending: false,
                    onSend: (text, enter) async {
                      sent.add(text);
                      return true;
                    },
                    onInterrupt: () {},
                    mention: MentionSource(files: list, changed: changed, load: () => loads++),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

Future<Bench> open(WidgetTester tester, {List<String>? list = files, Brightness brightness = Brightness.light}) async {
  await phone(tester);
  final bench = Bench()..source.value = list;
  await tester.pumpWidget(wrap(bench.build(), brightness));
  await tester.enterText(find.byType(EditableText), '@');
  // 還在讀檔案清單時那一列在轉圈，等不到靜止：走過冒出來的 160ms 就好（第一格浮出、第二格動畫的起點）。
  if (list == null) {
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  } else {
    await tester.pumpAndSettle();
  }
  return bench;
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('打了「@」：先列改過的檔，再列最上層的（${brightness.name}）', (tester) async {
      await open(tester, list: webFiles, brightness: brightness);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/mention_${brightness.name}.png'));
    });
  }

  testWidgets('位置照網頁端：在輸入卡的框裡面左右各縮 1，底邊在輸入卡上緣往上 5；一列 31.6，檔名、資料夾的位置', (tester) async {
    await open(tester, list: webFiles);
    final card = tester.getRect(find.byType(Composer));
    final login = tester.getRect(find.bySemanticsLabel('login.ts src'));
    final readme = tester.getRect(find.bySemanticsLabel('README.md'));
    // mention-phone-light.txt：輸入卡 [6,733.6 390×…]，清單 [7,623.9 388×104.7]（框 1、留白 4），列 [12,628.9 378×31.6]。
    expect(login.left - card.left, moreOrLessEquals(12 - 6, epsilon: 0.1));
    expect(login.width, moreOrLessEquals(378, epsilon: 0.1));
    expect(login.height, moreOrLessEquals(31.6, epsilon: 0.1));
    expect(card.top - readme.bottom, moreOrLessEquals(733.6 - 723.6, epsilon: 0.2));
    // 檔名在 [22,634.9 48×18.1]，資料夾在 [82,636.9 18×16]（跟檔名對齊基線）。
    final name = tester.getRect(find.text('login.ts'));
    final folder = tester.getRect(find.text('src').first);
    expect(name.left - login.left, moreOrLessEquals(10, epsilon: 0.1));
    expect(folder.left - name.right, moreOrLessEquals(12, epsilon: 0.1));
    expect(name.width, moreOrLessEquals(48, epsilon: 0.5));
  });

  testWidgets('點一個檔案：換成「@路徑 」，游標在空白後面，清單收起', (tester) async {
    final bench = await open(tester);
    await tester.tap(find.bySemanticsLabel('token.ts src'));
    await tester.pumpAndSettle();
    expect(bench.controller.text, '@src/token.ts ');
    expect(bench.controller.selection, const TextSelection.collapsed(offset: 14));
    expect(bench.focus.hasFocus, isTrue);
    expect(find.bySemanticsLabel('login.ts src'), findsNothing);
  });

  testWidgets('打了字照檔名搜尋；草稿後面的字留著', (tester) async {
    final bench = await open(tester);
    bench.controller.value = const TextEditingValue(
      text: '看看 @compo 有没有问题',
      selection: TextSelection.collapsed(offset: 9),
    );
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('composer.ts web/src'), findsOneWidget);
    expect(find.bySemanticsLabel('README.md'), findsNothing);
    await tester.tap(find.bySemanticsLabel('composer.ts web/src'));
    await tester.pumpAndSettle();
    expect(bench.controller.text, '看看 @web/src/composer.ts 有没有问题');
    expect(bench.controller.selection.extentOffset, '看看 @web/src/composer.ts '.length);
  });

  testWidgets('鍵盤：下鍵選下一個、Enter 放進去；Esc 收起，字留著', (tester) async {
    final bench = await open(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    final selected = tester.getSemantics(find.bySemanticsLabel('token.ts src')).flagsCollection.isSelected;
    expect(selected.toString(), endsWith('isTrue'));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(bench.controller.text, '@src/token.ts ');
    expect(bench.sent, isEmpty);
    // 上鍵從第一個繞到最後一個。
    bench.controller.value = const TextEditingValue(text: '@', selection: TextSelection.collapsed(offset: 1));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(bench.controller.text, '@web/src/composer.ts ');
    bench.controller.value = const TextEditingValue(text: '再看 @', selection: TextSelection.collapsed(offset: 4));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('login.ts src'), findsNothing);
    expect(bench.controller.text, '再看 @');
  });

  testWidgets('檔案清單還沒讀到：打了 @ 才去讀，先列改過的檔，最後一列寫正在读取', (tester) async {
    final bench = await open(tester, list: null);
    expect(bench.loads, greaterThan(0));
    expect(find.bySemanticsLabel('login.ts src'), findsOneWidget);
    expect(find.text('正在读取项目的文件…'), findsOneWidget);
    // 讀到了：照清單列出，那一列拿掉。
    bench.source.value = files;
    await tester.pumpAndSettle();
    expect(find.text('正在读取项目的文件…'), findsNothing);
    expect(find.bySemanticsLabel('README.md'), findsOneWidget);
  });

  testWidgets('信箱、打完的引用、游標在 @ 前面：不列', (tester) async {
    final bench = await open(tester);
    for (final (text, caret) in [('mail me@example.com', 19), ('@App.tsx 好了', 11), ('看 @App', 1)]) {
      bench.controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: caret),
      );
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('README.md'), findsNothing, reason: text);
      expect(find.text('正在读取项目的文件…'), findsNothing, reason: text);
    }
  });
}
