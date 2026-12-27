// Mac 版視窗頂端融入主題（紅黃綠嵌進頂列並垂直置中、全螢幕收回、頂列空白處拖動與依系統連按速度雙擊、主題深淺底色同步、窄視窗 < 768 排法、
// 網頁與 iPad 團隊頁及窄視窗滑鼠側欄滑動不受影響）元件測試。
// 需要輸出模擬截圖時傳入 `--dart-define=TAP_MAC_SHOTS=<輸出目錄>`。
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/inspector.dart' show clearInspectorViews;
import 'package:tap_code/logic/tabs.dart' show TabState;
import 'package:tap_code/logic/team.dart' show TeamSummary;
import 'package:tap_code/pages/login.dart';
import 'package:tap_code/pages/palette.dart';
import 'package:tap_code/pages/session/topbar.dart' show MenuButton;
import 'package:tap_code/pages/session_tabs.dart';
import 'package:tap_code/pages/sidebar.dart' show DeskIconButton, Sidebar;
import 'package:tap_code/pages/sidebar_rail.dart' show SidebarRail;
import 'package:tap_code/pages/team/team_page.dart';
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/platform/window_chrome.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart' show BrandIcon, MascotView;
import 'package:tap_code/ui/page_sheet.dart';
import 'package:tap_code/ui/swipe_item.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';

const _shotsDir = String.fromEnvironment('TAP_MAC_SHOTS');

class _MockNativeWindowChrome {
  _MockNativeWindowChrome({
    this.leading = 70.0,
    this.height = 46.0,
    this.centerY = 23.0,
    this.fullScreen = false,
    this.doubleClickIntervalMs = 500,
  });

  double leading;
  double height;
  double centerY;
  bool fullScreen;
  int doubleClickIntervalMs;

  int stateCalls = 0;
  int dragCalls = 0;
  int doubleClickCalls = 0;
  final appearances = <({bool dark, int color, double? centerY})>[];

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(WindowChrome.channel, (
      call,
    ) async {
      switch (call.method) {
        case 'state':
          stateCalls++;
          return <String, Object?>{
            'leading': fullScreen ? 0.0 : leading,
            'height': fullScreen ? 0.0 : height,
            'centerY': fullScreen ? 0.0 : centerY,
            'fullScreen': fullScreen,
            'doubleClickIntervalMs': doubleClickIntervalMs,
          };
        case 'startDrag':
          dragCalls++;
          return null;
        case 'doubleClick':
          doubleClickCalls++;
          return null;
        case 'appearance':
          final args = (call.arguments as Map<Object?, Object?>?) ?? const {};
          final nextCenter = (args['centerY'] as num?)?.toDouble();
          if (nextCenter != null && nextCenter > 0) {
            centerY = nextCenter;
            height = (nextCenter * 2.0).ceilToDouble();
          }
          appearances.add((
            dark: args['dark'] == true,
            color: (args['color'] as num?)?.toInt() ?? 0,
            centerY: nextCenter,
          ));
          return null;
        default:
          return null;
      }
    });
  }

  void uninstall() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      WindowChrome.channel,
      null,
    );
  }

  /// 模擬原生視窗進出全螢幕、按鈕區域或系統連按速度變化時主動推送 `changed`。
  Future<void> pushChanged({
    required double nextLeading,
    required double nextHeight,
    double? nextCenterY,
    required bool nextFullScreen,
    int? nextDoubleClickIntervalMs,
  }) async {
    leading = nextLeading;
    height = nextHeight;
    centerY = nextCenterY ?? (nextHeight > 0 ? nextHeight / 2.0 : 0.0);
    fullScreen = nextFullScreen;
    if (nextDoubleClickIntervalMs != null) {
      doubleClickIntervalMs = nextDoubleClickIntervalMs;
    }
    final codec = const StandardMethodCodec();
    final data = codec.encodeMethodCall(
      MethodCall('changed', <String, Object?>{
        'leading': nextFullScreen ? 0.0 : leading,
        'height': nextFullScreen ? 0.0 : height,
        'centerY': nextFullScreen ? 0.0 : centerY,
        'fullScreen': nextFullScreen,
        'doubleClickIntervalMs': doubleClickIntervalMs,
      }),
    );
    final completer = CompleterCompat();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      WindowChrome.channel.name,
      data,
      (_) => completer.done(),
    );
  }
}

class CompleterCompat {
  bool completed = false;
  void done() => completed = true;
}

PagesWorkspace _buildWorkspace({Map<String, Object?>? teamJson}) {
  final sessions = <Session>[
    pagesSession('s1', {
      'name': '重构窗口顶栏布局',
      'agent': 'claude',
      'cli': {'state': 'working', 'step': '编辑 MainFlutterWindow.swift', 'at': pagesNow - 15000},
    }),
    pagesSession('s2', {
      'name': '检查侧栏收起与全屏状态',
      'agent': 'codex',
      'cli': {'state': 'idle', 'at': pagesNow - 40000},
    }),
    pagesSession('s3', {'name': '终端构建日志', 'agent': 'shell'}),
  ];
  final api = PagesApi({
    'GET /sessions/s1/transcript': (_, _) => {
      'items': [
        {'kind': 'user', 'id': 'u1', 'text': '把 Mac 版的红黄绿窗口按钮嵌进顶列，全屏时收回预留宽度。', 'at': pagesNow - 50000},
        {
          'kind': 'assistant',
          'id': 'a1',
          'text': '已启用透明标题栏与全尺寸内容视图，按原生回报的按钮区域在左侧栏顶列或标签列左端让出位置并垂直置中。',
          'at': pagesNow - 20000,
        },
      ],
      'more': false,
    },
    'GET /sessions/s2/transcript': (_, _) => {'items': const <Object?>[], 'more': false},
    'GET /sessions/s1/git': (_, _) => {'repo': true, 'branch': 'team/mac-titlebar', 'files': const <Object?>[]},
    'GET /sessions/s2/git': (_, _) => {'repo': true, 'branch': 'team/mac-titlebar', 'files': const <Object?>[]},
    'GET /sessions/s3/git': (_, _) => {'repo': true, 'branch': 'team/mac-titlebar', 'files': const <Object?>[]},
    'GET /projects/p1/git': (_, _) => {'repo': true, 'branch': 'team/mac-titlebar', 'files': const <Object?>[]},
    'GET /history': (_, _) => {'items': const <Object?>[]},
    'GET /teams': (_, _) => {
      'teams': [?teamJson],
    },
    if (teamJson != null) 'GET /teams/${teamJson['id']}': (_, _) => teamJson,
    'POST /sessions/s1/pin': (_, _) => {'ok': true},
    'POST /sessions/s1/hide': (_, _) => {'ok': true},
  });
  final ws = PagesWorkspace(api, sessions: sessions);
  if (teamJson != null) {
    ws.space.teams = [TeamSummary.fromJson(teamJson)];
  }
  return ws;
}

/// 模擬截圖上疊加的 macOS 原生紅黃綠示意圓點（依 `metrics.centerY` 繪製於垂直中心，僅在繪製模擬截圖且有紅黃綠時顯示）。
class _SimulatedTrafficLights extends StatelessWidget {
  const _SimulatedTrafficLights();

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: WindowChrome.instance,
    builder: (context, _) {
      final metrics = WindowChrome.instance.metrics;
      if (!metrics.hasTrafficLights) return const SizedBox.shrink();
      const colors = [Color(0xffff5f57), Color(0xfffebc2e), Color(0xff28c840)];
      const borders = [Color(0xffe0443e), Color(0xffdea123), Color(0xff1aab29)];
      final dotTop = (metrics.centerY > 0 ? metrics.centerY : metrics.height / 2.0) - 6.0;
      return IgnorePointer(
        child: ExcludeSemantics(
          child: SizedBox(
            width: metrics.leading,
            height: metrics.height,
            child: Stack(
              children: [
                for (var i = 0; i < 3; i++)
                  Positioned(
                    left: 8.0 + i * 20.0,
                    top: dotTop,
                    child: Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        color: colors[i],
                        shape: BoxShape.circle,
                        border: Border.all(color: borders[i], width: 0.5),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

Widget _buildHost({
  required GlobalKey shotKey,
  required PagesWorkspace workspace,
  required Prefs prefs,
  required Brightness brightness,
  int? uiSize,
  bool touch = false,
  bool showSimulatedDots = false,
}) => RepaintBoundary(
  key: shotKey,
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: Stack(
      fit: StackFit.expand,
      children: [
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans, brightness: brightness),
          builder: (context, child) => UiScale(
            touch: touch,
            size: uiSize,
            child: ViewPrefs.from(
              prefs,
              touch: touch,
              child: TapThemeScope(
                brightness: brightness,
                child: WindowChromeScope(child: child!),
              ),
            ),
          ),
          home: WorkspacePage(workspace: workspace, prefs: prefs),
        ),
        if (showSimulatedDots) const Positioned(top: 0, left: 0, child: _SimulatedTrafficLights()),
      ],
    ),
  ),
);

Future<void> _saveShotIfRequested(WidgetTester tester, GlobalKey shotKey, String name) async {
  if (_shotsDir.isEmpty) return;
  await tester.pump(const Duration(milliseconds: 50));
  final boundary = shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2.0);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final dir = Directory(_shotsDir);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    await File('${dir.path}/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
  });
}

var _nextTestPointer = 100;

Future<void> _pointerDrag(
  WidgetTester tester,
  Offset from,
  Offset delta, {
  PointerDeviceKind kind = PointerDeviceKind.mouse,
  int buttons = kPrimaryButton,
  int steps = 6,
}) async {
  final p = TestPointer(_nextTestPointer++, kind, null, buttons);
  var t = const Duration(milliseconds: 10);
  if (kind == PointerDeviceKind.mouse) {
    await tester.sendEventToBinding(p.addPointer(location: from, timeStamp: t));
  }
  await tester.sendEventToBinding(p.down(from, timeStamp: t));
  await tester.pump(const Duration(milliseconds: 16));
  for (var i = 1; i <= steps; i++) {
    t += const Duration(milliseconds: 16);
    final at = Offset(from.dx + delta.dx * i / steps, from.dy + delta.dy * i / steps);
    await tester.sendEventToBinding(p.move(at, timeStamp: t));
    await tester.pump(const Duration(milliseconds: 16));
  }
  t += const Duration(milliseconds: 16);
  await tester.sendEventToBinding(p.up(timeStamp: t));
  if (kind == PointerDeviceKind.mouse) {
    await tester.sendEventToBinding(p.removePointer(timeStamp: t));
  }
  await tester.pump();
}

Future<void> _pointerDoubleClick(
  WidgetTester tester,
  Offset at, {
  Duration startTime = const Duration(milliseconds: 100),
  Duration gap = const Duration(milliseconds: 60),
  PointerDeviceKind kind = PointerDeviceKind.mouse,
  int buttons = kPrimaryButton,
  int? pointer,
}) async {
  final p = TestPointer(pointer ?? _nextTestPointer++, kind, null, buttons);
  var t = startTime;
  if (kind == PointerDeviceKind.mouse) {
    await tester.sendEventToBinding(p.addPointer(location: at, timeStamp: t));
  }
  await tester.sendEventToBinding(p.down(at, timeStamp: t));
  t += const Duration(milliseconds: 20);
  await tester.pump(const Duration(milliseconds: 20));
  await tester.sendEventToBinding(p.up(timeStamp: t));
  t += gap;
  await tester.pump(gap);
  await tester.sendEventToBinding(p.down(at, timeStamp: t));
  t += const Duration(milliseconds: 20);
  await tester.pump(const Duration(milliseconds: 20));
  await tester.sendEventToBinding(p.up(timeStamp: t));
  if (kind == PointerDeviceKind.mouse) {
    await tester.sendEventToBinding(p.removePointer(timeStamp: t));
  }
  await tester.pump();
}

Future<void> _pumpSettleFrames(WidgetTester tester, [int frames = 14]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 32));
  }
}

Future<void> _cleanUnmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 11));
  WindowChrome.instance.resetForTest();
  debugDefaultTargetPlatformOverride = null;
}

void main() {
  setUp(clearInspectorViews);
  tearDown(() {
    clearInspectorViews();
    WindowChrome.instance.resetForTest();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('電腦版：有紅黃綠時側欄展開與收起精確讓位且垂直置中，全螢幕收回，並於 post-frame 同步深淺底色', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final mock = _MockNativeWindowChrome(leading: 70.0, height: 46.0, centerY: 23.0, fullScreen: false)..install();
    addTearDown(mock.uninstall);
    await WindowChrome.instance.initialize();
    expect(mock.stateCalls, 1);

    final workspace = _buildWorkspace();
    addTearDown(workspace.dispose);
    final prefs = Prefs.memory()
      ..sidebar = true
      ..tabs = const TabState(['s1', 's2', 's3']);
    final shotKey = GlobalKey();

    // 1. 淺色、側欄展開、有紅黃綠區域。
    await tester.pumpWidget(
      _buildHost(
        shotKey: shotKey,
        workspace: workspace,
        prefs: prefs,
        brightness: Brightness.light,
        showSimulatedDots: _shotsDir.isNotEmpty,
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));

    // 主題同步為淺色與對應底色，並附帶目標垂直中心 23.0pt。
    expect(mock.appearances, isNotEmpty);
    expect(mock.appearances.last.dark, isFalse);
    expect(mock.appearances.last.centerY, closeTo(23.0, 0.2));

    // 收起側欄按鈕位於紅黃綠右方 x = 70.0，且垂直中心與紅黃綠（23.0pt）對齊（差距 <= 2pt）。
    final collapseToggle = find.bySemanticsLabel('收起侧栏');
    expect(collapseToggle, findsOneWidget);
    final collapseRect = tester.getRect(collapseToggle);
    expect(collapseRect.left, closeTo(70.0, 0.5));
    expect((collapseRect.center.dy - WindowChrome.instance.metrics.centerY).abs(), lessThanOrEqualTo(2.0));

    final brandMark = find.byType(MascotView).evaluate().isNotEmpty
        ? find.byType(MascotView).first
        : find.byType(BrandIcon).first;
    final brandRect = tester.getRect(brandMark);
    expect(brandRect.left, closeTo(110.0, 0.5));
    expect((brandRect.center.dy - WindowChrome.instance.metrics.centerY).abs(), lessThanOrEqualTo(2.0));

    // 側欄展開時，右側標籤列緊接側欄右緣（272.0），第一個標籤在 272 + 16 = 288.0（留給頁面左上角的圓角），中心亦與紅黃綠對齊。
    final firstTab = find.descendant(of: find.byType(SessionTabs), matching: find.bySemanticsLabel('重构窗口顶栏布局'));
    expect(firstTab, findsOneWidget);
    final firstTabOpenRect = tester.getRect(firstTab);
    expect(firstTabOpenRect.left, closeTo(288.0, 1.5));
    expect((firstTabOpenRect.center.dy - WindowChrome.instance.metrics.centerY).abs(), lessThanOrEqualTo(2.0));

    final openNewQuickTop = tester
        .getRect(find.descendant(of: find.byType(Sidebar), matching: find.bySemanticsLabel('新会话')))
        .top;

    await _saveShotIfRequested(tester, shotKey, 'mac-titlebar-open-light');

    // 2. 切換深色、側欄展開、有紅黃綠區域。
    await tester.pumpWidget(
      _buildHost(
        shotKey: shotKey,
        workspace: workspace,
        prefs: prefs,
        brightness: Brightness.dark,
        showSimulatedDots: _shotsDir.isNotEmpty,
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(mock.appearances.last.dark, isTrue);
    await _saveShotIfRequested(tester, shotKey, 'mac-titlebar-open-dark');

    // 3. 收起側欄（有紅黃綠區域）：紅黃綠與展開側欄鍵位於標籤列左端且垂直置中，快捷圖示高度與展開時一致不跳動。
    prefs.sidebar = false;
    await tester.pump(const Duration(milliseconds: 100));

    final expandToggle = find.bySemanticsLabel(RegExp('^展开侧栏'));
    expect(expandToggle, findsOneWidget);
    final expandRect = tester.getRect(expandToggle);
    expect(expandRect.left, closeTo(70.0, 0.5));
    expect((expandRect.center.dy - WindowChrome.instance.metrics.centerY).abs(), lessThanOrEqualTo(2.0));

    final railNewQuickTop = tester
        .getRect(find.descendant(of: find.byType(SidebarRail), matching: find.bySemanticsLabel('新会话')))
        .top;
    expect(railNewQuickTop, closeTo(openNewQuickTop, 0.5));

    // 展開側欄按鈕寬 32（70..102），SessionTabs 左留白 16，第一個標籤左緣在 118.0，與按鈕不重疊且垂直置中。
    final firstTabCollapsedRect = tester.getRect(firstTab);
    expect(firstTabCollapsedRect.left, gtOrEq(expandRect.right + 6.0));
    expect(firstTabCollapsedRect.left, closeTo(118.0, 1.5));
    expect((firstTabCollapsedRect.center.dy - WindowChrome.instance.metrics.centerY).abs(), lessThanOrEqualTo(2.0));

    await _saveShotIfRequested(tester, shotKey, 'mac-titlebar-collapsed-dark');

    // 淺色側欄收起截圖。
    await tester.pumpWidget(
      _buildHost(
        shotKey: shotKey,
        workspace: workspace,
        prefs: prefs,
        brightness: Brightness.light,
        showSimulatedDots: _shotsDir.isNotEmpty,
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await _saveShotIfRequested(tester, shotKey, 'mac-titlebar-collapsed-light');

    // 4. 原生推送進入全螢幕（fullScreen: true）：預留寬度收回為 0。
    await mock.pushChanged(nextLeading: 0.0, nextHeight: 0.0, nextFullScreen: true);
    await tester.pump(const Duration(milliseconds: 100));

    expect(tester.getRect(expandToggle).left, closeTo(8.0, 0.5));
    expect(tester.getRect(firstTab).left, closeTo(64.0, 1.5));

    prefs.sidebar = true;
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getRect(find.bySemanticsLabel('收起侧栏')).left, closeTo(8.0, 0.5));
    final fsBrand = find.byType(MascotView).evaluate().isNotEmpty
        ? find.byType(MascotView).first
        : find.byType(BrandIcon).first;
    expect(tester.getRect(fsBrand).left, closeTo(48.0, 0.5));
    await _saveShotIfRequested(tester, shotKey, 'mac-titlebar-fullscreen-light');

    await tester.pumpWidget(
      _buildHost(
        shotKey: shotKey,
        workspace: workspace,
        prefs: prefs,
        brightness: Brightness.dark,
        showSimulatedDots: _shotsDir.isNotEmpty,
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await _saveShotIfRequested(tester, shotKey, 'mac-titlebar-fullscreen-dark');

    // 5. 退出全螢幕：自動恢復紅黃綠避讓。
    await mock.pushChanged(nextLeading: 70.0, nextHeight: 46.0, nextCenterY: 23.0, nextFullScreen: false);
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getRect(find.bySemanticsLabel('收起侧栏')).left, closeTo(70.0, 0.5));

    await _cleanUnmount(tester);
  });

  testWidgets('頂列空白處支援左鍵拖動、依系統連按速度雙擊，右鍵與觸控不誤觸，點擊或拖動按鈕與標籤不受影響', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final mock = _MockNativeWindowChrome(
      leading: 70.0,
      height: 46.0,
      centerY: 23.0,
      fullScreen: false,
      doubleClickIntervalMs: 600,
    )..install();
    addTearDown(mock.uninstall);
    await WindowChrome.instance.initialize();

    final workspace = _buildWorkspace();
    addTearDown(workspace.dispose);
    final prefs = Prefs.memory()
      ..sidebar = true
      ..tabs = const TabState(['s1', 's2']);
    final shotKey = GlobalKey();

    await tester.pumpWidget(
      _buildHost(shotKey: shotKey, workspace: workspace, prefs: prefs, brightness: Brightness.dark),
    );
    await tester.pump(const Duration(milliseconds: 100));

    // 1. 左側欄頂列空白處（x = 220, y = 23）左鍵拖動與快速雙擊。
    await _pointerDrag(tester, const Offset(220, 23), const Offset(24, 10));
    expect(mock.dragCalls, 1);
    expect(mock.doubleClickCalls, 0);

    await _pointerDoubleClick(tester, const Offset(220, 23), startTime: const Duration(milliseconds: 100));
    expect(mock.doubleClickCalls, 1);

    // 2. 系統連按速度為 600ms 時，間隔 450ms 的慢速雙擊仍觸發縮放；間隔 650ms 超過上限則不觸發。
    await _pointerDoubleClick(
      tester,
      const Offset(960, 23),
      startTime: const Duration(milliseconds: 1000),
      gap: const Duration(milliseconds: 450),
    );
    expect(mock.doubleClickCalls, 2);

    await _pointerDoubleClick(
      tester,
      const Offset(960, 23),
      startTime: const Duration(milliseconds: 2500),
      gap: const Duration(milliseconds: 650),
    );
    expect(mock.doubleClickCalls, 2);

    // 3. 右鍵與觸控在頂列空白處拖動或雙擊，均不觸發視窗拖動或雙擊。
    await _pointerDrag(tester, const Offset(960, 23), const Offset(30, 8), buttons: kSecondaryButton);
    await _pointerDoubleClick(
      tester,
      const Offset(960, 23),
      startTime: const Duration(milliseconds: 4000),
      buttons: kSecondaryButton,
    );
    await _pointerDrag(tester, const Offset(960, 23), const Offset(30, 8), kind: PointerDeviceKind.touch);
    await _pointerDoubleClick(
      tester,
      const Offset(960, 23),
      startTime: const Duration(milliseconds: 5000),
      kind: PointerDeviceKind.touch,
      pointer: 91,
    );
    expect(mock.dragCalls, 1);
    expect(mock.doubleClickCalls, 2);

    // 4. 在分頁標籤上雙擊或拖動排序：只切換／移動分頁，不觸發視窗拖動或雙擊。
    final secondTab = find.descendant(of: find.byType(SessionTabs), matching: find.bySemanticsLabel('检查侧栏收起与全屏状态'));
    final tabCenter = tester.getCenter(secondTab);
    await _pointerDoubleClick(tester, tabCenter, startTime: const Duration(milliseconds: 6000));
    expect(mock.doubleClickCalls, 2);
    expect(mock.dragCalls, 1);

    await _pointerDrag(tester, tabCenter, const Offset(-120, 0));
    expect(mock.dragCalls, 1);

    // 5. 拖動視窗後立刻點擊「收起侧栏」按鈕：第一下即正常收起側欄，指標狀態不殘留。
    await _pointerDrag(tester, const Offset(220, 23), const Offset(18, 6));
    expect(mock.dragCalls, 2);
    final collapseCenter = tester.getCenter(find.bySemanticsLabel('收起侧栏'));
    await tester.tapAt(collapseCenter);
    await tester.pump(const Duration(milliseconds: 100));
    expect(prefs.sidebar, isFalse);
    expect(mock.dragCalls, 2);
    expect(mock.doubleClickCalls, 2);

    await _cleanUnmount(tester);
  });

  testWidgets('調整介面字號縮放時，紅黃綠實體螢幕讓位點數維持精確且同步更新目標中心', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final mock = _MockNativeWindowChrome(leading: 70.0, height: 46.0, centerY: 23.0, fullScreen: false)..install();
    addTearDown(mock.uninstall);
    await WindowChrome.instance.initialize();

    final workspace = _buildWorkspace();
    addTearDown(workspace.dispose);
    final prefs = Prefs.memory()..sidebar = true;
    final shotKey = GlobalKey();

    for (final uiSize in [12, 14, 16]) {
      await tester.pumpWidget(
        _buildHost(shotKey: shotKey, workspace: workspace, prefs: prefs, brightness: Brightness.dark, uiSize: uiSize),
      );
      await tester.pump(const Duration(milliseconds: 80));
      final toggleRect = tester.getRect(find.bySemanticsLabel('收起侧栏'));
      expect(toggleRect.left, closeTo(70.0, 0.5), reason: 'uiSize=$uiSize 時螢幕座標仍須精確對齊 70.0pt');
      expect(
        (toggleRect.center.dy - mock.centerY).abs(),
        lessThanOrEqualTo(1.0),
        reason: 'uiSize=$uiSize 時紅黃綠目標中心須跟著與收起鍵垂直置中',
      );
    }

    await _cleanUnmount(tester);
  });

  testWidgets('窄視窗（寬度 < 768 切換為手機排法）：頂欄選單鍵、展開抽屜（含滑鼠右滑動作與示範）、推入頁與命令面板均避讓並置中', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    tester.view.physicalSize = const Size(740, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final mock = _MockNativeWindowChrome(leading: 70.0, height: 46.0, centerY: 23.0, fullScreen: false)..install();
    addTearDown(mock.uninstall);
    await WindowChrome.instance.initialize();

    final workspace = _buildWorkspace();
    addTearDown(workspace.dispose);
    final prefs = Prefs.memory()
      ..lastSession = 's1'
      ..swipeHinted = false;
    final shotKey = GlobalKey();

    await tester.pumpWidget(
      _buildHost(
        shotKey: shotKey,
        workspace: workspace,
        prefs: prefs,
        brightness: Brightness.dark,
        showSimulatedDots: _shotsDir.isNotEmpty,
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));

    // 1. 窄視窗手機排法：會話頂欄左上角 MenuButton 讓到 x = 70.0，且垂直中心與紅黃綠差距 <= 2pt。
    expect(find.byType(DeskIconButton), findsNothing);
    final menuBtn = find.byType(MenuButton);
    expect(menuBtn, findsOneWidget);
    final menuRect = tester.getRect(menuBtn);
    expect(menuRect.left, closeTo(70.0, 0.5));
    expect((menuRect.center.dy - WindowChrome.instance.metrics.centerY).abs(), lessThanOrEqualTo(2.0));

    // 頂欄中間標題／空白區可拖動視窗。
    await _pointerDrag(tester, const Offset(360, 23), const Offset(20, 6));
    expect(mock.dragCalls, 1);

    await _saveShotIfRequested(tester, shotKey, 'mac-titlebar-narrow-dark');

    // 窄視窗淺色截圖。
    await tester.pumpWidget(
      _buildHost(
        shotKey: shotKey,
        workspace: workspace,
        prefs: prefs,
        brightness: Brightness.light,
        showSimulatedDots: _shotsDir.isNotEmpty,
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await _saveShotIfRequested(tester, shotKey, 'mac-titlebar-narrow-light');

    // 2. 點開左側會話抽屜：抽屜頂欄品牌圖示讓開紅黃綠（left = 70.0）且垂直置中（差距 <= 2pt）。
    await tester.tap(find.byType(MenuButton));
    await _pumpSettleFrames(tester);
    final drawerMascots = find.descendant(of: find.byType(Sidebar), matching: find.byType(MascotView));
    final drawerBrand = drawerMascots.evaluate().isNotEmpty
        ? drawerMascots.first
        : find.descendant(of: find.byType(Sidebar), matching: find.byType(BrandIcon)).first;
    final drawerBrandRect = tester.getRect(drawerBrand);
    expect(drawerBrandRect.left, closeTo(70.0, 0.5));
    expect((drawerBrandRect.center.dy - WindowChrome.instance.metrics.centerY).abs(), lessThanOrEqualTo(2.0));
    await _saveShotIfRequested(tester, shotKey, 'mac-titlebar-narrow-drawer-light');

    // 首次打開抽屜 0.7 秒後自動播放右滑示範，且矮單行列不發生溢位；亦可用滑鼠往右拖出「置顶」動作。
    await tester.pump(const Duration(milliseconds: 800));
    expect(prefs.swipeHinted, isTrue);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(milliseconds: 1900));

    final singleLineRow = find.descendant(of: find.byType(Sidebar), matching: find.text('终端构建日志'));
    expect(singleLineRow, findsOneWidget);
    await _pointerDrag(tester, tester.getCenter(singleLineRow), const Offset(150, 0));
    await _pumpSettleFrames(tester, 8);
    expect(tester.takeException(), isNull);
    expect(find.descendant(of: find.byType(SwipeItem), matching: find.bySemanticsLabel('置顶')), findsOneWidget);

    // 關閉抽屜。
    await tester.tap(find.descendant(of: find.byType(Sidebar), matching: find.bySemanticsLabel('关闭会话列表')));
    await _pumpSettleFrames(tester);

    // 3. 窄視窗推入全螢幕頁面（showPageSheet）：左上角「返回」按鈕與標題讓開紅黃綠（left >= 70.0）且垂直置中（差距 <= 2pt）。
    final navContext = tester.element(find.byType(WorkspacePage));
    unawaited(
      showPageSheet<void>(
        navContext,
        title: '设置',
        builder: (_) => const Center(child: Text('测试内容')),
      ),
    );
    await _pumpSettleFrames(tester);
    final backBtn = find.bySemanticsLabel('返回');
    expect(backBtn, findsOneWidget);
    final backRect = tester.getRect(backBtn);
    expect(backRect.left, gtOrEq(70.0 - 0.5));
    expect(
      (backRect.center.dy - WindowChrome.instance.metrics.centerY).abs(),
      lessThanOrEqualTo(2.0),
      reason: 'Mac 窄視窗推入頁返回鍵須與紅黃綠垂直置中',
    );
    final sheetTitle = find.text('设置');
    expect(sheetTitle, findsOneWidget);
    expect(
      (tester.getRect(sheetTitle).center.dy - WindowChrome.instance.metrics.centerY).abs(),
      lessThanOrEqualTo(2.0),
      reason: 'Mac 窄視窗推入頁標題須與紅黃綠垂直置中',
    );
    Navigator.of(navContext).pop();
    await _pumpSettleFrames(tester);

    // 3b. 窄視窗手機排法的右側欄（_SheetHead）：分頁列讓開紅黃綠（left >= 70.0）且分頁與關閉鍵均垂直置中（差距 <= 2pt）。
    final openInspector = find.bySemanticsLabel('打开右侧栏（详情、改动、文件、Git、终端）');
    expect(openInspector, findsOneWidget);
    await tester.tap(openInspector);
    await _pumpSettleFrames(tester);
    final inspectorTab = find.text('详情');
    expect(inspectorTab, findsOneWidget);
    final inspectorTabRect = tester.getRect(inspectorTab);
    expect(inspectorTabRect.left, gtOrEq(70.0 - 0.5));
    expect(
      (inspectorTabRect.center.dy - WindowChrome.instance.metrics.centerY).abs(),
      lessThanOrEqualTo(2.0),
      reason: 'Mac 窄視窗右側欄分頁列須與紅黃綠垂直置中',
    );
    final inspectorClose = find.bySemanticsLabel('关闭');
    expect(inspectorClose, findsOneWidget);
    expect(
      (tester.getRect(inspectorClose).center.dy - WindowChrome.instance.metrics.centerY).abs(),
      lessThanOrEqualTo(2.0),
      reason: 'Mac 窄視窗右側欄關閉鍵須與紅黃綠垂直置中',
    );
    await tester.tap(inspectorClose);
    await _pumpSettleFrames(tester);

    // 4. 窄視窗打開命令面板（Palette）：面板頂部停在紅黃綠高度（46.0）下方，不遮擋紅黃綠。
    unawaited(
      showPalette(
        navContext,
        items: [PaletteItem(id: 'new', label: '新建会话', run: () {})],
      ),
    );
    await _pumpSettleFrames(tester);
    final paletteRow = find.text('新建会话');
    expect(paletteRow, findsOneWidget);
    expect(tester.getRect(paletteRow).top, gtOrEq(46.0));
    Navigator.of(navContext).pop();
    await _pumpSettleFrames(tester);

    await _cleanUnmount(tester);
  });

  testWidgets('登入頁：頂端空白處可拖動視窗，矮視窗捲動到頂端時不遮擋卡片控件點擊與滾輪捲動', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    tester.view.physicalSize = const Size(960, 420);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final mock = _MockNativeWindowChrome(leading: 70.0, height: 46.0, centerY: 23.0, fullScreen: false)..install();
    addTearDown(mock.uninstall);
    await WindowChrome.instance.initialize();

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.dark),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(
            brightness: Brightness.dark,
            child: WindowChromeScope(child: child!),
          ),
        ),
        home: LoginPage(onConnect: (_, _) {}),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));

    // 頂端左側卡片以外的空白處（x = 80, y = 20）可拖動視窗，亦可用滾輪向下捲動頁面。
    await _pointerDrag(tester, const Offset(80, 20), const Offset(20, 8));
    expect(mock.dragCalls, 1);

    final scrollPointer = TestPointer(1, PointerDeviceKind.mouse);
    scrollPointer.hover(const Offset(480, 20));
    await tester.sendEventToBinding(scrollPointer.scroll(const Offset(0, 220)));
    await tester.pump(const Duration(milliseconds: 100));

    // 捲動後位於視窗頂端帶內的卡片控件（如「用配对码登录」或輸入框）不被拖動層擋住。
    final scrollState = tester.state<ScrollableState>(find.byType(Scrollable).first);
    expect(scrollState.position.pixels, greaterThan(0));

    final pairBtn = find.text('用配对码登录');
    await tester.ensureVisible(pairBtn);
    await tester.pump();
    // 再往上捲使按鈕落在頂端 0..38 區域附近，確認仍可點擊切換模式。
    final btnTop = tester.getRect(pairBtn).top;
    if (btnTop > 16) {
      scrollState.position.jumpTo(
        (scrollState.position.pixels + btnTop - 12).clamp(0.0, scrollState.position.maxScrollExtent),
      );
      await tester.pump();
    }
    await tester.tap(pairBtn);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('改用访问凭据登录'), findsOneWidget);
    expect(mock.dragCalls, 1);

    await _cleanUnmount(tester);
  });

  testWidgets('iPad（iOS 寬版觸控）與非 macOS：團隊頁標籤列不套 TabRow 底色與底線，窄視窗滑鼠側欄保留右滑動作', (tester) async {
    final teamJson = <String, Object?>{
      'id': 't1',
      'name': '顶栏回归组',
      'projectId': 'p1',
      'status': 'active',
      'lastSeq': 1,
      'members': [
        {'sessionId': 'pending:a', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'standby'},
      ],
      'tasks': const <Object?>[],
      'events': [
        {
          'seq': 1,
          'teamId': 't1',
          'kind': 'system',
          'createdAt': pagesNow - 5000,
          'payload': {'text': '已创建团队'},
        },
      ],
    };

    // 1. iPad（TargetPlatform.iOS，寬度 1024 >= 768，觸控，開著分頁標籤的團隊頁）：不包 TabRow，不呼叫視窗通道。
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    tester.view.physicalSize = const Size(1024, 768);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final mock = _MockNativeWindowChrome(leading: 70.0, height: 46.0, centerY: 23.0, fullScreen: false)..install();
    addTearDown(mock.uninstall);
    await WindowChrome.instance.initialize();
    expect(mock.stateCalls, 0);

    final iosWorkspace = _buildWorkspace(teamJson: teamJson);
    addTearDown(iosWorkspace.dispose);
    final iosPrefs = Prefs.memory()
      ..sidebar = true
      ..tabs = const TabState(['s1', 's2']);
    final shotKey = GlobalKey();

    await tester.pumpWidget(
      _buildHost(shotKey: shotKey, workspace: iosWorkspace, prefs: iosPrefs, brightness: Brightness.light, touch: true),
    );
    await tester.pump(const Duration(milliseconds: 200));

    await tester.tap(find.bySemanticsLabel(RegExp('^团队 顶栏回归组')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byType(TeamScreen), findsOneWidget);
    expect(find.descendant(of: find.byType(TeamScreen), matching: find.byType(SessionTabs)), findsOneWidget);
    expect(find.descendant(of: find.byType(TeamScreen), matching: find.byType(TabRow)), findsNothing);
    expect(mock.appearances, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 11));

    // 2. macOS 原生寬版團隊頁、側欄收起：仍不包 TabRow，但 SessionTabs 左端讓出紅黃綠與展開鍵，且空白處可拖動。
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    tester.view.physicalSize = const Size(1280, 860);
    await WindowChrome.instance.initialize();

    final macTeamWorkspace = _buildWorkspace(teamJson: teamJson);
    addTearDown(macTeamWorkspace.dispose);
    final macTeamPrefs = Prefs.memory()
      ..sidebar = true
      ..tabs = const TabState(['s1', 's2']);

    await tester.pumpWidget(
      _buildHost(shotKey: shotKey, workspace: macTeamWorkspace, prefs: macTeamPrefs, brightness: Brightness.dark),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.bySemanticsLabel(RegExp('^团队 顶栏回归组')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(TeamScreen), findsOneWidget);
    expect(find.descendant(of: find.byType(TeamScreen), matching: find.byType(TabRow)), findsNothing);

    macTeamPrefs.sidebar = false;
    await tester.pump(const Duration(milliseconds: 100));
    final expandRect = tester.getRect(find.bySemanticsLabel(RegExp('^展开侧栏')));
    final teamFirstTab = find.descendant(of: find.byType(TeamScreen), matching: find.bySemanticsLabel('重构窗口顶栏布局'));
    expect(tester.getRect(teamFirstTab).left, gtOrEq(expandRect.right + 6.0));
    await _pointerDrag(tester, const Offset(960, 20), const Offset(25, 6));
    expect(mock.dragCalls, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 11));
    WindowChrome.instance.resetForTest();

    // 3. 非 macOS（模擬網頁／其他桌面平台）窄視窗（< 768）滑鼠操作：會話欄仍能播放首次示範並用滑鼠往右拖出動作。
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    tester.view.physicalSize = const Size(740, 844);

    final webLikeWorkspace = _buildWorkspace();
    addTearDown(webLikeWorkspace.dispose);
    final webLikePrefs = Prefs.memory()
      ..lastSession = 's1'
      ..swipeHinted = false;

    await tester.pumpWidget(
      _buildHost(
        shotKey: shotKey,
        workspace: webLikeWorkspace,
        prefs: webLikePrefs,
        brightness: Brightness.dark,
        touch: false,
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    expect(tester.getRect(find.byType(MenuButton)).left, lessThan(20.0));

    await tester.tap(find.byType(MenuButton));
    await _pumpSettleFrames(tester);
    await tester.pump(const Duration(milliseconds: 800));
    expect(webLikePrefs.swipeHinted, isTrue);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(milliseconds: 1900));
    await _pumpSettleFrames(tester, 10);

    final rowFinder = find.descendant(of: find.byType(Sidebar), matching: find.text('终端构建日志'));
    await _pointerDrag(tester, tester.getCenter(rowFinder), const Offset(150, 0));
    await _pumpSettleFrames(tester, 8);
    expect(find.descendant(of: find.byType(SwipeItem), matching: find.bySemanticsLabel('置顶')), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(Sidebar), matching: find.bySemanticsLabel('关闭会话列表')));
    await _pumpSettleFrames(tester);

    // 非 macOS（網頁／其他桌面）窄視窗下，推入頁（52）與右側欄（58＋上留 6）高度不變，維持原垂直位置。
    final webNavContext = tester.element(find.byType(WorkspacePage));
    unawaited(
      showPageSheet<void>(
        webNavContext,
        title: '设置',
        builder: (_) => const Center(child: Text('非 Mac 测试内容')),
      ),
    );
    await _pumpSettleFrames(tester);
    final webBackRect = tester.getRect(find.bySemanticsLabel('返回'));
    expect(webBackRect.left, lessThan(20.0));
    expect(webBackRect.center.dy, closeTo(28.0, 1.5), reason: '非 Mac 推入頁頂列維持原高（52 * scale），不收齊 46');
    Navigator.of(webNavContext).pop();
    await _pumpSettleFrames(tester);

    await tester.tap(find.bySemanticsLabel('打开右侧栏（详情、改动、文件、Git、终端）'));
    await _pumpSettleFrames(tester);
    final webInspTabRect = tester.getRect(find.text('详情'));
    expect(webInspTabRect.left, lessThan(60.0));
    expect(webInspTabRect.center.dy, closeTo(34.5, 1.5), reason: '非 Mac 右側欄頂列維持原高（58、上留 6），不收齊 46');
    await tester.tap(find.bySemanticsLabel('关闭'));
    await _pumpSettleFrames(tester);

    await _cleanUnmount(tester);
  });
}

final Matcher Function(num) gtOrEq = greaterThanOrEqualTo;
