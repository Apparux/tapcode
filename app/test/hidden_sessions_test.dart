// 「已隐藏的会话」（lib/pages/hidden_sessions.dart）：淺色、深色的截圖跟網頁端量的 hidden 情境比（app/tool/spec/pages.mjs：
// 三個隱藏的會話，一個終端、兩個 Claude Code；PICK=1 勾第一列），取消隱藏、刪除照假的後端收到的請求比。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/hidden_sessions.dart';
import 'package:tap_code/pages/selection_bar.dart' show apartLineKey;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/css_lines.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'field_semantics.dart';
import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'pages_fakes.dart';

PagesWorkspace hiddenWorkspace(PagesApi api) => PagesWorkspace(
  api,
  sessions: [
    pagesSession('s1'),
    pagesSession('h1', {
      'agent': 'shell',
      'topic': null,
      'title': 'web-app · shell',
      'terminalTitle': 'root@VM-08ad1a43-912f-465e-83c4-779fdf43a446: /var/tmp/tap-preview/flutter-pages/p',
      'hiddenAt': pagesNow - 1000,
      'status': 'exited',
    }),
    pagesSession('h2', {'name': '升级 React 19', 'hiddenAt': pagesNow - 2000, 'status': 'exited'}),
    pagesSession('h3', {'name': '修复登录页的样式', 'hiddenAt': pagesNow - 3000, 'status': 'exited'}),
  ],
);

PagesApi hiddenApi() => PagesApi({
  'POST /sessions/batch': (uri, body) => {'done': (body! as Map)['ids'], 'failed': []},
});

Future<PagesWorkspace> openHidden(WidgetTester tester, PagesApi api, {Brightness brightness = Brightness.light}) async {
  final workspace = hiddenWorkspace(api);
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(Opener(open: (context) => showHiddenSessions(context, workspace: workspace)), brightness),
  );
  await tester.pumpAndSettle();
  return workspace;
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('清單（${brightness.name}）', (tester) async {
      await openHidden(tester, hiddenApi(), brightness: brightness);
      expect(find.text('升级 React 19'), findsOneWidget);
      expect(find.text('web-app · Claude Code'), findsNWidgets(2));
      expect(find.text('选择会话'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/hidden_${brightness.name}.png'));
    });
  }

  testWidgets('搜尋欄逐字輸入時，輸入欄在讀屏樹裡的位置不變', (tester) async {
    final handle = tester.ensureSemantics();
    try {
      await openHidden(tester, hiddenApi());
      await expectFieldStaysPut(tester, find.byType(EditableText), ['R', 'React', '']);
    } finally {
      handle.dispose();
    }
  });

  testWidgets('一列 47.3 高、隔 2，上方含搜索栏', (tester) async {
    await openHidden(tester, hiddenApi());
    final first = tester.getRect(named('root@VM'));
    final second = tester.getRect(named('升级 React 19'));
    final note = find.ancestor(of: find.textContaining('不在会话栏'), matching: find.byType(CssLines));
    expect(tester.getRect(note).height, moreOrLessEquals(35.66, epsilon: 0.1));
    // 搜尋欄（34 + 10 = 44）位於說明與清單之間，清單自 153.6 起。
    expect(first.top, moreOrLessEquals(153.6, epsilon: 0.5));
    expect(first.height, moreOrLessEquals(47.26, epsilon: 0.2));
    expect(second.top - first.top, moreOrLessEquals(49.26, epsilon: 0.2));
    // 搜尋過濾生效。
    await tester.enterText(find.byType(EditableText), 'React');
    await tester.pump();
    expect(find.text('升级 React 19'), findsOneWidget);
    expect(find.text('修复登录页的样式'), findsNothing);
  });

  for (final brightness in lightOnly) {
    testWidgets('電腦版（1280×860，${brightness.name}）', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final workspace = hiddenWorkspace(hiddenApi());
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans, brightness: brightness),
          builder: (context, child) => UiScale(
            touch: false,
            child: TapThemeScope(brightness: brightness, child: child!),
          ),
          home: Opener(open: (context) => showHiddenSessions(context, workspace: workspace)),
        ),
      );
      await tester.pumpAndSettle();
      // 列的最小高度跟著字級（`calc(48 * var(--u))`，不乘 cssPx），內容比它高：一列 6 + 名稱 18.9 + 1 + 說明 18 + 6。
      final first = tester.getRect(named('root@VM'));
      expect(first.height, moreOrLessEquals(12 + (17.55 + 16.7143) * 14 / 13 + 1, epsilon: 0.3));
      // 對話框照內容的高置中（網頁端兩列時是 [400,269.4 480×321.2]），不撐到視窗高。
      final close = tester.getRect(find.bySemanticsLabel('关闭').last);
      expect(close.top, greaterThan(100));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/hidden_desktop_${brightness.name}.png'));
    });
  }

  // 「删除」前面那條細線是它的 `::before`（照內框往左 7、上下各縮 7）：網頁端 hidden 情境量的，電腦兩顆 [421,543.6 213×32]、
  // [646,543.6 213×32]，線在 x=640、y 551.6–567.6；手機 [20,262.7 175×37.1]、[207,…]，線在 x=201、y 270.7–291.8。都沒選時
  // 線跟著停用的按鈕淡到 0.45。
  for (final desktop in [false, true]) {
    testWidgets('動作之間的細線離前一顆 6、離「删除」5，上下各離 8，停用時淡到 0.45（${desktop ? '電腦' : '手機'}）', (tester) async {
      final workspace = hiddenWorkspace(hiddenApi());
      if (desktop) {
        tester.view.physicalSize = const Size(1280, 860);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
      } else {
        await phone1x(tester);
      }
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: !desktop,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: Opener(open: (context) => showHiddenSessions(context, workspace: workspace)),
        ),
      );
      await tester.pumpAndSettle();
      final unhide = tester.getRect(named('取消隐藏'));
      final delete = tester.getRect(named('删除'));
      final line = tester.getRect(find.descendant(of: find.byKey(apartLineKey), matching: find.byType(ColoredBox)));
      expect(line.width, moreOrLessEquals(1, epsilon: 0.01));
      expect(line.left - unhide.right, moreOrLessEquals(6, epsilon: 0.05));
      expect(delete.left - line.right, moreOrLessEquals(5, epsilon: 0.05));
      expect(line.top - delete.top, moreOrLessEquals(8, epsilon: 0.05));
      expect(delete.bottom - line.bottom, moreOrLessEquals(8, epsilon: 0.05));
      expect(delete.height, moreOrLessEquals(desktop ? 32 : 37.14, epsilon: 0.05));
      expect(tester.widget<Opacity>(find.byKey(apartLineKey)).opacity, 0.45);
      // 勾了一列：兩顆都按得下，線也不淡。
      await tester.tap(named('root@VM'));
      await tester.pumpAndSettle();
      expect(tester.widget<Opacity>(find.byKey(apartLineKey)).opacity, 1);
    });
  }

  testWidgets('勾一列、取消隐藏：送到那台，做完的離開清單', (tester) async {
    final api = hiddenApi();
    final workspace = await openHidden(tester, api);
    await tester.tap(named('root@VM'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 个'), findsOneWidget);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/hidden_pick_light.png'));
    await tester.tap(named('取消隐藏'));
    await tester.pumpAndSettle();
    expect(api.sent('POST', '/sessions/batch').single.$3, {
      'action': 'unhide',
      'ids': ['h1'],
    });
    expect(workspace.session('h1')?.hiddenAt, isNull);
    expect(find.textContaining('root@VM'), findsNothing);
    expect(find.text('选择会话'), findsOneWidget);
  });

  testWidgets('全选再刪除：先確認，連同舊紀錄一起刪', (tester) async {
    final api = hiddenApi();
    await openHidden(tester, api);
    await tester.tap(named('全选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 3 个'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('删除'));
    await tester.pump();
    expect(find.textContaining('删除 3 个会话？'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.bySemanticsLabel('删除'));
    await tester.pumpAndSettle();
    expect((api.sent('POST', '/sessions/batch').single.$3! as Map)['action'], 'delete');
    expect(find.text('没有隐藏的会话。'), findsOneWidget);
  });

  testWidgets('点击查看回放关闭面板并回调目标会话', (tester) async {
    final workspace = hiddenWorkspace(hiddenApi());
    final previewed = <String>[];
    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        Opener(
          open: (context) =>
              showHiddenSessions(context, workspace: workspace, onPreview: (session) => previewed.add(session.id)),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('查看「升级 React 19」的回放'));
    await tester.pumpAndSettle();
    expect(previewed, ['h2']);
    expect(find.byType(HiddenSessions), findsNothing);
  });
}
