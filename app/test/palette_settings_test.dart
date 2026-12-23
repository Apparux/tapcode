// 「搜索会话与操作」裡設定的各個分類（lib/pages/palette.dart 的 paletteItems；對應 web/src/Settings.tsx 的
// settingsPaletteItems）：只在搜尋時出現，打「字体」找到「外观」（第二行「设置 · 主题、字号、字体与对话宽度」），點了打開
// 設定的那一類；在作用的插件的設定頁也搜得到（打「繁体」找到「插件」，第二行「设置 · 插件市场与语言转换」）。跟網頁端量的
// palette 情境比（app/tool/spec/pages.mjs 的 QUERY=字体、QUERY=繁体）。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/settings_nav.dart';
import 'package:tap_code/pages/palette.dart';
import 'package:tap_code/plugins/lang_convert/settings_page.dart' show langConvertPageMeta;

import 'pages_fakes.dart';

Future<List<String>> _open(WidgetTester tester, {List<PluginPageMeta> pages = const []}) async {
  final ran = <String>[];
  final workspace = PagesWorkspace(PagesApi({}), sessions: [pagesSession('s1')]);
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
            onNew: () {},
            onSelect: (_) {},
            onSearch: () {},
            onSettings: () => ran.add('settings'),
            onSection: (section) => ran.add(section.name),
            pluginPages: pages,
          ),
          onSearchAll: (_) {},
        ),
      ),
      Brightness.light,
    ),
  );
  await tester.pumpAndSettle();
  return ran;
}

void main() {
  testWidgets('設定的各個分類只在搜尋時出現；打「字体」找到外观，點了打開那一類', (tester) async {
    final ran = await _open(tester);
    expect(find.text('设置'), findsOneWidget);
    expect(find.text('外观'), findsNothing);
    await tester.enterText(find.byType(EditableText), '字体');
    await tester.pumpAndSettle();
    expect(find.text('外观'), findsOneWidget);
    expect(find.text('设置 · 主题、深浅、终端配色、字号、字体、字重与对话宽度'), findsOneWidget);
    // palette-rest7-font-phone-light.txt：只有「外观」與「在所有对话里搜索「字体」」兩列。
    expect(find.text('在所有对话里搜索「字体」'), findsOneWidget);
    expect(find.text('插件'), findsNothing);
    await tester.tap(find.text('外观'));
    await tester.pumpAndSettle();
    expect(ran, ['appearance']);
  });

  testWidgets('在作用的插件的設定頁也搜得到：打「繁体」找到插件', (tester) async {
    final ran = await _open(tester, pages: const [langConvertPageMeta]);
    await tester.enterText(find.byType(EditableText), '繁体');
    await tester.pumpAndSettle();
    expect(find.text('插件'), findsOneWidget);
    expect(find.text('设置 · 插件市场与语言转换'), findsOneWidget);
    await tester.tap(find.text('插件'));
    await tester.pumpAndSettle();
    expect(ran, ['plugins']);
  });

  testWidgets('沒有在作用的插件設定頁：打「繁体」找不到插件', (tester) async {
    await _open(tester);
    await tester.enterText(find.byType(EditableText), '繁体');
    await tester.pumpAndSettle();
    expect(find.text('插件'), findsNothing);
  });

  testWidgets('每一類一項，照設定第一層的順序，只在搜尋時出現', (tester) async {
    final items = paletteItems(
      workspace: PagesWorkspace(PagesApi({}), sessions: const []),
      activeId: null,
      recent: const [],
      now: pagesNow,
      onNew: () {},
      onSelect: (_) {},
      onSearch: () {},
      onSection: (_) {},
    );
    final sections = [
      for (final item in items)
        if (item.id.startsWith('settings-')) item,
    ];
    // 「连接方式」與「共享文件夹」只在執行內核宣告對應能力時列出（這裡的假後端沒有）。
    expect(
      [for (final item in sections) item.id],
      [
        for (final id in sectionOrder)
          if (id != SectionId.connection && id != SectionId.sharedFolders) 'settings-${id.name}',
      ],
    );
    expect(sections.every((item) => item.searchOnly), isTrue);
    expect(sections.first.label, '外观');
    expect(sections.first.keywords!.startsWith('settings '), isTrue);
  });

  testWidgets('在命令面板打「价格」可搜到用量统计的「模型价格」并触发跳转', (tester) async {
    final ran = <String>[];
    final workspace = PagesWorkspace(
      PagesApi({}),
      sessions: [pagesSession('s1')],
      capabilities: const {'prices': true},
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
              onNew: () {},
              onSelect: (_) {},
              onSearch: () {},
              onUsage: () => ran.add('usage'),
              onUsagePrices: () => ran.add('usage-prices'),
              onSection: (section) => ran.add(section.name),
            ),
            onSearchAll: (_) {},
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('模型价格'), findsNothing);
    await tester.enterText(find.byType(EditableText), '价格');
    await tester.pumpAndSettle();
    expect(find.text('模型价格'), findsOneWidget);
    expect(find.text('用量统计 · API 标价同步与内置价格表'), findsOneWidget);
    await tester.tap(find.text('模型价格'));
    await tester.pumpAndSettle();
    expect(ran, ['usage-prices']);
  });

  test('舊後端 capabilities.prices 為 false 時，命令面板隱藏「模型价格」', () {
    final workspace = PagesWorkspace(
      PagesApi({}),
      sessions: [pagesSession('s1')],
      capabilities: const {'usage': true, 'prices': false},
    );
    final items = paletteItems(
      workspace: workspace,
      activeId: 's1',
      recent: const ['s1'],
      now: pagesNow,
      onNew: () {},
      onSelect: (_) {},
      onSearch: () {},
      onUsage: () {},
      onUsagePrices: () {},
      onSection: (_) {},
    );
    expect(items.any((item) => item.id == 'usage'), isTrue);
    expect(items.any((item) => item.id == 'usage-prices'), isFalse);
  });

  test('A1：命令面板整合为「局域网访问」「服务器与连接」「设备与访问令牌」，网页版过滤直连服务器词条', () {
    final workspace = PagesWorkspace(PagesApi({}), sessions: const []);
    final nativeItems = paletteItems(
      workspace: workspace,
      activeId: null,
      recent: const [],
      now: pagesNow,
      onNew: () {},
      onSelect: (_) {},
      onSearch: () {},
      onSection: (_) {},
      allowDirectServers: true,
    );
    final webItems = paletteItems(
      workspace: workspace,
      activeId: null,
      recent: const [],
      now: pagesNow,
      onNew: () {},
      onSelect: (_) {},
      onSearch: () {},
      onSection: (_) {},
      allowDirectServers: false,
    );
    expect(nativeItems.any((item) => item.id == 'settings-savedServers'), isFalse);
    expect(nativeItems.any((item) => item.id == 'settings-localDevice'), isFalse);
    expect(webItems.any((item) => item.id == 'settings-savedServers'), isFalse);
    expect(webItems.any((item) => item.id == 'settings-localDevice'), isFalse);
    expect(webItems.any((item) => item.label == '已保存的服务器'), isFalse);
    expect(webItems.any((item) => item.label == '此设备登录'), isFalse);

    expect(nativeItems.any((item) => item.id == 'settings-lan' && item.label == '局域网访问'), isTrue);
    expect(webItems.any((item) => item.id == 'settings-lan' && item.label == '局域网访问'), isTrue);
    expect(nativeItems.any((item) => item.id == 'settings-device' && item.label == '设备与访问令牌'), isTrue);
    expect(webItems.any((item) => item.id == 'settings-device' && item.label == '设备与访问令牌'), isTrue);

    final nativeServers = nativeItems.singleWhere((item) => item.id == 'settings-servers');
    final webServers = webItems.singleWhere((item) => item.id == 'settings-servers');
    expect(nativeServers.label, '服务器与连接');
    expect(webServers.label, '服务器与连接');
    expect(nativeServers.keywords, contains('此设备保存的其他直连服务器'));
    expect(nativeServers.keywords, contains('直接连接服务器'));
    expect(webServers.keywords, isNot(contains('此设备保存的其他直连服务器')));
    expect(webServers.keywords, isNot(contains('直接连接服务器')));
    expect(webServers.keywords, isNot(contains('已保存')));
  });

  test('命令面板分開判斷 memoryGuard 與 memberLimits 能力，僅有 memoryGuard 時不將「成员内存上限」納入搜尋關鍵字', () {
    final guardOnly = PagesWorkspace(PagesApi({}), sessions: const [], capabilities: const {'memoryGuard': true});
    final bothSupported = PagesWorkspace(
      PagesApi({}),
      sessions: const [],
      capabilities: const {'memoryGuard': true, 'memberLimits': 'none'},
    );

    final guardOnlyMemory = paletteItems(
      workspace: guardOnly,
      activeId: null,
      recent: const [],
      now: pagesNow,
      onNew: () {},
      onSelect: (_) {},
      onSearch: () {},
      onSection: (_) {},
    ).singleWhere((item) => item.id == 'settings-memory');

    final bothMemory = paletteItems(
      workspace: bothSupported,
      activeId: null,
      recent: const [],
      now: pagesNow,
      onNew: () {},
      onSelect: (_) {},
      onSearch: () {},
      onSection: (_) {},
    ).singleWhere((item) => item.id == 'settings-memory');

    expect(guardOnlyMemory.keywords, contains('内存保护'));
    expect(guardOnlyMemory.keywords, isNot(contains('成员内存上限')));
    expect(guardOnlyMemory.keywords, isNot(contains('唤醒门槛')));
    expect(bothMemory.keywords, contains('内存保护'));
    expect(bothMemory.keywords, contains('成员内存上限'));
    expect(bothMemory.keywords, contains('唤醒门槛'));
  });
}
