// 「搜索会话与操作」（lib/pages/palette.dart）：截圖跟網頁端量的 palette 情境比（app/tool/spec/pages.mjs：手機，正在看一個
// Claude Code 會話，另有一個終端；有三個隱藏的會話），打字篩選、上下鍵與回車、「在所有对话里搜索」照呼叫的動作比。
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/session_order.dart';
import 'package:tap_code/pages/palette.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';

/// 打開搜尋：記下點了哪一項。
Future<List<String>> openPalette(WidgetTester tester, {Brightness brightness = Brightness.light}) async {
  final ran = <String>[];
  final workspace = PagesWorkspace(
    PagesApi({}),
    sessions: [
      pagesSession('s1'),
      pagesSession('t1', {
        'agent': 'shell',
        'topic': null,
        'terminalTitle': 'root@VM-08ad1a43-912f-465e-83c4-779fdf43a446: /var/tmp/tap-preview/flutter-pages/p',
        'cli': null,
      }),
      for (final id in ['h1', 'h2', 'h3']) pagesSession(id, {'hiddenAt': pagesNow - 1000, 'status': 'exited'}),
    ],
  );
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Opener(
        open: (context) => showPalette(
          context,
          items: paletteItems(
            workspace: workspace,
            activeId: 's1',
            recent: const ['s1'],
            now: pagesNow,
            onNew: () => ran.add('new'),
            onSelect: (id) => ran.add('select $id'),
            onSearch: () => ran.add('search'),
            onUsage: () => ran.add('usage'),
            onAnnotate: () => ran.add('annotate'),
            onMachine: () => ran.add('machine'),
            onHistory: () => ran.add('history'),
            onCopy: () => ran.add('copy'),
            onHidden: () => ran.add('hidden'),
            onSettings: () => ran.add('settings'),
          ),
          onSearchAll: (query) => ran.add('search-all $query'),
        ),
      ),
      brightness,
    ),
  );
  await tester.pumpAndSettle();
  await tester.pump(const Duration(milliseconds: 1000));
  return ran;
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('清單（${brightness.name}）', (tester) async {
      await openPalette(tester, brightness: brightness);
      // X2(1)：空查詢頂部直接上浮最近會話，下方緊接精簡高頻操作，已隐藏的会话改為隨打隨出。
      expect(find.text('新会话'), findsOneWidget);
      expect(find.text('当前 · Claude Code · web-app'), findsOneWidget);
      expect(find.text('已隐藏的会话'), findsNothing);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/palette_${brightness.name}.png'));
      await tester.enterText(find.byType(EditableText), '隐藏');
      await tester.pumpAndSettle();
      expect(find.text('已隐藏的会话'), findsOneWidget);
      expect(find.text('3 个'), findsOneWidget);
    });
  }

  testWidgets('打字篩選，最後一列在所有對話裡搜尋；上下鍵、回車', (tester) async {
    final ran = await openPalette(tester);
    await tester.enterText(find.byType(EditableText), '测试');
    await tester.pumpAndSettle();
    expect(find.text('在所有对话里搜索「测试」'), findsOneWidget);
    expect(find.text('新会话'), findsNothing);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/palette_query_light.png'));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    expect(ran, ['search-all 测试']);
  });

  testWidgets('只在搜尋時出現的「下一个等你」；點會話就切過去', (tester) async {
    final ran = await openPalette(tester);
    expect(find.text('下一个等你或有新回复的会话'), findsNothing);
    await tester.tap(find.text('跑一下测试，看看哪里有问题'));
    await tester.pumpAndSettle();
    expect(ran, ['select s1']);
    expect(find.text('新会话'), findsNothing);
  });

  testWidgets('電腦版（1280×860）：寬 600、在畫面高的 12%，右邊標快捷鍵、底部一行快捷鍵提示（網頁端的 palette 情境）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final workspace = PagesWorkspace(
      PagesApi({}),
      sessions: [
        pagesSession('s1', {'pinnedAt': pagesNow}),
        pagesSession('s2', {'topic': '整理登录页的样式'}),
      ],
    );
    final order = navOrder(
      NavState(sessions: workspace.sessions, projects: workspace.projects, activeId: 's2', collapsed: const []),
    );
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: Opener(
          open: (context) => showPalette(
            context,
            items: paletteItems(
              workspace: workspace,
              activeId: 's2',
              recent: const ['s2'],
              now: pagesNow,
              onNew: () {},
              onSelect: (_) {},
              onSearch: () {},
              onUsage: () {},
              onAnnotate: () {},
              onMachine: () {},
              onHistory: () {},
              onCopy: () {},
              onSettings: () {},
              order: order,
              desktop: true,
              sidebar: true,
              onSidebar: () {},
            ),
            hints: paletteHints(mac: false, pinned: order.pinned.isNotEmpty),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 1000));
    // 照網頁端量的（CSS 像素）：面板在畫面高的 12%（103.2）、寬 600 置中；搜尋列 50 高，右邊的 Esc；
    // X2(1) 起頂部先列最近會話，下方分隔線後接高頻操作「新会话」（寬 586、高 42）。
    final esc = tester.getRect(find.bySemanticsLabel('关闭'));
    expect(esc.right, moreOrLessEquals(925, epsilon: 1));
    expect(esc.top, moreOrLessEquals(119.2, epsilon: 1));
    expect(esc.height, moreOrLessEquals(19, epsilon: 0.5));
    expect(
      tester.getRect(find.bySemanticsLabel('新会话')),
      rectMoreOrLessEquals(const Rect.fromLTWH(347, 274.7, 586, 42), epsilon: 1),
    );
    expect(find.text('Ctrl+Shift+F'), findsOneWidget);
    expect(find.text('Alt+N'), findsOneWidget);
    expect(find.text('Ctrl+1'), findsOneWidget);
    expect(find.text('Alt+↑↓'), findsOneWidget);
    expect(find.text('Ctrl+1–9'), findsOneWidget);
    // 搜尋時才列的「上一个会话」與「收起侧栏」（Ctrl+B）。
    expect(find.text('上一个会话'), findsNothing);
    expect(find.text('Ctrl+B'), findsNothing);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/palette_desktop_light.png'));
    await tester.enterText(find.byType(EditableText), '侧栏');
    await tester.pumpAndSettle();
    expect(find.text('收起侧栏'), findsOneWidget);
    expect(find.text('Ctrl+B'), findsOneWidget);
  });
}
