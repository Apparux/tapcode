// 電腦版的固定 CSS 像素：滑鼠操作時整個畫面放大 14/13（ui/ui_scale.dart），網頁端寫死的
// CSS 像素要乘 desktopPx 才剛好，跟著字級的（calc(N * var(--u))、em）照觸控的數字寫、不乘。預期值是網頁端 1280×860、
// 縮放 1 量的：登入頁是 app/tool/spec/measure.mjs 的 login；「用配对码登录」、輸入卡的「+」與頂欄的「更多操作」是在登入頁、
// 會話裡點開之後用同一個 dump.mjs 量的。
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/automations_page.dart';
import 'package:tap_code/pages/login.dart';
import 'package:tap_code/pages/session/dispatch_dock.dart';
import 'package:tap_code/pages/session/more_menu.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart';
import 'package:tap_code/ui/drop_menu.dart';
import 'package:tap_code/ui/git_notice.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'automations_test.dart' show autoApi, runs;
import 'dispatch_test.dart' show dockApi, dockSessions;
import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _app(Widget home, {bool touch = false}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: touch,
    child: TapThemeScope(brightness: Brightness.light, child: child!),
  ),
  home: home,
);

/// 畫面上的位置（電腦版放大之後，跟網頁端量的同一個座標）。
Rect _rect(WidgetTester tester, Finder finder) => tester.getRect(finder);

/// 輸入框的框（`.input-label` 底下的 `input`）。
Finder _field(int index) =>
    find.ancestor(of: find.byType(EditableText).at(index), matching: find.byType(AnimatedContainer)).first;

void main() {
  group('登入頁（電腦，Bento 卡片）', () {
    testWidgets('外框 448 寬內距 28 與邊框 1（內容寬 390 起於 445）、圖示框 44、間距 16，輸入框 39 高、「用配对码登录」32 高', (tester) async {
      await _desktop(tester);
      await tester.pumpWidget(_app(LoginPage(onConnect: (_, _) {})));
      await tester.pumpAndSettle();
      // 電腦版登入頁外層 Bento 卡片寬 448（置中於 1280 左緣 416），內距 28、邊框 1，內容欄寬 390、左緣 445。
      final mark = _rect(tester, find.byType(BrandMark));
      expect(mark.left, moreOrLessEquals(445, epsilon: 0.01));
      expect(mark.width, moreOrLessEquals(44, epsilon: 0.01));
      expect(mark.height, moreOrLessEquals(44, epsilon: 0.01));
      final connect = _rect(tester, find.bySemanticsLabel('连接'));
      expect(connect.left, moreOrLessEquals(445, epsilon: 0.01));
      expect(connect.width, moreOrLessEquals(390, epsilon: 0.01));
      expect(connect.height, moreOrLessEquals(34, epsilon: 0.01));
      // 標題在圖示框下面 16 + 6、說明在標題下面 8。
      final title = _rect(tester, find.text('Tap Code'));
      expect(title.top - mark.bottom, moreOrLessEquals(22, epsilon: 0.01));
      // 字的行高取整數（30.6429 排成 31），電腦上 33.4。
      expect(title.height, moreOrLessEquals(33, epsilon: 0.5));
      final lead = _rect(tester, find.textContaining('连接执行机器'));
      expect(lead.top - title.bottom, moreOrLessEquals(8, epsilon: 0.01));
      // 「访问凭据」的框 39 高（上下內距 8、框 1 是 CSS 像素，字的行高 21 照字級）。
      final token = _rect(tester, _field(1));
      expect(token.height, moreOrLessEquals(39, epsilon: 0.01));
      expect(token.width, moreOrLessEquals(390, epsilon: 0.01));
      // 「用配对码登录」：置中、32 高（--hit 是 32u），內距 8、圖示 15。
      final pair = _rect(tester, find.bySemanticsLabel('用配对码登录'));
      expect(pair.height, moreOrLessEquals(32, epsilon: 0.01));
      expect(pair.center.dx, moreOrLessEquals(640, epsilon: 0.5));
      expect(_rect(tester, find.text('用配对码登录')).left - pair.left, moreOrLessEquals(8 + 15 + 6, epsilon: 0.01));
      // 核取方框 16 見方，跟字之間 10。
      final box = _rect(
        tester,
        find.descendant(of: find.byType(CheckRow), matching: find.byType(AnimatedContainer)).first,
      );
      expect(box.width, moreOrLessEquals(16, epsilon: 0.01));
      expect(_rect(tester, find.text('记住此设备')).left - box.right, moreOrLessEquals(10, epsilon: 0.01));
    });

    testWidgets('「用配对码登录」那一頁：「改用访问凭据登录」與「用配对码登录」統一置中（電腦與手機）', (tester) async {
      await _desktop(tester);
      await tester.pumpWidget(_app(LoginPage(onConnect: (_, _) {})));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('用配对码登录'));
      await tester.pumpAndSettle();
      // 電腦版卡片寬 448（置中於 1280），次要切換按鈕統一置中於 640、高 32、左右內距 8。
      var back = _rect(tester, find.bySemanticsLabel('改用访问凭据登录'));
      expect(back.center.dx, moreOrLessEquals(640, epsilon: 0.5));
      expect(back.width, lessThan(390));
      expect(back.height, moreOrLessEquals(32, epsilon: 0.01));
      expect(_rect(tester, find.text('改用访问凭据登录')).left - back.left, moreOrLessEquals(8, epsilon: 0.01));

      tester.view.physicalSize = const Size(402, 874);
      await tester.pumpWidget(_app(LoginPage(onConnect: (_, _) {}), touch: true));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('用配对码登录'));
      await tester.pumpAndSettle();
      back = _rect(tester, find.bySemanticsLabel('改用访问凭据登录'));
      expect(back.center.dx, moreOrLessEquals(201, epsilon: 0.5));
      expect(back.width, lessThan(354));
      expect(_rect(tester, find.text('改用访问凭据登录')).left - back.left, moreOrLessEquals(8, epsilon: 0.01));
    });
  });

  group('從按鈕彈出的選單（電腦，A12）', () {
    const anchor = ValueKey('anchor');
    // 放大前的座標（電腦上整個畫面放大 14/13）：按鈕在畫面上的位置照網頁端（「+」391.9、780；「⋯」右緣 1232、下緣 39）。
    Widget menu({required bool up}) => Material(
      child: Stack(
        children: [
          Positioned(
            left: (up ? 391.9 : 1200) * desktopPx,
            top: (up ? 780 : 7) * desktopPx,
            child: DropMenu(
              up: up,
              anchor: (open, toggle) => GestureDetector(
                onTap: toggle,
                child: SizedBox(key: anchor, width: 32 * desktopPx, height: 32 * desktopPx, child: const Text('开')),
              ),
              builder: (context, levels) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DropItem(icon: TapIcon.imagePlus, label: '上传图片', onTap: () {}),
                  DropItem(icon: TapIcon.slash, label: '斜杠命令', chevron: true, onTap: () {}),
                  const DropLabel('常用命令'),
                  DropItem(icon: TapIcon.eraser, label: '清空对话', end: '/clear', onTap: () {}),
                ],
              ),
            ),
          ),
        ],
      ),
    );

    testWidgets('輸入卡的「+」：最窄 210、列寬 201、列高 30，在按鈕左邊 6、上面 10', (tester) async {
      await _desktop(tester);
      await tester.pumpWidget(_app(menu(up: true)));
      await tester.tap(find.text('开'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final button = _rect(tester, find.byKey(anchor));
      expect(button.left, moreOrLessEquals(391.9, epsilon: 0.01));
      final row = _rect(tester, find.bySemanticsLabel('上传图片'));
      expect(row.width, moreOrLessEquals(201, epsilon: 0.01));
      expect(row.height, moreOrLessEquals(30, epsilon: 0.01));
      expect(row.left, moreOrLessEquals(390.4, epsilon: 0.01));
      // 圖示 14、跟名稱之間 8、內距 9（390.4 + 9 + 14 + 8 = 421.4）。
      expect(_rect(tester, find.text('上传图片')).left, moreOrLessEquals(421.4, epsilon: 0.01));
      final label = _rect(tester, find.text('常用命令'));
      final last = _rect(tester, find.bySemanticsLabel('清空对话'));
      expect(last.top - label.bottom, moreOrLessEquals(3, epsilon: 0.01));
      // 選單的底邊在按鈕上面 10：最後一列下面還有 3.5 的內距、1 的框。
      expect(button.top - (last.bottom + 4.5), moreOrLessEquals(10, epsilon: 0.01));
    });

    testWidgets('頂欄的「⋯」：最窄 188、列寬 179，在按鈕下面 6、右緣對齊', (tester) async {
      await _desktop(tester);
      await tester.pumpWidget(_app(menu(up: false)));
      await tester.tap(find.text('开'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final row = _rect(tester, find.bySemanticsLabel('上传图片'));
      expect(row.width, moreOrLessEquals(179, epsilon: 0.01));
      expect(row.left, moreOrLessEquals(1048.5, epsilon: 0.01));
      expect(row.top, moreOrLessEquals(49.5, epsilon: 0.01));
    });

    testWidgets('「更多操作」的終端字號那一列：30 高，按鈕 26 見方，跟字號之間 4', (tester) async {
      await _desktop(tester);
      await tester.pumpWidget(
        _app(
          Material(
            child: Align(
              alignment: Alignment.topRight,
              child: MoreMenu(
                running: true,
                transcript: true,
                fontSize: 13,
                onFontSize: (_) {},
                onCopyTerminal: () {},
                onTerminate: () async {},
                onMissing: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.bySemanticsLabel('更多操作'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final minus = _rect(tester, find.bySemanticsLabel('缩小字号'));
      final plus = _rect(tester, find.bySemanticsLabel('放大字号'));
      expect(minus.width, moreOrLessEquals(26, epsilon: 0.01));
      expect(minus.height, moreOrLessEquals(26, epsilon: 0.01));
      expect(plus.left - minus.right, moreOrLessEquals(2 + 22 + 2, epsilon: 0.01));
      expect(_rect(tester, find.bySemanticsLabel('复制终端输出')).width, moreOrLessEquals(179, epsilon: 0.01));
    });
  });

  testWidgets('操作結果的提示（電腦）：最寬 420，離上緣 58', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => GestureDetector(
            onTap: () => showGitNotice(context, List.filled(80, '很长的提示').join()),
            child: const SizedBox.expand(child: ColoredBox(color: Color(0xffffffff))),
          ),
        ),
      ),
    );
    await tester.tapAt(const Offset(640, 400));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final pill = _rect(tester, find.ancestor(of: find.textContaining('很长的提示'), matching: find.byType(Container)).first);
    expect(pill.width, moreOrLessEquals(420, epsilon: 0.01));
    expect(pill.top, moreOrLessEquals(58, epsilon: 0.01));
    await tester.pump(const Duration(seconds: 7));
  });

  group('常用頁面（電腦）：字級跟著介面大小，不乘 cssPx', () {
    testWidgets('派出去的任务：列名照 12.5×縮放（電腦上 13.5，以前 12.5）', (tester) async {
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(pagesNow)), () async {
        await _desktop(tester);
        final workspace = PagesWorkspace(dockApi(), sessions: dockSessions());
        await tester.pumpWidget(
          _app(
            Material(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: SizedBox(
                  width: 760,
                  child: DispatchDock(
                    space: workspace.space,
                    origin: 's1',
                    onOpen: (_) {},
                    onChanges: (_) {},
                    onReview: (_) {},
                    onMerge: (_) {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        final sizes = {
          for (final text in tester.widgetList<Text>(find.byType(Text)))
            if (text.style?.fontSize != null) text.style!.fontSize!,
        };
        // 觸控的字級（12.0714 這類），電腦上放大 14/13 之後剛好是網頁端的；以前都乘了 13/14。
        expect(sizes, isNotEmpty);
        for (final size in sizes) {
          expect([10.6786, 11.1429, 11.6071, 12.0714, 12.5357, 13.0], contains(size));
        }
      });
    });

    testWidgets('定时任务：收件箱的字照觸控的數字，「已归档 1 个」30 高（手機也是）', (tester) async {
      await withClock(Clock.fixed(DateTime(2026, 11, 12, 10, 30)), () async {
        await _desktop(tester);
        final workspace = PagesWorkspace(autoApi(), sessions: runs());
        await tester.pumpWidget(
          _app(
            Opener(
              open: (context) => showAutomationsPage(
                context,
                space: workspace.space,
                onOpen: (_) {},
                onChanges: (_) {},
                onMerge: (_) {},
                timeZone: 'UTC',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final archived = find.text('已归档 1 个');
        expect(tester.widget<Text>(archived).style!.fontSize, 11.6071);
        expect(_rect(tester, find.bySemanticsLabel('已归档 1 个')).height, moreOrLessEquals(30, epsilon: 0.01));
      });
      await withClock(Clock.fixed(DateTime(2026, 11, 12, 10, 30)), () async {
        tester.view.physicalSize = const Size(402, 874);
        final workspace = PagesWorkspace(autoApi(), sessions: runs());
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(
          _app(
            Opener(
              open: (context) => showAutomationsPage(
                context,
                space: workspace.space,
                onOpen: (_) {},
                onChanges: (_) {},
                onMerge: (_) {},
                timeZone: 'UTC',
              ),
            ),
            touch: true,
          ),
        );
        await tester.pumpAndSettle();
        // 網頁端：`.auto-archived .text-button` 一律 30（窄畫面放大到 36 的那條規則沒有它），以前照 36 畫、字低 3。
        expect(_rect(tester, find.bySemanticsLabel('已归档 1 个')).height, moreOrLessEquals(30, epsilon: 0.01));
      });
    });
  });
}
