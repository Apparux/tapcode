// 做完了、只剩後台命令在跑時的「后台在跑」膠囊（pages/session/background_pill.dart，網頁端 Conversation.tsx 的 BackgroundPill）：
// 寫法（一個命令時接著跑了多久、好幾個時寫「等 N 个」、看不出是哪些命令時只寫「后台命令还在跑」）、點了往上展開清單（再點、
// 點外面、Esc 收起），位置照網頁端量的（measure.mjs 的 background 情境：膠囊 33.4 高，清單在膠囊上方 8、寬 370），與淺色、
// 深色的截圖（goldens/background_pill_*，跟 background-open-phone-*.png 比）。
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/background_pill.dart';
import 'package:tap_code/theme/theme.dart';

import 'login_test.dart' show phone, wrap;
import 'test_now.dart';

const shot = ValueKey('background-shot');

List<BackgroundTask> tasks(int now) => [
  BackgroundTask(command: 'npm run dev', description: '开发服务器', startedAt: now - 12 * 60000),
  BackgroundTask(command: 'python3 -m http.server 8080', startedAt: now - 3 * 60000),
];

/// 對話區底部（402 寬）：膠囊在輸入卡上方，跟網頁端一樣左右各留 16、置中。
Widget scene(List<BackgroundTask> list) => RepaintBoundary(
  key: shot,
  child: Overlay(
    initialEntries: [
      OverlayEntry(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Stack(
            children: [
              Positioned(
                left: 16,
                right: 16,
                bottom: 142.4,
                child: LayoutBuilder(
                  builder: (context, box) => Center(
                    child: BackgroundPill(tasks: list, maxWidth: box.maxWidth + 32 - 104, paneWidth: box.maxWidth + 32),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ],
  ),
);

Future<void> show(WidgetTester tester, List<BackgroundTask> list, {Brightness brightness = Brightness.light}) async {
  await phone(tester);
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(wrap(scene(list), brightness));
  await tester.pump();
}

void main() {
  testWidgets('寫法：好幾個寫「等 N 个」，一個時接著跑了多久，看不出是哪些時只寫「后台命令还在跑」', (tester) async {
    final now = testNow;
    await show(tester, tasks(now));
    expect(find.text('后台在跑 · 开发服务器 等 2 个'), findsOneWidget);
    // background-closed-phone-light.txt：膠囊 [92,698.2 218×33.4]。
    final pill = tester.getRect(find.bySemanticsLabel('后台在跑 · 开发服务器 等 2 个'));
    expect(pill.height, moreOrLessEquals(33.4, epsilon: 0.6));
    await show(tester, tasks(now).sublist(0, 1));
    expect(find.text('后台在跑 · 开发服务器'), findsOneWidget);
    expect(find.textContaining('12m'), findsOneWidget);
    await show(tester, const []);
    expect(find.text('后台命令还在跑'), findsOneWidget);
    await tester.tap(find.text('后台命令还在跑'));
    await tester.pump();
    expect(find.text('后台在跑的命令'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('點了往上展開清單（膠囊上方 8、寬 370），再點、點外面、Esc 收起', (tester) async {
    final now = testNow;
    await show(tester, tasks(now));
    final label = find.bySemanticsLabel('后台在跑 · 开发服务器 等 2 个');
    await tester.tap(label);
    await tester.pump();
    expect(find.text('后台在跑的命令'), findsOneWidget);
    expect(find.text('跑完会通知 CLI，它接着处理'), findsOneWidget);
    expect(find.text('开发服务器'), findsOneWidget);
    expect(find.text('npm run dev'), findsOneWidget);
    // 沒有說明的命令只寫命令本身（底下不再列一次）。
    expect(find.text('python3 -m http.server 8080'), findsOneWidget);
    // background-open-phone-light.txt：清單 [16,581.9 370×108.2]，底邊在膠囊上緣（698.2）往上 8。
    final list = tester.getRect(find.ancestor(of: find.text('后台在跑的命令'), matching: find.byType(Container)).first);
    final pill = tester.getRect(label);
    expect(list.width, moreOrLessEquals(370, epsilon: 0.1));
    expect(pill.top - list.bottom, moreOrLessEquals(8, epsilon: 0.1));
    expect(list.center.dx, moreOrLessEquals(pill.center.dx, epsilon: 0.1));
    expect(list.height, moreOrLessEquals(108.2, epsilon: 2));
    // 再點：收起。
    await tester.tap(label);
    await tester.pump();
    expect(find.text('后台在跑的命令'), findsNothing);
    // 點外面：收起。
    await tester.tap(label);
    await tester.pump();
    await tester.tapAt(const Offset(200, 100));
    await tester.pump();
    expect(find.text('后台在跑的命令'), findsNothing);
    // Esc：收起。
    await tester.tap(label);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.text('后台在跑的命令'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  for (final brightness in Brightness.values) {
    testWidgets('展開的清單（${brightness.name}）', (tester) async {
      // 用時固定：12m 0s、3m 0s。
      final fixed = DateTime(2026, 11, 13, 10);
      await withClock(Clock.fixed(fixed), () async {
        await show(tester, tasks(fixed.millisecondsSinceEpoch), brightness: brightness);
        await tester.tap(find.bySemanticsLabel('后台在跑 · 开发服务器 等 2 个'));
        await tester.pump();
        await expectLater(find.byKey(shot), matchesGoldenFile('goldens/background_pill_${brightness.name}.png'));
        await tester.pumpWidget(const SizedBox());
      });
    });
  }
}
