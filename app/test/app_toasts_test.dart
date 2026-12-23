// 提醒的「×」與做完了的回報：
// - 做完了的回報（「已切换：…」「已选择：…」「已开启快速模式」）照網頁端寫在輸入卡上方的提示（web/src/useSession.ts 的 flash：
//   `.dock-note.is-notice`，右邊「×」「关闭提示」），4 秒後自己收起（FLASH_MS）；以前是畫面上方的提醒小卡。
// - 網頁端沒有對應的提醒（「「…」尚未在应用中提供」、搜尋結果開不成、會話欄滑出的動作失敗、「复制终端输出」的兩則）右邊有
//   「×」（`close: '关闭提示'`，跟 worktree 的提示一樣），點了直接收起。
// - 會話欄的「插件」打開設定的「插件」（網頁端 Sidebar.tsx 的 plugins.manage()），不再提示尚未提供。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/settings/settings.dart' show SettingsScope;
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/toast.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show phone;
import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';
import 'reconnect_test.dart' show FakeApi;
import 'session_waiting_test.dart' show screen;

const _home = ValueKey('toasts-home');

/// 執行中、CLI 閒著的會話（輸入卡上方沒有別的提示）。
Session _idle() => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '跑一下测试',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 5},
});

Widget _app({required bool touch}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: touch,
    child: TapThemeScope(brightness: Brightness.light, child: child!),
  ),
  home: const SizedBox.expand(key: _home),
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

void main() {
  testWidgets('做完了的回報寫在輸入卡上方（不是提醒小卡），右邊「×」；4 秒後收起，換成新的回報重新算；按「×」馬上收起', (tester) async {
    await phone(tester);
    await tester.pumpWidget(screen(_idle(), FakeApi()));
    await tester.pump();
    final state = tester.state(find.byType(SessionScreen)) as dynamic;
    state.flash('已切换：Opus 5.5');
    await tester.pump();
    final note = find.ancestor(of: find.text('已切换：Opus 5.5'), matching: find.byType(DockNote));
    expect(note, findsOneWidget);
    expect(find.descendant(of: note, matching: find.bySemanticsLabel('关闭提示')), findsOneWidget);
    // 只有輸入卡上方這一則（以前畫面上方另外浮出一張提醒小卡）。
    expect(find.text('已切换：Opus 5.5'), findsOneWidget);
    await tester.pump(flashDuration - const Duration(milliseconds: 100));
    expect(find.text('已切换：Opus 5.5'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已切换：Opus 5.5'), findsNothing);
    expect(find.byType(DockNote), findsNothing);

    // 兩秒後換成新的回報：照新的那一則重新算 4 秒，舊的計時不收掉它。
    state.flash('已开启快速模式');
    await tester.pump(const Duration(seconds: 2));
    state.flash('已选择：Yes, switch to Sonnet 5.5');
    await tester.pump(const Duration(milliseconds: 2500));
    expect(find.text('已开启快速模式'), findsNothing);
    expect(find.text('已选择：Yes, switch to Sonnet 5.5'), findsOneWidget);

    // 「×」：馬上收起。
    await tester.tap(find.descendant(of: find.byType(DockNote), matching: find.bySemanticsLabel('关闭提示')));
    await tester.pump();
    expect(find.byType(DockNote), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });

  for (final touch in [true, false]) {
    testWidgets('App 自己的提醒（${touch ? '觸控' : '滑鼠'}）：右邊「×」離右緣 6、上下置中，點了馬上收起', (tester) async {
      tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_app(touch: touch));
      showToast(tester.element(find.byKey(_home)), '「开发服务器预览」尚未在应用中提供', note: '当前版本尚未支持此操作。', close: '关闭提示');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final card = _card(tester, '「开发服务器预览」尚未在应用中提供');
      final close = tester.getRect(find.bySemanticsLabel('关闭提示'));
      // `.icon-button.is-small` 26 見方，在內距 6 的右緣、上下置中（CSS 像素，畫面上的）。
      expect(close.width, moreOrLessEquals(26, epsilon: 0.01));
      expect(card.right - close.right, moreOrLessEquals(1 + 6, epsilon: 0.01));
      expect(close.center.dy, moreOrLessEquals(card.center.dy, epsilon: 0.01));
      // 字不疊到「×」上：說明那一行的右緣在「×」左邊 10 以外。
      expect(tester.getRect(find.text('当前版本尚未支持此操作。')).right, lessThanOrEqualTo(close.left - 10 + 0.01));
      expect(find.descendant(of: find.bySemanticsLabel('关闭提示'), matching: find.byType(TapIconView)), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('关闭提示'), kind: touch ? PointerDeviceKind.touch : PointerDeviceKind.mouse);
      await tester.pump();
      expect(find.text('「开发服务器预览」尚未在应用中提供'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
    });
  }

  testWidgets('會話欄的「插件」打開設定的「插件」，不再提示尚未提供', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final workspace = PagesWorkspace(PagesApi({}));
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: WorkspacePage(workspace: workspace, prefs: Prefs.memory()),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(SettingsScope), findsNothing);
    await tester.tap(find.bySemanticsLabel('插件').first, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('尚未在应用中提供'), findsNothing);
    expect(find.byType(SettingsScope), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });
}
