// 「输入权属于其他设备」（pages/session/handoff.dart）：卡片畫在會話畫面最上層、對著輸入卡的正中間。確認的卡片比輸入卡高，
// 上下伸出輸入卡；伸出去的「取消」「确认切换」照樣點得到（放在最上層以避免被輸入卡裁切點不到）。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/handoff.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;

/// 會話畫面的排法：上面是對話，最下面一張 40 高的輸入卡（錨點在它上面），下面一列狀態列；卡片畫在最上層。
Widget _screen(LayerLink link, VoidCallback onSwitch, {bool occupied = true}) => Stack(
  children: [
    Column(
      children: [
        const Expanded(child: SizedBox()),
        Padding(
          padding: const EdgeInsets.all(6),
          child: SizedBox(
            height: 40,
            child: Stack(
              children: [Positioned.fill(child: HandoffAnchor(link: link))],
            ),
          ),
        ),
        const SizedBox(height: 30),
      ],
    ),
    HandoffLayer(link: link, onSwitch: onSwitch, occupied: occupied),
  ],
);

void main() {
  testWidgets('輸入權暫時空著也有明確接手入口，單擊直接切換不彈確認框', (tester) async {
    await phone(tester);
    var switched = 0;
    await tester.pumpWidget(wrap(_screen(LayerLink(), () => switched++, occupied: false), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.text('当前设备尚未取得输入权'), findsOneWidget);
    expect(find.text('输入权属于其他设备'), findsNothing);
    await tester.tap(find.text('切换到这台'));
    await tester.pumpAndSettle();
    expect(switched, 1);
    expect(find.text('切换到这台设备输入？'), findsNothing);
    expect(find.text('确认切换'), findsNothing);
  });

  testWidgets('確認的卡片比輸入卡高：「取消」「确认切换」都點得到', (tester) async {
    await phone(tester);
    final link = LayerLink();
    var switched = 0;
    await tester.pumpWidget(wrap(_screen(link, () => switched++), Brightness.light));
    await tester.pumpAndSettle();
    // 卡片對著輸入卡的正中間（輸入卡從 874 − 36 − 40 到 874 − 36）。
    final pill = tester.getCenter(find.text('输入权属于其他设备'));
    expect(pill.dy, closeTo(874 - 36 - 20, 2));
    await tester.tap(find.text('切换到这台'));
    await tester.pumpAndSettle();
    // 有人佔用時不直接切換，先彈出確認卡片。
    expect(switched, 0);
    expect(find.text('切换后，其他设备只能查看此会话。'), findsOneWidget);
    // 確認的卡片比輸入卡高，上下伸出去：「确认切换」在輸入卡下面（狀態列那一帶）。
    expect(tester.getCenter(find.text('确认切换')).dy, greaterThan(874 - 36));
    expect(tester.getRect(find.text('切换到这台设备输入？')).top, lessThan(874 - 36 - 40));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('切换到这台'), findsOneWidget);
    await tester.tap(find.text('切换到这台'));
    await tester.pumpAndSettle();
    // 按鈕各自是語意樹裡的節點（iOS 上卡片有名稱時整塊是一個元素，裡面的按鈕點不到）。
    final semantics = tester.ensureSemantics();
    expect(find.bySemanticsLabel('确认切换'), findsOneWidget);
    expect(find.bySemanticsLabel('取消'), findsOneWidget);
    semantics.dispose();
    await tester.tap(find.text('确认切换'));
    await tester.pumpAndSettle();
    expect(switched, 1);
  });
}
