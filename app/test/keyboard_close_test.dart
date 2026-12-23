// 收起鍵盤時工具列與 Home 安全區要連續銜接，不能在最後一格再移動輸入框。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/keyboard_bar.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show phone;
import 'new_draft_test.dart' as draft;
import 'settings_test.dart' as settings;

Widget _app(Widget child, int size) => MaterialApp(
  builder: (context, child) => UiScale(
    touch: true,
    size: size,
    child: TapThemeScope(
      brightness: Brightness.light,
      child: KeyboardBar(enabled: true, child: child!),
    ),
  ),
  home: child,
);

Future<void> _height(WidgetTester tester, double height) async {
  tester.view.viewInsets = FakeViewPadding(bottom: height * tester.view.devicePixelRatio);
  await tester.pump(const Duration(milliseconds: 16));
}

void main() {
  testWidgets('工具列的可見高度與附加留白跟著鍵盤收至零', (tester) async {
    await phone(tester);
    var effective = 0.0;
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) {
            effective = MediaQuery.viewInsetsOf(context).bottom;
            // 鍵盤由 App 的輸入框叫出來（鍵盤升起時焦點不在 App 的輸入元件上，算是網頁框的，見 keyboard_bar_test.dart）。
            return const Material(
              child: Align(alignment: Alignment.topCenter, child: TextField(autofocus: true)),
            );
          },
        ),
        13,
      ),
    );
    await tester.pump();
    for (final height in [300.0, 120.0, 36.0, 20.0, 10.0, 1.0, 0.0]) {
      await _height(tester, height);
      final extra = height.clamp(0.0, keyboardBarHeight);
      expect(effective, height + extra);
      if (height == 0) {
        expect(find.bySemanticsLabel('收起键盘'), findsNothing);
      } else {
        final bar = find.ancestor(of: find.bySemanticsLabel('收起键盘'), matching: find.byType(Positioned)).first;
        expect(tester.getSize(bar).height, extra);
      }
    }
  });

  for (final size in [12, 13]) {
    for (final session in [false, true]) {
      testWidgets('${session ? '會話' : '首頁'}字號 $size：勾選收起鍵盤後，最後一格不再跳動', (tester) async {
        await phone(tester);
        tester.view.padding = const FakeViewPadding(top: 59 * 3, bottom: 34 * 3);
        tester.view.viewPadding = const FakeViewPadding(top: 59 * 3, bottom: 34 * 3);
        final text = TextEditingController();
        final home = draft.FakeWorkspace();
        final workspace = settings.FakeWorkspace(Servers(MemoryStore()));
        final child = session
            ? SessionScreen(
                session: Session.fromJson({
                  'id': 's1',
                  'projectId': 'p1',
                  'agent': 'claude',
                  'createdAt': 1,
                  'status': 'running',
                  'cli': {'state': 'idle', 'since': 1},
                }),
                space: workspace.space,
                now: 1,
                waiting: 0,
                visible: false,
                onMenu: () {},
                onMissing: (_) {},
              )
            : draft.draft(home, text, plugins: const []);
        await tester.pumpWidget(_app(child, size));
        await tester.pump(const Duration(milliseconds: 500));
        final field = find.byType(EditableText).last;
        final focus = tester.widget<EditableText>(field).focusNode;
        focus.requestFocus();
        await _height(tester, 300);
        final opened = tester.getRect(field).bottom;
        await tester.tap(find.bySemanticsLabel('收起键盘'));
        await tester.pump();
        expect(focus.hasFocus, isFalse);
        expect(tester.getRect(field).bottom, closeTo(opened, 0.01));
        double? previous;
        for (final height in [120.0, 60.0, 36.0, 20.0, 10.0, 1.0, 0.0]) {
          await _height(tester, height);
          final bottom = tester.getRect(field).bottom;
          if (previous != null) expect(bottom, greaterThanOrEqualTo(previous - 0.01));
          if (height == 0) expect(bottom, closeTo(previous!, 0.01));
          previous = bottom;
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 11));
        text.dispose();
        home.space.dispose();
        home.dispose();
        home.servers.dispose();
        workspace.space.dispose();
        workspace.remote.dispose();
        workspace.dispose();
        workspace.servers.dispose();
      });
    }
  }
}
