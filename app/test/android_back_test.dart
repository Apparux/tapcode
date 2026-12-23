// Android 返回鍵（popRoute）逐層收起浮層、跨平台隔離與隱藏狀態排除、邊緣滑動避開系統手勢區、
// 團隊頁輸入卡底部留白（焦點保留時不壓進底部系統導覽列）、團隊面板 Android 過捲累積下拉刷新測試。
import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/code_search.dart';
import 'package:tap_code/logic/inspector.dart' show clearInspectorViews;
import 'package:tap_code/logic/selection.dart';
import 'package:tap_code/logic/session_list.dart' show BatchAction, BatchResult;
import 'package:tap_code/pages/selection_bar.dart';
import 'package:tap_code/pages/session/chat_search.dart';
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/inspector.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/team/team_dashboard.dart';
import 'package:tap_code/pages/team/team_page.dart';
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/platform/gesture_exclusion.dart'
    show AndroidGestureExclusionChannel, AndroidSidebarGestureExclusion;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/team_dashboard.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/code_editor_view.dart' show CodeLook;
import 'package:tap_code/ui/code_search_panel.dart';
import 'package:tap_code/ui/context_menu.dart';
import 'package:tap_code/ui/drawer.dart';
import 'package:tap_code/ui/drop_menu.dart';
import 'package:tap_code/ui/float_portal.dart';
import 'package:tap_code/ui/option_menu.dart';
import 'package:tap_code/ui/page_sheet.dart' show showPageSheet;
import 'package:tap_code/ui/sheet.dart' show showSheet;
import 'package:tap_code/ui/status_popover.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart' show PagesApi, PagesWorkspace;
import 'reconnect_test.dart' show FakeApi;
import 'team_dashboard_fixture.dart' show dashboardNow, sampleDashboardJson, sampleDashboardTeam;
import 'test_now.dart';

void _setAndroid(WidgetTester tester) {
  final prev = debugDefaultTargetPlatformOverride;
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  addTearDown(() => debugDefaultTargetPlatformOverride = prev);
}

void _setPhoneView(
  WidgetTester tester, {
  Size size = const Size(390, 844),
  FakeViewPadding? systemGestureInsets,
  FakeViewPadding? viewPadding,
  FakeViewPadding? viewInsets,
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  if (systemGestureInsets != null) tester.view.systemGestureInsets = systemGestureInsets;
  if (viewPadding != null) tester.view.viewPadding = viewPadding;
  if (viewInsets != null) tester.view.viewInsets = viewInsets;
  addTearDown(tester.view.reset);
}

Widget _app(Widget home, {bool touch = true}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: touch,
    child: TapThemeScope(
      brightness: Brightness.light,
      child: ViewPrefs(
        data: ViewPrefsData.defaults(touch: touch),
        child: FloatHost(child: child!),
      ),
    ),
  ),
  home: home,
);

/// 推入二層頁面的測試容器：第一層顯示「根页面」，點「进入二层」推入 [child]。
Future<void> _pushSecondPage(WidgetTester tester, Widget child) async {
  await tester.pumpWidget(
    _app(
      Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: GestureDetector(
              onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => child)),
              child: const Text('进入二层'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('进入二层'));
  await tester.pumpAndSettle();
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

class _CountingDashboardApi extends FakeApi {
  int dashboardLoads = 0;

  @override
  Future<T> get<T>(String path, {Duration wait = const Duration(seconds: 5)}) async {
    if (path.contains('/dashboard') && !path.contains('/dashboard/usage')) {
      dashboardLoads++;
      return sampleDashboardJson() as T;
    }
    if (path.contains('/dashboard/usage')) {
      return const <String, dynamic>{} as T;
    }
    return super.get<T>(path, wait: wait);
  }
}

void main() {
  setUp(clearInspectorViews);

  group('Android 返回鍵逐層收起浮層（popRoute）', () {
    test('RouteBackGuard.shouldIntercept：僅原生 Android 啟用非跨平台攔截，排除網頁版與 iOS', () {
      expect(RouteBackGuard.shouldIntercept(web: true, platform: TargetPlatform.android), isFalse);
      expect(RouteBackGuard.shouldIntercept(web: true, platform: TargetPlatform.iOS), isFalse);
      expect(RouteBackGuard.shouldIntercept(web: false, platform: TargetPlatform.android), isTrue);
      expect(RouteBackGuard.shouldIntercept(web: false, platform: TargetPlatform.iOS), isFalse);

      // 既有的跨平台攔截（allPlatforms: true）於四種組合下皆維持生效。
      expect(RouteBackGuard.shouldIntercept(allPlatforms: true, web: true, platform: TargetPlatform.android), isTrue);
      expect(RouteBackGuard.shouldIntercept(allPlatforms: true, web: true, platform: TargetPlatform.iOS), isTrue);
      expect(RouteBackGuard.shouldIntercept(allPlatforms: true, web: false, platform: TargetPlatform.android), isTrue);
      expect(RouteBackGuard.shouldIntercept(allPlatforms: true, web: false, platform: TargetPlatform.iOS), isTrue);
    });

    testWidgets('DropMenu 與 StatusPopover 與 OptionMenu：返回先收起小框、路由保留，再按返回才退出路由', (tester) async {
      _setAndroid(tester);
      _setPhoneView(tester);

      var popoverOpen = false;
      String? picked = 'a';

      await _pushSecondPage(
        tester,
        StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 16,
                children: [
                  const Text('二级页面正文'),
                  DropMenu(
                    anchor: (open, toggle) => GestureDetector(onTap: toggle, child: const Text('打开下拉菜单')),
                    builder: (context, levels) => Padding(
                      padding: const EdgeInsets.all(12),
                      child: GestureDetector(
                        onTap: () => levels.push(DropLevel(title: '二级菜单', builder: (_, _) => const Text('二级菜单内容'))),
                        child: const Text('下拉菜单项'),
                      ),
                    ),
                  ),
                  StatusPopover(
                    name: '状态说明',
                    open: popoverOpen,
                    onClose: () => setState(() => popoverOpen = false),
                    builder: (context, close) => const Text('状态浮层正文'),
                    child: GestureDetector(
                      onTap: () => setState(() => popoverOpen = !popoverOpen),
                      child: const Text('打开状态浮层'),
                    ),
                  ),
                  OptionMenu(
                    label: '选择档位',
                    text: '打开选项菜单',
                    value: picked,
                    options: const [
                      OptionItem(value: 'a', label: '档位甲'),
                      OptionItem(value: 'b', label: '档位乙'),
                    ],
                    onSelect: (value) => setState(() => picked = value),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.text('二级页面正文'), findsOneWidget);

      // 1. DropMenu 多層：進入二級後按返回先退一層，再按返回收起選單，頁面仍在。
      await tester.tap(find.text('打开下拉菜单'));
      await tester.pumpAndSettle();
      expect(find.text('下拉菜单项'), findsOneWidget);

      await tester.tap(find.text('下拉菜单项'));
      await tester.pumpAndSettle();
      expect(find.text('二级菜单内容'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('二级菜单内容'), findsNothing);
      expect(find.text('下拉菜单项'), findsOneWidget);
      expect(find.text('二级页面正文'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('下拉菜单项'), findsNothing);
      expect(find.text('二级页面正文'), findsOneWidget);

      // 2. StatusPopover：打開後按返回收起浮層，頁面仍在。
      await tester.tap(find.text('打开状态浮层'));
      await tester.pumpAndSettle();
      expect(find.text('状态浮层正文'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('状态浮层正文'), findsNothing);
      expect(find.text('二级页面正文'), findsOneWidget);

      // 3. OptionMenu：打開後按返回收起選單，頁面仍在。
      await tester.tap(find.text('打开选项菜单'));
      await tester.pumpAndSettle();
      expect(find.text('档位乙'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('档位乙'), findsNothing);
      expect(find.text('二级页面正文'), findsOneWidget);

      // 4. 所有浮層收起後，再按一次返回才正常退出二級路由。
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('二级页面正文'), findsNothing);
      expect(find.text('进入二层'), findsOneWidget);
    });

    testWidgets('巢狀浮層（TapDrawer 內打開 ContextMenu 子選單）：返回逐層收起子選單 → 右鍵選單 → 抽屜 → 路由', (tester) async {
      _setAndroid(tester);
      _setPhoneView(tester);

      var drawerOpen = false;
      var menuClosed = 0;

      await _pushSecondPage(
        tester,
        StatefulBuilder(
          builder: (context, setState) => TapDrawer(
            open: drawerOpen,
            onOpen: () => setState(() => drawerOpen = true),
            onClose: () => setState(() => drawerOpen = false),
            panel: ColoredBox(
              color: const Color(0xffffffff),
              child: Center(
                child: Builder(
                  builder: (panelContext) => GestureDetector(
                    onTap: () => showContextMenu(
                      panelContext,
                      x: 120,
                      y: 200,
                      onClose: () => menuClosed++,
                      items: [
                        MenuEntry(
                          id: 'more',
                          label: '更多动作',
                          submenu: MenuLevel(
                            title: '更多动作',
                            items: [MenuEntry(id: 'sub', label: '子菜单项', run: () {})],
                          ),
                        ),
                      ],
                    ),
                    child: const Text('抽屉内打开菜单'),
                  ),
                ),
              ),
            ),
            child: Scaffold(
              body: Center(
                child: GestureDetector(onTap: () => setState(() => drawerOpen = true), child: const Text('打开抽屉')),
              ),
            ),
          ),
        ),
      );

      // 打開抽屜。
      await tester.tap(find.text('打开抽屉'));
      await tester.pumpAndSettle();
      expect(drawerOpen, isTrue);

      // 在抽屜內打開 ContextMenu 並進入子選單。
      await tester.tap(find.text('抽屉内打开菜单'));
      await tester.pumpAndSettle();
      expect(find.text('更多动作'), findsOneWidget);

      await tester.tap(find.text('更多动作'));
      await tester.pumpAndSettle();
      expect(find.text('子菜单项'), findsOneWidget);

      // 第 1 次返回：從子選單退回右鍵選單主層，抽屜維持開啟。
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('子菜单项'), findsNothing);
      expect(find.text('更多动作'), findsOneWidget);
      expect(drawerOpen, isTrue);

      // 第 2 次返回：收起右鍵選單，抽屜仍維持開啟。
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('更多动作'), findsNothing);
      expect(menuClosed, 1);
      expect(drawerOpen, isTrue);

      // 第 3 次返回：收起抽屜，路由仍在。
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(drawerOpen, isFalse);
      expect(find.text('打开抽屉'), findsOneWidget);

      // 第 4 次返回：退出二級路由回到根頁面。
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('打开抽屉'), findsNothing);
      expect(find.text('进入二层'), findsOneWidget);
    });

    testWidgets('非 FloatPortal 覆蓋（ChatSearchBar、CodeSearchPanel、SelectionBar 確認態）：返回收起且保留路由', (tester) async {
      _setAndroid(tester);
      _setPhoneView(tester);

      final chatCtrl = TextEditingController();
      final chatFocus = FocusNode();
      final codeFocus = FocusNode();
      addTearDown(() {
        chatCtrl.dispose();
        chatFocus.dispose();
        codeFocus.dispose();
      });

      var chatOpen = true;
      var codeOpen = false;
      var selectionOpen = false;

      await _pushSecondPage(
        tester,
        StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: Column(
              children: [
                if (chatOpen)
                  ChatSearchBar(
                    controller: chatCtrl,
                    focus: chatFocus,
                    count: '',
                    canMove: false,
                    note: null,
                    loadingOlder: false,
                    onSubmit: () {},
                    onMove: (_) {},
                    onClose: () => setState(() => chatOpen = false),
                    onOlder: () {},
                  ),
                if (codeOpen)
                  CodeSearchPanel(
                    query: const CodeQuery(),
                    focusNode: codeFocus,
                    request: 0,
                    readOnly: true,
                    look: CodeLook(style: TapText.mono(13), k: 1, colors: TapTheme.colorsOf(context)),
                    onQuery: (_) {},
                    onNext: () {},
                    onPrevious: () {},
                    onReplace: () {},
                    onReplaceAll: () {},
                    onClose: () => setState(() => codeOpen = false),
                  ),
                if (selectionOpen)
                  SelectionBar(
                    count: 1,
                    everything: false,
                    onAll: () {},
                    onCancel: () => setState(() => selectionOpen = false),
                    items: const [
                      BarItem(
                        action: BatchAction.delete,
                        label: '删除',
                        ids: ['s1'],
                        confirm: (text: '确认删除 1 个会话？', action: '删除'),
                      ),
                    ],
                    run: (_, _) async => const BatchResult(done: ['s1'], failed: []),
                    onDone: (_, _) {},
                  ),
                GestureDetector(onTap: () => setState(() => codeOpen = true), child: const Text('开代码查找')),
                GestureDetector(onTap: () => setState(() => selectionOpen = true), child: const Text('开多选栏')),
              ],
            ),
          ),
        ),
      );

      // 1. ChatSearchBar：按返回關閉搜尋列、保留路由。
      expect(find.byType(ChatSearchBar), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(ChatSearchBar), findsNothing);
      expect(find.text('开代码查找'), findsOneWidget);

      // 2. CodeSearchPanel：打開後按返回關閉、保留路由。
      await tester.tap(find.text('开代码查找'));
      await tester.pumpAndSettle();
      expect(find.byType(CodeSearchPanel), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(CodeSearchPanel), findsNothing);
      expect(find.text('开多选栏'), findsOneWidget);

      // 3. SelectionBar 確認態：點「删除」進入確認態，按返回先退回動作列、保留路由。
      await tester.tap(find.text('开多选栏'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(find.text('确认删除 1 个会话？'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('确认删除 1 个会话？'), findsNothing);
      expect(find.byType(SelectionBar), findsOneWidget);

      // 4. 確認態已取消後，再按返回才退出路由。
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('进入二层'), findsOneWidget);
    });

    testWidgets('非 Android 平台（iOS 整頁右滑、iOS／macOS maybePop 與對話框关闭）不被搜尋列或小框攔下', (tester) async {
      final prev = debugDefaultTargetPlatformOverride;
      addTearDown(() => debugDefaultTargetPlatformOverride = prev);

      final codeFocus = FocusNode();
      final chatCtrl = TextEditingController();
      final chatFocus = FocusNode();
      addTearDown(() {
        codeFocus.dispose();
        chatCtrl.dispose();
        chatFocus.dispose();
      });

      // 1. iOS：showPageSheet 推入含 CodeSearchPanel 的頁面，整頁往右拖 300 一次收起推入頁（不彈回）。
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      _setPhoneView(tester, size: const Size(390, 844));
      var searchClosed = 0;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: GestureDetector(
                  onTap: () => showPageSheet<void>(
                    context,
                    title: '代码预览',
                    builder: (sheetCtx) => Column(
                      children: [
                        CodeSearchPanel(
                          query: const CodeQuery(),
                          focusNode: codeFocus,
                          request: 0,
                          readOnly: true,
                          look: CodeLook(style: TapText.mono(13), k: 1, colors: TapTheme.colorsOf(sheetCtx)),
                          onQuery: (_) {},
                          onNext: () {},
                          onPrevious: () {},
                          onReplace: () {},
                          onReplaceAll: () {},
                          onClose: () => searchClosed++,
                        ),
                        const Expanded(child: Center(child: Text('推入页内容'))),
                      ],
                    ),
                  ),
                  child: const Text('推入页面'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('推入页面'));
      await tester.pumpAndSettle();
      expect(find.text('推入页内容'), findsOneWidget);

      await tester.dragFrom(const Offset(40, 420), const Offset(300, 0));
      await tester.pumpAndSettle();
      expect(find.text('推入页内容'), findsNothing);
      expect(find.text('推入页面'), findsOneWidget);
      expect(searchClosed, 0);

      // 2. iOS 與 macOS：推入頁掛著 CodeSearchPanel 與 ChatSearchBar 時，maybePop 一次離開。
      for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
        debugDefaultTargetPlatformOverride = platform;
        var closeCount = 0;
        await _pushSecondPage(
          tester,
          Builder(
            builder: (ctx) => Scaffold(
              body: Column(
                children: [
                  ChatSearchBar(
                    controller: chatCtrl,
                    focus: chatFocus,
                    count: '',
                    canMove: false,
                    note: null,
                    loadingOlder: false,
                    onSubmit: () {},
                    onMove: (_) {},
                    onClose: () => closeCount++,
                    onOlder: () {},
                  ),
                  CodeSearchPanel(
                    query: const CodeQuery(),
                    focusNode: codeFocus,
                    request: 0,
                    readOnly: true,
                    look: CodeLook(style: TapText.mono(13), k: 1, colors: TapTheme.colorsOf(ctx)),
                    onQuery: (_) {},
                    onNext: () {},
                    onPrevious: () {},
                    onReplace: () {},
                    onReplaceAll: () {},
                    onClose: () => closeCount++,
                  ),
                  GestureDetector(onTap: () => Navigator.of(ctx).maybePop(), child: const Text('返回上页')),
                ],
              ),
            ),
          ),
        );
        expect(find.text('返回上页'), findsOneWidget);
        await tester.tap(find.text('返回上页'));
        await tester.pumpAndSettle();
        expect(find.text('返回上页'), findsNothing, reason: '$platform maybePop 應一次離開推入頁');
        expect(find.text('进入二层'), findsOneWidget);
        expect(closeCount, 0);
      }

      // 3. 電腦版（macOS）showSheet 對話框開著 ChatSearchBar 時，點「关闭」一次關掉整個對話框。
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      var sheetSearchClosed = 0;
      await tester.pumpWidget(
        _app(
          touch: false,
          Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: GestureDetector(
                  onTap: () => showSheet<void>(
                    context,
                    title: '成员过程',
                    wide: true,
                    builder: (_) => Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ChatSearchBar(
                          controller: chatCtrl,
                          focus: chatFocus,
                          count: '',
                          canMove: false,
                          note: null,
                          loadingOlder: false,
                          onSubmit: () {},
                          onMove: (_) {},
                          onClose: () => sheetSearchClosed++,
                          onOlder: () {},
                        ),
                        const Padding(padding: EdgeInsets.all(16), child: Text('成员过程内容')),
                      ],
                    ),
                  ),
                  child: const Text('打开成员过程'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开成员过程'));
      await tester.pumpAndSettle();
      expect(find.text('成员过程内容'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('关闭'));
      await tester.pumpAndSettle();
      expect(find.text('成员过程内容'), findsNothing);
      expect(sheetSearchClosed, 0);
    });

    testWidgets('藏起來的會話（Offstage + ExcludeFocus + TickerMode(false)）不佔用返回鍵', (tester) async {
      _setAndroid(tester);
      _setPhoneView(tester);

      final chatCtrl = TextEditingController();
      final chatFocus = FocusNode();
      final portal = FloatPortalController();
      addTearDown(() {
        chatCtrl.dispose();
        chatFocus.dispose();
      });

      var hidden = false;
      var searchClosed = 0;
      var portalPopped = 0;

      await _pushSecondPage(
        tester,
        StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: Stack(
              children: [
                Offstage(
                  offstage: hidden,
                  child: ExcludeFocus(
                    excluding: hidden,
                    child: TickerMode(
                      enabled: !hidden,
                      child: Column(
                        children: [
                          ChatSearchBar(
                            controller: chatCtrl,
                            focus: chatFocus,
                            count: '',
                            canMove: false,
                            note: null,
                            loadingOlder: false,
                            onSubmit: () {},
                            onMove: (_) {},
                            onClose: () => searchClosed++,
                            onOlder: () {},
                          ),
                          FloatPortal(
                            controller: portal,
                            onPop: () => portalPopped++,
                            overlayChildBuilder: (_) => const SizedBox.shrink(),
                            child: GestureDetector(onTap: () => setState(portal.show), child: const Text('打开隐藏浮层')),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment.bottomCenter,
                  child: GestureDetector(onTap: () => setState(() => hidden = true), child: const Text('切换到会话B')),
                ),
              ],
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开隐藏浮层'));
      await tester.pumpAndSettle();

      // 切換到另一個會話，將原本含搜尋列與已打開浮層的會話藏入 Offstage + TickerMode(false)。
      await tester.tap(find.text('切换到会话B'));
      await tester.pumpAndSettle();

      // 按返回鍵不得被隱藏會話的搜尋列或小框吃掉，應直接退出二層路由。
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(searchClosed, 0);
      expect(portalPopped, 0);
      expect(find.text('进入二层'), findsOneWidget);
    });

    testWidgets('收起的抽屜內多選狀態不佔用返回鍵；重新打開抽屜時多選仍排在抽屜之上', (tester) async {
      _setAndroid(tester);
      _setPhoneView(tester);

      var drawerOpen = false;
      var selecting = false;

      await _pushSecondPage(
        tester,
        StatefulBuilder(
          builder: (context, setState) => TapDrawer(
            open: drawerOpen,
            onOpen: () => setState(() => drawerOpen = true),
            onClose: () => setState(() => drawerOpen = false),
            panel: RouteBackScope(
              active: selecting,
              onPop: () => setState(() => selecting = false),
              child: ColoredBox(
                color: const Color(0xffffffff),
                child: Center(
                  child: GestureDetector(onTap: () => setState(() => selecting = true), child: const Text('选择多个会话')),
                ),
              ),
            ),
            child: Scaffold(
              body: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 12,
                  children: [
                    GestureDetector(onTap: () => setState(() => drawerOpen = true), child: const Text('打开抽屉')),
                    GestureDetector(onTap: () => setState(() => drawerOpen = false), child: const Text('收起抽屉')),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      // 1. 打開抽屜並進入多選，接著收起抽屜（多選未結束）。
      await tester.tap(find.text('打开抽屉'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('选择多个会话'));
      await tester.pumpAndSettle();
      expect(selecting, isTrue);

      await tester.tapAt(const Offset(370, 400));
      await tester.pumpAndSettle();
      expect(drawerOpen, isFalse);

      // 2. 在多選還開著的狀態下重新打開抽屜：第 1 次返回應先退出多選、抽屜維持開啟；第 2 次才收起抽屜。
      await tester.tap(find.text('打开抽屉'));
      await tester.pumpAndSettle();
      expect(drawerOpen, isTrue);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(selecting, isFalse);
      expect(drawerOpen, isTrue);

      // 再次開啟多選、收起抽屜，這時按返回不應被抽屜內看不到的多選吃掉，應直接退出路由。
      await tester.tap(find.text('选择多个会话'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(370, 400));
      await tester.pumpAndSettle();
      expect(drawerOpen, isFalse);
      expect(selecting, isTrue);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(selecting, isTrue);
      expect(find.text('进入二层'), findsOneWidget);
    });

    testWidgets('同一路由上的跨平台頁面攔截（原 PopScope）納入返回堆疊：Android 先收小框／查找列，不連帶觸發頁面攔截', (tester) async {
      _setAndroid(tester);
      _setPhoneView(tester);

      final codeFocus = FocusNode();
      addTearDown(codeFocus.dispose);

      var pageGuardHits = 0;
      var searchOpen = true;

      await _pushSecondPage(
        tester,
        StatefulBuilder(
          builder: (context, setState) => RouteBackScope(
            active: true,
            allPlatforms: true,
            onPop: () => setState(() => pageGuardHits++),
            child: Scaffold(
              body: Column(
                children: [
                  if (searchOpen)
                    CodeSearchPanel(
                      query: const CodeQuery(),
                      focusNode: codeFocus,
                      request: 0,
                      readOnly: true,
                      look: CodeLook(style: TapText.mono(13), k: 1, colors: TapTheme.colorsOf(context)),
                      onQuery: (_) {},
                      onNext: () {},
                      onPrevious: () {},
                      onReplace: () {},
                      onReplaceAll: () {},
                      onClose: () => setState(() => searchOpen = false),
                    ),
                  const Text('编辑页正文'),
                ],
              ),
            ),
          ),
        ),
      );

      // 第 1 次返回：僅收起代碼查找列，不觸發外層未保存／子層返回攔截。
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(searchOpen, isFalse);
      expect(pageGuardHits, 0);

      // 第 2 次返回：查找列已關，這時才交由外層頁面攔截處理。
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(pageGuardHits, 1);
    });
  });

  group('邊緣滑動避開 Android systemGestureInsets', () {
    testWidgets('TapDrawer 左緣：系統手勢區內起滑不觸發，手勢區內側起滑可拉出；iOS (0) 維持不變', (tester) async {
      _setAndroid(tester);
      _setPhoneView(
        tester,
        size: const Size(402, 844),
        systemGestureInsets: const FakeViewPadding(left: 24, right: 24, top: 0, bottom: 0),
      );

      var open = false;
      Widget buildDrawer() => _app(
        StatefulBuilder(
          builder: (context, setState) => TapDrawer(
            open: open,
            onOpen: () => setState(() => open = true),
            onClose: () => setState(() => open = false),
            panel: const SizedBox.expand(key: ValueKey('drawer-panel')),
            child: const SizedBox.expand(),
          ),
        ),
      );

      await tester.pumpWidget(buildDrawer());

      // 從系統返回手勢區內（dx=10 < 24）往右拉：不拉出抽屜。
      await tester.dragFrom(const Offset(10, 400), const Offset(200, 0));
      await tester.pumpAndSettle();
      expect(open, isFalse);

      // 從手勢區內側起手區（dx=30，位於 [24, 48]）往右拉：正常拉出抽屜。
      final gesture = await tester.startGesture(const Offset(30, 400));
      for (var i = 0; i < 12; i++) {
        await gesture.moveBy(const Offset(18, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await tester.pumpAndSettle();
      expect(open, isTrue);

      // 真正切換為 iOS 平台（systemGestureInsets == 0）：dx=6 照舊可拉出抽屜。
      open = false;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      tester.view.systemGestureInsets = FakeViewPadding.zero;
      await tester.pumpWidget(buildDrawer());
      final iosGesture = await tester.startGesture(const Offset(6, 400));
      for (var i = 0; i < 12; i++) {
        await iosGesture.moveBy(const Offset(18, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await iosGesture.up();
      await tester.pumpAndSettle();
      expect(open, isTrue);
    });

    testWidgets('SessionScreen 右緣：系統手勢區內起滑不觸發，手勢區內側起滑可拉出；iOS (0) 維持不變', (tester) async {
      _setAndroid(tester);
      _setPhoneView(
        tester,
        size: const Size(402, 844),
        systemGestureInsets: const FakeViewPadding(left: 24, right: 24, top: 0, bottom: 0),
      );

      final session = Session.fromJson({
        'id': 's1',
        'projectId': 'p1',
        'title': '右缘测试',
        'agent': 'claude',
        'createdAt': 1,
        'status': 'running',
        'cli': {'state': 'idle', 'since': 1},
      });
      await tester.pumpWidget(
        _app(
          SessionScreen(
            session: session,
            space: _Space(FakeApi()),
            now: 10,
            waiting: 0,
            visible: false,
            prefs: Prefs.memory(),
            onMenu: () {},
            onMissing: (_) {},
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      // 視口寬 402、gestureRight = 24：系統手勢區為 (378, 402]，起滑 dx=390 不拉出右側欄。
      final blocked = await tester.createGesture();
      await blocked.down(const Offset(390, 400), timeStamp: Duration.zero);
      for (var step = 1; step <= 10; step++) {
        await blocked.moveBy(const Offset(-20, 0), timeStamp: Duration(milliseconds: 50 * step));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await blocked.up(timeStamp: const Duration(milliseconds: 600));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(Inspector), findsNothing);

      // 系統手勢區內側 [350, 378]，起滑 dx=365 往左拉：正常拉出右側欄。
      final ok = await tester.createGesture();
      await ok.down(const Offset(365, 400), timeStamp: const Duration(seconds: 2));
      for (var step = 1; step <= 10; step++) {
        await ok.moveBy(const Offset(-20, 0), timeStamp: Duration(milliseconds: 2000 + 50 * step));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await ok.up(timeStamp: const Duration(milliseconds: 2600));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(Inspector), findsOneWidget);

      // 收起並真正切換為 iOS 平台（systemGestureInsets == 0）：dx=398 照舊可拉出。
      await tester.tap(find.bySemanticsLabel('关闭'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(Inspector), findsNothing);

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      tester.view.systemGestureInsets = FakeViewPadding.zero;
      await tester.pump();
      final ios = await tester.createGesture();
      await ios.down(const Offset(398, 400), timeStamp: const Duration(seconds: 4));
      for (var step = 1; step <= 10; step++) {
        await ios.moveBy(const Offset(-20, 0), timeStamp: Duration(milliseconds: 4000 + 50 * step));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await ios.up(timeStamp: const Duration(milliseconds: 4600));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(Inspector), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
    });
  });

  group('團隊頁輸入卡底部留白（TeamScreen）', () {
    testWidgets('Android 返回鍵收鍵盤後焦點仍在輸入框（viewInsets.bottom=0, viewPadding.bottom=48）：底部留白 >= 48', (tester) async {
      _setAndroid(tester);
      _setPhoneView(
        tester,
        size: const Size(390, 844),
        viewPadding: const FakeViewPadding(left: 0, top: 24, right: 0, bottom: 48),
        viewInsets: FakeViewPadding.zero,
      );

      final api = FakeApi()
        ..answer = (method, path) {
          if (method == 'GET' && path.startsWith('/teams/team_1')) {
            return {
              'id': 'team_1',
              'name': '底部留白测试组',
              'projectId': 'p1',
              'autoWorktree': false,
              'idleSleepMinutes': 10,
              'status': 'active',
              'createdAt': testNow - 10000,
              'updatedAt': testNow - 1000,
              'lastSeq': 1,
              'stats': {'totalTasks': 0, 'doneTasks': 0, 'runningMembers': 0, 'waitingApprovals': 0, 'blockedTasks': 0},
              'members': [
                {
                  'sessionId': 's_lead',
                  'displayName': '统筹',
                  'role': 'leader',
                  'useWorktree': false,
                  'sortOrder': 0,
                  'agent': 'claude',
                  'status': 'running',
                  'liveState': 'idle',
                  'pendingApprovals': 0,
                  'queueLength': 0,
                },
              ],
              'tasks': const <Object>[],
              'events': const <Object>[],
              'hasOlder': false,
              'hasMore': false,
            };
          }
          if (method == 'GET' && path.startsWith('/teams/team_1/verify')) {
            return {'verify': const <Object>[], 'jobs': const <Object>[]};
          }
          return null;
        };

      await tester.pumpWidget(
        _app(
          TeamScreen(plugins: const [], teamId: 'team_1', space: _Space(api), onOpenSession: (_) {}, onArchived: () {}),
        ),
      );
      await tester.pumpAndSettle();

      // 聚焦輸入框，但鍵盤已收起（viewInsets.bottom == 0）。
      await tester.tap(find.byType(CupertinoTextField).first);
      await tester.pumpAndSettle();

      final composerRect = tester.getRect(find.byType(Composer));
      final bottomGap = 844.0 - composerRect.bottom;
      expect(bottomGap, greaterThanOrEqualTo(48.0));
    });
  });

  group('團隊面板 Android 下拉刷新（Overscroll 累積）', () {
    testWidgets('Android ClampingScrollPhysics 連續小幅負過捲（-10 × 5）累積觸發 load()，中途 ScrollEnd 會重置', (tester) async {
      _setAndroid(tester);
      _setPhoneView(tester, size: const Size(390, 844));

      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(dashboardNow)), () async {
        final api = _CountingDashboardApi();
        final controller = TeamDashboardController(api: api, teamId: 't1', tz: 480);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          _app(TeamDashboardView(controller: controller, pending: 0, team: sampleDashboardTeam())),
        );
        await tester.pumpAndSettle();
        final initialLoads = api.dashboardLoads;
        expect(initialLoads, greaterThanOrEqualTo(1));

        final scrollable = find.byKey(const ValueKey('dashboard-scroll'));
        final ctx = tester.element(scrollable);
        final metrics = FixedScrollMetrics(
          minScrollExtent: 0,
          maxScrollExtent: 400,
          pixels: 0,
          viewportDimension: 600,
          axisDirection: AxisDirection.down,
          devicePixelRatio: 1,
        );

        // 先送 3 次 -10（累積 30 < 48），然後放手（ScrollEnd）重置，再送 3 次 -10（累積 30 < 48）：不觸發。
        for (var i = 0; i < 3; i++) {
          OverscrollNotification(metrics: metrics, context: ctx, overscroll: -10).dispatch(ctx);
        }
        ScrollEndNotification(metrics: metrics, context: ctx).dispatch(ctx);
        for (var i = 0; i < 3; i++) {
          OverscrollNotification(metrics: metrics, context: ctx, overscroll: -10).dispatch(ctx);
        }
        await tester.pumpAndSettle();
        expect(api.dashboardLoads, initialLoads);

        // 再補 2 次 -10（本段累積達 50 >= 48）：觸發一次刷新。
        for (var i = 0; i < 2; i++) {
          OverscrollNotification(metrics: metrics, context: ctx, overscroll: -10).dispatch(ctx);
        }
        await tester.pumpAndSettle();
        expect(api.dashboardLoads, initialLoads + 1);
      });
    });

    testWidgets('iOS BouncingScrollPhysics 負像素 ScrollUpdate（pixels < -56）維持原有刷新行為', (tester) async {
      final prev = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = prev);
      _setPhoneView(tester, size: const Size(390, 844));

      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(dashboardNow)), () async {
        final api = _CountingDashboardApi();
        final controller = TeamDashboardController(api: api, teamId: 't1', tz: 480);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          _app(TeamDashboardView(controller: controller, pending: 0, team: sampleDashboardTeam())),
        );
        await tester.pumpAndSettle();
        final initialLoads = api.dashboardLoads;

        final ctx = tester.element(find.byKey(const ValueKey('dashboard-scroll')));
        final bounceMetrics = FixedScrollMetrics(
          minScrollExtent: 0,
          maxScrollExtent: 400,
          pixels: -60,
          viewportDimension: 600,
          axisDirection: AxisDirection.down,
          devicePixelRatio: 1,
        );
        ScrollUpdateNotification(metrics: bounceMetrics, context: ctx, scrollDelta: -10).dispatch(ctx);
        await tester.pumpAndSettle();
        expect(api.dashboardLoads, initialLoads + 1);
      });
    });
  });

  group('Android 系統手勢排除區通道、貼邊與正文橫滑側欄及雙擊返回防誤退', () {
    const exclusionChannel = MethodChannel('tap-code/gesture-exclusion');

    Session makeWorkspaceSession(String id, String title, {int age = 0}) => Session.fromJson({
      'id': id,
      'projectId': 'p1',
      'title': title,
      'topic': title,
      'agent': 'claude',
      'executable': 'claude',
      'args': <String>[],
      'createdAt': testNow - age,
      'status': 'running',
      'exitCode': null,
      'cli': {'state': 'idle', 'since': 1},
    });

    bool isDrawerOpen(WidgetTester tester) => tester.widget<TapDrawer>(find.byType(TapDrawer)).open;

    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
    }

    Future<void> unmountWorkspace(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
    }

    testWidgets('排除區生命週期：會話頁註冊左右 200dp、放大字號不超限、開抽屜或推入二級頁立即清空、返回後恢復、新會話草稿僅排除左側', (tester) async {
      _setAndroid(tester);
      AndroidGestureExclusionChannel.debugReset();
      addTearDown(AndroidGestureExclusionChannel.debugReset);

      final calls = <List<Map<String, int>>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(exclusionChannel, (
        MethodCall call,
      ) async {
        if (call.method == 'setRects') {
          final list = (call.arguments as List<Object?>)
              .map((item) => Map<String, int>.from(item! as Map<Object?, Object?>))
              .toList();
          calls.add(list);
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          exclusionChannel,
          null,
        );
      });

      // 390×844 @ 3x（1170×2532 px），左右系統手勢邊距 24dp（72px），刻意放大介面字號為 16（驗證 UiScale 不會把 200dp 放大超限）。
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3.0;
      tester.view.systemGestureInsets = const FakeViewPadding(left: 72, right: 72, top: 0, bottom: 0);
      tester.view.viewPadding = const FakeViewPadding(left: 0, right: 0, top: 84, bottom: 72);
      addTearDown(tester.view.reset);

      final workspace = PagesWorkspace(
        PagesApi({}),
        sessions: [makeWorkspaceSession('s1', '第一个会话', age: 10), makeWorkspaceSession('s2', '第二个会话', age: 5)],
      );
      final prefs = Prefs.memory({'lastSession': 's1'});

      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: true,
            size: 16,
            child: TapThemeScope(
              brightness: Brightness.light,
              child: ViewPrefs(
                data: ViewPrefsData.defaults(touch: true),
                child: FloatHost(child: child!),
              ),
            ),
          ),
          home: WorkspacePage(workspace: workspace, prefs: prefs),
        ),
      );
      await settle(tester);

      // 1. 會話頁生效：送出左右各一個矩形，高度嚴格 <= 600px（200dp × 3.0）。
      expect(calls, isNotEmpty);
      expect(calls.last.length, 2);
      for (final rect in calls.last) {
        expect(rect['bottom']! - rect['top']!, lessThanOrEqualTo(600));
      }
      expect(calls.last.first['left'], 0);
      expect(calls.last.last['right'], 1170);

      // 2. 打開左抽屜：立即送空清單釋放排除區，讓系統全高邊緣返回可用於關閉抽屜。
      await tester.tap(find.bySemanticsLabel('查看会话'));
      await settle(tester);
      expect(calls.last, isEmpty);

      // 3. 系統返回關閉抽屜：排除區立即恢復為左右 2 個矩形。
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(calls.last.length, 2);

      // 4. 推入二級頁（例如右側欄）：當前路由不再是頂層，立即清空排除區；關閉二級頁後自動恢復。
      await tester.tap(find.bySemanticsLabel('打开右侧栏（详情、改动、文件、Git、终端）'));
      await settle(tester);
      expect(find.byType(Inspector), findsOneWidget);
      expect(calls.last, isEmpty);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(Inspector), findsNothing);
      expect(calls.last.length, 2);

      // 5. 切到「新建会话」草稿頁（無右側欄目標）：僅註冊左側 1 個排除矩形。
      await tester.tap(find.bySemanticsLabel('查看会话'));
      await settle(tester);
      await tester.tap(find.text('新会话').first);
      await settle(tester);
      expect(calls.last.length, 1);
      expect(calls.last.single['left'], 0);

      await unmountWorkspace(tester);
    });

    testWidgets('200dp 貼邊起滑 + 正文任意高度橫滑拉出左右側欄，且禮讓垂直捲動、橫向寬區塊、文字輸入框與頂欄切會話', (tester) async {
      _setAndroid(tester);
      AndroidGestureExclusionChannel.debugReset();
      addTearDown(AndroidGestureExclusionChannel.debugReset);
      _setPhoneView(
        tester,
        size: const Size(402, 844),
        systemGestureInsets: const FakeViewPadding(left: 24, right: 24, top: 0, bottom: 0),
        viewPadding: const FakeViewPadding(left: 0, right: 0, top: 24, bottom: 24),
      );

      final workspace = PagesWorkspace(
        PagesApi({}),
        sessions: [makeWorkspaceSession('s1', '甲会话', age: 20), makeWorkspaceSession('s2', '乙会话', age: 10)],
      );
      final prefs = Prefs.memory({'lastSession': 's1'});

      await tester.pumpWidget(_app(WorkspacePage(workspace: workspace, prefs: prefs)));
      await settle(tester);

      // 402×844（dpr=1, paddingTop=24, paddingBottom=24）：200dp 排除帶為 [406, 606]。
      // 1. 排除帶外（dy=150）從最左貼邊 dx=4 起滑：讓給系統返回，不拉出抽屜。
      await tester.dragFrom(const Offset(4, 150), const Offset(220, 0));
      await settle(tester);
      expect(isDrawerOpen(tester), isFalse);

      // 2. 排除帶內（dy=500）從最左貼邊 dx=4 起滑：直接拉出左抽屜！
      final bezelLeft = await tester.startGesture(const Offset(4, 500));
      for (var i = 0; i < 12; i++) {
        await bezelLeft.moveBy(const Offset(20, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await bezelLeft.up();
      await settle(tester);
      expect(isDrawerOpen(tester), isTrue);

      // 關閉抽屜。
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(isDrawerOpen(tester), isFalse);

      // 3. 排除帶內（dy=500）從最右貼邊 dx=398 往左拉：直接拉出右側欄！
      final bezelRight = await tester.createGesture();
      await bezelRight.down(const Offset(398, 500), timeStamp: const Duration(seconds: 1));
      for (var step = 1; step <= 10; step++) {
        await bezelRight.moveBy(const Offset(-22, 0), timeStamp: Duration(milliseconds: 1000 + 40 * step));
        await tester.pump(const Duration(milliseconds: 40));
      }
      await bezelRight.up(timeStamp: const Duration(milliseconds: 1450));
      await settle(tester);
      expect(find.byType(Inspector), findsOneWidget);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(Inspector), findsNothing);

      // 4. 正文區上半部（dy=180，位於 200dp 排除帶之外）從中間 dx=160 向右橫滑：一樣可順暢拉出左抽屜！
      final bodyRight = await tester.startGesture(const Offset(160, 180));
      for (var i = 0; i < 12; i++) {
        await bodyRight.moveBy(const Offset(18, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await bodyRight.up();
      await settle(tester);
      expect(isDrawerOpen(tester), isTrue);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(isDrawerOpen(tester), isFalse);

      // 5. 正文區上半部（dy=180）從中間 dx=240 向左橫滑：一樣可順暢拉出右側欄！
      final bodyLeft = await tester.createGesture();
      await bodyLeft.down(const Offset(240, 180), timeStamp: const Duration(seconds: 3));
      for (var step = 1; step <= 10; step++) {
        await bodyLeft.moveBy(const Offset(-20, 0), timeStamp: Duration(milliseconds: 3000 + 40 * step));
        await tester.pump(const Duration(milliseconds: 40));
      }
      await bodyLeft.up(timeStamp: const Duration(milliseconds: 3450));
      await settle(tester);
      expect(find.byType(Inspector), findsOneWidget);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(Inspector), findsNothing);

      // 6. 底部 Composer 文字輸入框內左右滑動：禮讓文字編輯器，不誤拉出左右側欄。
      final inputCenter = tester.getCenter(find.byType(EditableText).first);
      await tester.dragFrom(inputCenter, const Offset(160, 0));
      await settle(tester);
      expect(isDrawerOpen(tester), isFalse);
      await tester.dragFrom(inputCenter, const Offset(-160, 0));
      await settle(tester);
      expect(find.byType(Inspector), findsNothing);

      // 7. 頂欄標題（SwipeTitle）水平左滑：禮讓標題切換相鄰會話（甲会话 -> 乙会话），不誤拉出右側欄。
      final titleCenter = tester.getCenter(find.text('甲会话').first);
      await tester.flingFrom(titleCenter, const Offset(-140, 0), 1200);
      await settle(tester);
      expect(find.byType(Inspector), findsNothing);
      expect(find.text('乙会话'), findsWidgets);

      await unmountWorkspace(tester);
    });

    testWidgets('正文橫滑禮讓橫向寬區塊（寬代碼塊／表格）與垂直捲動清單', (tester) async {
      _setAndroid(tester);
      _setPhoneView(
        tester,
        size: const Size(402, 844),
        systemGestureInsets: const FakeViewPadding(left: 24, right: 24, top: 0, bottom: 0),
      );

      var drawerOpened = false;
      final vScroll = ScrollController();
      final hScroll = ScrollController();
      addTearDown(vScroll.dispose);
      addTearDown(hScroll.dispose);

      await tester.pumpWidget(
        _app(
          StatefulBuilder(
            builder: (context, setState) => AndroidSidebarGestureExclusion(
              excludeLeft: !drawerOpened,
              excludeRight: false,
              allowBodySwipe: true,
              child: TapDrawer(
                open: drawerOpened,
                allowBodySwipe: true,
                onOpen: () => setState(() => drawerOpened = true),
                onClose: () => setState(() => drawerOpened = false),
                panel: const SizedBox.expand(),
                child: ListView(
                  controller: vScroll,
                  children: [
                    SizedBox(
                      height: 120,
                      child: SingleChildScrollView(
                        key: const ValueKey('wide-code'),
                        controller: hScroll,
                        scrollDirection: Axis.horizontal,
                        child: const SizedBox(width: 1200, height: 120),
                      ),
                    ),
                    const SizedBox(height: 1800),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 先將寬代碼塊往右捲到 offset=260，再於代碼塊上往右拖（回捲代碼塊）：優先回捲代碼塊，不拉出左抽屜。
      hScroll.jumpTo(260);
      await tester.pump();
      await tester.dragFrom(const Offset(200, 60), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(hScroll.offset, lessThan(140));
      expect(drawerOpened, isFalse);

      // 正文垂直上下捲動：順暢捲動 ListView，不拉出左抽屜。
      await tester.dragFrom(const Offset(200, 500), const Offset(6, -220));
      await tester.pumpAndSettle();
      expect(vScroll.offset, greaterThan(150));
      expect(drawerOpened, isFalse);
    });

    testWidgets('主工作區雙擊返回防誤退：浮層／抽屜／二級頁維持一次返回關閉；根頁面首次提示「再按一次退出应用」，2 秒內再按才退出', (tester) async {
      _setAndroid(tester);
      _setPhoneView(tester, size: const Size(390, 844));

      var exitCalls = 0;
      WorkspacePage.debugOnAndroidSystemPop = () => exitCalls++;
      addTearDown(() => WorkspacePage.debugOnAndroidSystemPop = null);

      final workspace = PagesWorkspace(PagesApi({}), sessions: [makeWorkspaceSession('s1', '防误退测试会话', age: 5)]);
      final prefs = Prefs.memory({'lastSession': 's1'});

      await tester.pumpWidget(_app(WorkspacePage(workspace: workspace, prefs: prefs)));
      await settle(tester);

      // 1. 抽屜打開時按返回：一次關閉抽屜，不彈防誤退提示，也不退出。
      await tester.tap(find.bySemanticsLabel('查看会话'));
      await settle(tester);
      expect(isDrawerOpen(tester), isTrue);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(isDrawerOpen(tester), isFalse);
      expect(find.text('再按一次退出应用'), findsNothing);
      expect(exitCalls, 0);

      // 2. 二級頁（右側欄）打開時按返回：一次關閉二級頁，不彈防誤退提示，也不退出。
      await tester.tap(find.bySemanticsLabel('打开右侧栏（详情、改动、文件、Git、终端）'));
      await settle(tester);
      expect(find.byType(Inspector), findsOneWidget);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(Inspector), findsNothing);
      expect(find.text('再按一次退出应用'), findsNothing);
      expect(exitCalls, 0);

      // 3. 乾淨根工作區第 1 次按返回：彈出「再按一次退出应用」，不退出。
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.text('再按一次退出应用'), findsOneWidget);
      expect(exitCalls, 0);

      // 4. 超過 2 秒後再按返回：重新計時提示，仍不退出。
      await tester.pump(const Duration(seconds: 3));
      expect(exitCalls, 0);
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.text('再按一次退出应用'), findsOneWidget);
      expect(exitCalls, 0);

      // 5. 2 秒內（600ms 後）再次按返回：立即觸發系統退出！
      await tester.pump(const Duration(milliseconds: 600));
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(exitCalls, 1);
      expect(find.text('再按一次退出应用'), findsNothing);

      await unmountWorkspace(tester);
    });
  });
}
