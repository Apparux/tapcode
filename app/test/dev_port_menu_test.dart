// 頂欄「⋯」的「预览开发服务器…」那一層與「其他端口…」：照網頁端量的數字比（app/tool/spec/measure.mjs 的
// status-devport* 情境，手機 402×874），點了發生什麼，與淺色、深色的截圖（goldens/dev_ports_*：開著 5173（node）與
// 8080（python3）的那一層，跟 status-devport-phone-*.png 比）。「更多操作」那顆按鈕在頂欄右上角（右緣 400、上緣 6.2）。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/more_menu.dart';
import 'package:tap_code/ui/drop_menu.dart' show LevelHead;

import 'golden_tones.dart';
import 'login_test.dart' show enabled, phone, wrap;

const ports = [DevPort(port: 5173, pid: 4242, command: 'node'), DevPort(port: 8080, pid: 4243, command: 'python3')];

/// 截圖的那一塊：整個畫面（402×874，1 倍）。選單畫在這一塊自己的 Overlay 裡，才截得到。
const shot = ValueKey('menu-shot');

Widget scene(List<String> calls, {List<DevPort> open = ports, bool goal = false}) => RepaintBoundary(
  key: shot,
  child: Overlay(
    initialEntries: [
      OverlayEntry(
        builder: (context) => Stack(
          children: [
            Positioned(
              left: 400 - 31.6,
              top: 6.2,
              child: MoreMenu(
                running: true,
                transcript: true,
                fontSize: 12,
                onFontSize: (_) {},
                onCopyTerminal: () {},
                onTerminate: () async {},
                onMissing: (name) => calls.add('未做 $name'),
                goal: goal,
                onGoal: () => calls.add('目标'),
                ports: open,
                onPreview: (port) => calls.add('预览 $port'),
              ),
            ),
          ],
        ),
      ),
    ],
  ),
);

Future<void> openLevel(
  WidgetTester tester,
  List<String> calls, {
  List<DevPort> open = ports,
  Brightness? brightness,
}) async {
  await phone(tester);
  await tester.pumpWidget(wrap(scene(calls, open: open), brightness ?? Brightness.light));
  await tester.tap(find.bySemanticsLabel('更多操作'));
  await tester.pumpAndSettle();
  await tester.tap(find.bySemanticsLabel('预览开发服务器…'));
  await tester.pumpAndSettle();
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('「预览开发服务器」那一層（${brightness.name}）', (tester) async {
      await openLevel(tester, [], brightness: brightness);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/dev_ports_${brightness.name}.png'));
    });
  }

  testWidgets('那一層：選單 252 寬，一個連接埠一列 34（右邊寫程式名稱），「其他端口…」上面隔 7', (tester) async {
    await openLevel(tester, []);
    // 選單的框：返回列往外 4.5（框 1、內距 3.5）。
    final menu = tester.getRect(find.byType(LevelHead)).inflate(4.5);
    expect(menu.width, moreOrLessEquals(252, epsilon: 0.1));
    final first = tester.getRect(find.bySemanticsLabel(':5173'));
    expect(first.height, moreOrLessEquals(34, epsilon: 0.1));
    expect(first.width, moreOrLessEquals(243, epsilon: 0.1));
    expect(first.top - menu.top, moreOrLessEquals(41.5, epsilon: 0.1));
    expect(tester.getRect(find.bySemanticsLabel(':8080')).top - first.top, moreOrLessEquals(34, epsilon: 0.1));
    expect(tester.getRect(find.bySemanticsLabel('其他端口…')).top - first.top, moreOrLessEquals(75, epsilon: 0.1));
    expect(find.text('node'), findsOneWidget);
    expect(find.text('python3'), findsOneWidget);
    expect(tester.getRect(find.text('node')).right, moreOrLessEquals(first.right - 9, epsilon: 0.2));
  });

  testWidgets('選一個連接埠：選單收起、打開那個連接埠的預覽', (tester) async {
    final calls = <String>[];
    await openLevel(tester, calls);
    await tester.tap(find.bySemanticsLabel(':8080'));
    await tester.pumpAndSettle();
    expect(calls, ['预览 8080']);
    expect(find.bySemanticsLabel('其他端口…'), findsNothing);
  });

  testWidgets('沒有開著的連接埠：先說明，「其他端口…」上面不隔線', (tester) async {
    await openLevel(tester, [], open: const []);
    expect(find.text('本会话尚无运行中的开发服务器。CLI 启动开发服务器（例如 npm run dev）后，端口将显示在此处与输入卡下方。'), findsOneWidget);
    final menu = tester.getRect(find.byType(LevelHead)).inflate(4.5);
    expect(tester.getRect(find.bySemanticsLabel('其他端口…')).top - menu.top, moreOrLessEquals(100.5, epsilon: 1.5));
  });

  testWidgets('其他端口：只收數字、1024 以上才按得下「打开」；取消回到上一層', (tester) async {
    final calls = <String>[];
    await openLevel(tester, calls);
    await tester.tap(find.bySemanticsLabel('其他端口…'));
    await tester.pumpAndSettle();
    expect(find.text('127.0.0.1:'), findsOneWidget);
    expect(find.textContaining('Tap-Code 代为访问本机的端口'), findsOneWidget);
    expect(enabled(tester, '打开'), isFalse);
    await tester.enterText(find.byType(EditableText), '8a0');
    await tester.pump();
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '80');
    expect(enabled(tester, '打开'), isFalse);
    await tester.enterText(find.byType(EditableText), '30000123');
    await tester.pump();
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '30000');
    expect(enabled(tester, '打开'), isTrue);
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(':5173'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('其他端口…'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '3000');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('打开'));
    await tester.pumpAndSettle();
    expect(calls, ['预览 3000']);
    expect(find.text('127.0.0.1:'), findsNothing);
  });

  testWidgets('「设定目标…」「修改目标…」打開設定目標的面板', (tester) async {
    final calls = <String>[];
    await phone(tester);
    await tester.pumpWidget(wrap(scene(calls), Brightness.light));
    await tester.tap(find.bySemanticsLabel('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('设定目标…'));
    await tester.pumpAndSettle();
    expect(calls, ['目标']);
    // Overlay 只在第一次建立時放進 initialEntries：先拿掉再換成有目標的。
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(wrap(scene(calls, goal: true), Brightness.light));
    await tester.tap(find.bySemanticsLabel('更多操作'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('修改目标…'), findsOneWidget);
  });
}
