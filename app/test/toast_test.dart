// 提醒小卡（lib/ui/toast.dart）的位置與大小，照網頁端 styles.css 的 `.toasts`、`.toast`：手機版在頂部列下面、左右各留 8
// （`@media (max-width: 767px)`：top 56 + 安全區）；電腦版在右上角（top 58、right 16、width min(380px, 100% − 32px)），
// 右側欄並排時再讓出它的寬（`.main > .toasts` 的 --insp-col）。
// 內距 8 6 8 12、框 1、圓角 12、圖示 16 與字隔 10 都是寫死的 CSS 像素，滑鼠操作時乘 desktopPx。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/toast.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'press_test.dart' show fillOf, glyphOf, pressOn;

const _home = ValueKey('toast-home');

/// [side] 是會話畫面右邊並排的右側欄（[ToastAvoid] 包著）。
Widget _app({required bool touch, Widget? side}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: touch,
    child: TapThemeScope(brightness: Brightness.light, child: child!),
  ),
  home: Row(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Expanded(child: SizedBox.expand(key: _home)),
      ?side,
    ],
  ),
);

/// 提醒那一張卡（字最近的那一個有框的 Container）。
Rect _card(WidgetTester tester, String title) => tester.getRect(
  find
      .ancestor(
        of: find.text(title),
        matching: find.byWidgetPredicate((widget) => widget is Container && widget.decoration is BoxDecoration),
      )
      .first,
);

Future<void> _show(WidgetTester tester, String title, {String? note}) async {
  showToast(tester.element(find.byKey(_home)), title, note: note);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

/// 等它自己收起（4 秒後淡出），不留計時器。
Future<void> _settle(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('電腦：右上角，上緣 58、右邊 16、380 寬；內距 12、圖示 16 與字隔 10', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(touch: false));
    await _show(tester, '已复制终端输出', note: '共 12 行');
    final card = _card(tester, '已复制终端输出');
    expect(card.top, moreOrLessEquals(58, epsilon: 0.05));
    expect(card.right, moreOrLessEquals(1280 - 16, epsilon: 0.05));
    expect(card.width, moreOrLessEquals(380, epsilon: 0.05));
    final icon = tester.getRect(find.byType(TapIconView));
    expect(icon.width, moreOrLessEquals(16, epsilon: 0.01));
    expect(icon.left - card.left, moreOrLessEquals(13, epsilon: 0.05));
    expect(tester.getRect(find.text('已复制终端输出')).left - icon.right, moreOrLessEquals(10, epsilon: 0.05));
    await _settle(tester);
    expect(find.text('已复制终端输出'), findsNothing);
  });

  testWidgets('電腦：右側欄並排時讓出它的寬（`.main > .toasts` 的 --insp-col），跟著拖寬；換到別的會話、收起時不再讓', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Widget docked(double width, {bool active = true}) => ToastAvoid(
      active: active,
      child: SizedBox(width: width),
    );
    double right() => _card(tester, '已复制终端输出').right;
    // 右側欄在畫面上的左緣（電腦版整頁照介面大小縮放，320 寬的右側欄在畫面上不是 320）；提醒的 16、380 是 CSS 像素。
    double edge() => tester.getRect(find.byType(ToastAvoid)).left;
    await tester.pumpWidget(_app(touch: false, side: docked(320)));
    await _show(tester, '已复制终端输出');
    expect(right(), moreOrLessEquals(edge() - 16, epsilon: 0.05));
    expect(_card(tester, '已复制终端输出').width, moreOrLessEquals(380, epsilon: 0.05));
    // 拖寬到 400：排版時量到，下一格跟著。
    await tester.pumpWidget(_app(touch: false, side: docked(400)));
    await tester.pump();
    expect(right(), moreOrLessEquals(edge() - 16, epsilon: 0.05));
    // 換到別的會話（這一個看不到了）：不再讓。
    await tester.pumpWidget(_app(touch: false, side: docked(400, active: false)));
    await tester.pump();
    expect(right(), moreOrLessEquals(1280 - 16, epsilon: 0.05));
    await tester.pumpWidget(_app(touch: false, side: docked(320)));
    await tester.pump();
    expect(right(), moreOrLessEquals(edge() - 16, epsilon: 0.05));
    // 收起（拿掉右側欄）：不再讓。
    await tester.pumpWidget(_app(touch: false));
    await tester.pump();
    expect(right(), moreOrLessEquals(1280 - 16, epsilon: 0.05));
    await _settle(tester);
  });

  testWidgets('手機沒有並排：照舊左右各留 8', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(touch: true, side: const ToastAvoid(active: true, child: SizedBox(width: 100))));
    await _show(tester, '终端还没有输出');
    expect(_card(tester, '终端还没有输出').right, moreOrLessEquals(402 - 8, epsilon: 0.05));
    await _settle(tester);
  });

  testWidgets('電腦的窄視窗（寬不到 768）照手機版：頂部列下面、左右各留 8', (tester) async {
    tester.view.physicalSize = const Size(700, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(touch: false));
    await _show(tester, '终端还没有输出');
    final card = _card(tester, '终端还没有输出');
    expect(card.top, moreOrLessEquals(56, epsilon: 0.05));
    expect(card.left, moreOrLessEquals(8, epsilon: 0.05));
    expect(card.right, moreOrLessEquals(700 - 8, epsilon: 0.05));
    await _settle(tester);
  });

  // worktree 合併完的提示（WorktreeSheets.tsx）：字、「删除 worktree…」（`.text-button`）、「×」（`.icon-button.is-small`，
  // 关闭提示），各項之間是 `.toast` 的 gap 10。按鈕高照 --hit：觸控 34×縮放（網頁端量到 31.6），滑鼠 32；「×」26 見方、
  // 圖示 15，離卡片右緣 6 加框 1。
  for (final touch in [true, false]) {
    testWidgets('worktree 的提示：右邊「删除 worktree…」與「×」，按鈕高照 --hit（${touch ? '觸控' : '滑鼠'}）', (tester) async {
      tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_app(touch: touch));
      var ran = 0;
      showToast(
        tester.element(find.byKey(_home)),
        '已合并到 main',
        success: true,
        action: (label: '删除 worktree…', run: () => ran++),
        close: '关闭提示',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final card = _card(tester, '已合并到 main');
      final action = tester.getRect(find.bySemanticsLabel('删除 worktree…'));
      final close = tester.getRect(find.bySemanticsLabel('关闭提示'));
      expect(action.height, moreOrLessEquals(touch ? 31.57 : 32, epsilon: 0.01));
      expect(close.width, moreOrLessEquals(26, epsilon: 0.01));
      expect(close.height, moreOrLessEquals(26, epsilon: 0.01));
      expect(close.left - action.right, moreOrLessEquals(10, epsilon: 0.05));
      expect(card.right - close.right, moreOrLessEquals(7, epsilon: 0.05));
      expect(action.left - tester.getRect(find.text('已合并到 main')).right, greaterThanOrEqualTo(10 - 0.05));
      // 點「×」：直接收起，不做那個動作。
      await tester.tap(find.bySemanticsLabel('关闭提示'));
      await tester.pump();
      expect(find.text('已合并到 main'), findsNothing);
      expect(ran, 0);
      await tester.pumpAndSettle();
    });

    // 網頁端：提醒裡的文字按鈕按住時品牌色薄染（`.text-button:active`），「×」按住時 --muted 的底、--fg 的叉
    // （`.icon-button:active`），觸控也有；以前觸控按著都不變色。
    testWidgets('worktree 的提示：按著「删除 worktree…」品牌色薄染、按著「×」淡灰底與深色的叉（${touch ? '觸控' : '滑鼠'}）', (tester) async {
      const c = TapColors.light;
      tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_app(touch: touch));
      var ran = 0;
      showToast(
        tester.element(find.byKey(_home)),
        '已合并到 main',
        success: true,
        action: (label: '删除 worktree…', run: () => ran++),
        close: '关闭提示',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final action = find.bySemanticsLabel('删除 worktree…');
      final close = find.bySemanticsLabel('关闭提示');
      expect(fillOf(tester, action), isNull);
      var gesture = await pressOn(tester, action, touch: touch);
      expect(fillOf(tester, action), c.brandSoft);
      await gesture.cancel();
      if (!touch) await gesture.removePointer();
      await tester.pump();
      expect(fillOf(tester, action), isNull);
      expect(fillOf(tester, close), isNull);
      expect(glyphOf(tester, close), c.mutedFg);
      gesture = await pressOn(tester, close, touch: touch);
      expect(fillOf(tester, close), c.muted);
      expect(glyphOf(tester, close), c.fg);
      await gesture.cancel();
      if (!touch) await gesture.removePointer();
      await tester.pump();
      expect(fillOf(tester, close), isNull);
      expect(glyphOf(tester, close), c.mutedFg);
      expect(ran, 0);
      await _settle(tester);
    });
  }

  testWidgets('手機：照原數（頂部列下面、左右各留 8，圖示 16）', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(touch: true));
    await _show(tester, '终端还没有输出');
    final card = _card(tester, '终端还没有输出');
    expect(card.top, moreOrLessEquals(56, epsilon: 0.05));
    expect(card.left, moreOrLessEquals(8, epsilon: 0.05));
    expect(card.right, moreOrLessEquals(402 - 8, epsilon: 0.05));
    final icon = tester.getRect(find.byType(TapIconView));
    expect(icon.width, moreOrLessEquals(16, epsilon: 0.01));
    expect(icon.left - card.left, moreOrLessEquals(13, epsilon: 0.05));
    await _settle(tester);
  });
}
