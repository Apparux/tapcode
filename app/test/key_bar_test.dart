// 鍵帽列（pages/session/key_bar.dart，網頁端 KeyBar.tsx）：手機 390 寬時一顆 52.3×29.7、間距 4（網頁端 shell 情境量的
// `.keycap`）；按下就送出、方向鍵長按連發、Ctrl/Alt 黏滯（按下的樣子）、停用時淡掉按不下。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/keys.dart';
import 'package:tap_code/pages/session/key_bar.dart';

import 'golden_tones.dart';
import 'login_test.dart' show phone, wrap;

const shot = ValueKey('keybar-shot');

Widget bar({
  Modifiers modifiers = noModifiers,
  bool disabled = false,
  ValueChanged<Modifiers>? onModifiers,
  ValueChanged<KeyId>? onKey,
}) => Align(
  alignment: Alignment.topLeft,
  child: RepaintBoundary(
    key: shot,
    child: Container(
      width: 402,
      padding: const EdgeInsets.fromLTRB(6, 18, 6, 6),
      child: KeyBar(
        disabled: disabled,
        modifiers: modifiers,
        onModifiers: onModifiers ?? (_) {},
        onKey: onKey ?? (_) {},
      ),
    ),
  ),
);

void main() {
  for (final brightness in lightOnly) {
    testWidgets('鍵帽列（${brightness.name}）：兩排各七顆，Ctrl 黏著時是按下的樣子', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(bar(modifiers: (ctrl: true, alt: false)), brightness));
      await tester.pump();
      final esc = tester.getRect(find.bySemanticsLabel('Esc'));
      // 手機鍵帽：右側讓出 22px 避開右緣側滑，7 顆均分 (390 - 22 - 24) / 7 ≈ 49.14，高 37。
      expect(esc.width, closeTo(49.14, 0.01));
      expect(esc.height, closeTo(37.0, 0.01));
      final tab = tester.getRect(find.bySemanticsLabel('Tab'));
      expect(tab.top - esc.bottom, closeTo(4, 0.01));
      expect(tester.getRect(find.bySemanticsLabel('Shift+Tab')).left - esc.right, closeTo(4, 0.01));
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/keybar_${brightness.name}.png'));
    });
  }

  testWidgets('按下就送出；方向鍵長按 380 毫秒後每 70 毫秒連發；Ctrl、Alt 只切換黏滯鍵', (tester) async {
    await phone(tester);
    final keys = <KeyId>[];
    final modifiers = <Modifiers>[];
    await tester.pumpWidget(wrap(bar(onKey: keys.add, onModifiers: modifiers.add), Brightness.light));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('Esc'));
    await tester.tap(find.bySemanticsLabel('回车'));
    expect(keys, [KeyId.esc, KeyId.enter]);
    keys.clear();
    final gesture = await tester.startGesture(tester.getCenter(find.bySemanticsLabel('上方向键')));
    await tester.pump(const Duration(milliseconds: 380));
    await tester.pump(const Duration(milliseconds: 70));
    await tester.pump(const Duration(milliseconds: 70));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 300));
    expect(keys, [KeyId.up, KeyId.up, KeyId.up]);
    await tester.tap(find.bySemanticsLabel('Ctrl 修饰键'));
    await tester.tap(find.bySemanticsLabel('Alt 修饰键'));
    expect(modifiers, [(ctrl: true, alt: false), (ctrl: false, alt: true)]);
    expect(keys, [KeyId.up, KeyId.up, KeyId.up]);
  });

  testWidgets('停用時按不下', (tester) async {
    await phone(tester);
    final keys = <KeyId>[];
    await tester.pumpWidget(wrap(bar(disabled: true, onKey: keys.add), Brightness.light));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('Esc'));
    expect(keys, isEmpty);
  });
}
