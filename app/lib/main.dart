// Tap-Code 的用戶端（Flutter，網頁、iOS、macOS、Windows、Android）。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoThemeData;
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, visibleForTesting;
import 'package:flutter/gestures.dart' show GestureBinding;
import 'package:flutter/services.dart' show SystemChrome, SystemUiMode;
import 'package:material_ui/material_ui.dart';

import 'pages/login.dart';
import 'platform/app_link_channel.dart';
import 'platform/local_service.dart';
import 'platform/page.dart' show preparePage;
import 'platform/paste_files.dart' show PasteFiles;
import 'platform/platform.dart';
import 'platform/window_chrome.dart';
import 'plugins/host.dart';
import 'pages/workspace.dart';
import 'state/app_links.dart';
import 'state/browser_route.dart';
import 'state/client_memory.dart';
import 'state/client_update.dart';
import 'state/control_identity.dart';
import 'state/desktop_notices.dart';
import 'state/direct_client_updater.dart';
import 'state/hosted_web_lease.dart';
import 'state/page_trace.dart';
import 'state/prefs.dart';
import 'state/react_handoff.dart';
import 'state/render_timing.dart';
import 'state/self_update.dart';
import 'state/servers.dart';
import 'state/theme_font_loader.dart';
import 'state/theme_styles.dart';
import 'state/themes.dart';
import 'state/web_push.dart';
import 'state/workspace.dart';
import 'theme/theme.dart';
import 'ui/app_shot.dart';
import 'ui/ime_commit.dart';
import 'ui/key_focus.dart' show arrowScrollShortcuts;
import 'ui/keyboard_bar.dart';
import 'ui/float_portal.dart';
import 'ui/performance_monitor.dart';
import 'ui/selection_cursor.dart';
import 'ui/theme_surface.dart' show ThemeCanvas;
import 'ui/ui_scale.dart';
import 'ui/view_prefs.dart';

/// Android 原生端啟用 edge-to-edge，使 API 28–36 系統列與安全區排法一致。
@visibleForTesting
Future<void> configureSystemUi({TargetPlatform? platform}) async {
  if (!isWebApp && (platform ?? defaultTargetPlatform) == TargetPlatform.android) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }
}

/// Android 與 iOS 原生端啟用觸控事件重取樣，對齊高更新率觸控採樣與螢幕 VSync 相位。
@visibleForTesting
void configureInputResampling({TargetPlatform? platform}) {
  if (isWebApp) return;
  final target = platform ?? defaultTargetPlatform;
  GestureBinding.instance.resamplingEnabled = target == TargetPlatform.android || target == TargetPlatform.iOS;
}

Future<void> main() async {
  // 網頁版：網址的 # 由 App 自己管（`#/s/<會話>`，見 platform/page_web.dart 與 state/browser_route.dart），要在引擎碰網址之前設定。
  preparePage();
  // 讀鑰匙圈、偏好要先有 Flutter 的 binding（平台通道）。
  WidgetsFlutterBinding.ensureInitialized();
  configureInputResampling();
  configureClientMemoryLimits();
  await configureSystemUi();
  try {
    await LocalService.prepareStorage();
  } catch (_) {
    // 系統拒絕存取上一版的容器時，這次仍可開啟；下次啟動會再試。
  }
  // 拼音組字沒選字就失去焦點時，清掉音節之間的分隔字元（見 ui/ime_commit.dart）。
  ImeCommit.install();
  await ControlIdentity.initialize();
  final prefs = await Prefs.load();
  // 主題的清單先照這台裝置上次記下的（選著主題包時第一格就照它畫，不閃一下官方的顏色）。
  await ThemeHost.shared.load();
  // 選著的主題自帶的字體與掛勾樣式（theme.css）也先照這台裝置的快取準備好，第一格就照主題畫：字體先登記好（最多等一秒，見
  // state/theme_font_loader.dart），樣式檔讀快取（見 state/theme_styles.dart）；兩件一起做。
  await Future.wait([
    ThemeFontLoader.shared
        .preload(themeFontsFor(prefs, ThemeHost.shared.list))
        .timeout(const Duration(seconds: 1), onTimeout: () {}),
    ThemeStyles.shared.warm(prefs.theme),
  ]);
  // 網頁版：同一個網址換成 Flutter 網頁版時，接手 React 網頁端留下的登入與草稿（見 state/react_handoff.dart）。
  final handoff = ReactHandoff.forPage(prefs);
  final servers = Servers(
    isWebApp ? BrowserStore() : KeychainStore(),
    adopt: handoff?.adopt,
    forgotten: handoff?.forget,
  )..load();
  // 寫到一半的草稿照本機那一台的「记住此设备」存（關掉時清掉，見 state/draft_store.dart）。
  prefs.drafts.watch(servers);
  // 原生用戶端直連 GitHub 更新（按頻道快取 30 分鐘，不依賴執行內核連線）與桌面端隨附網頁租約。
  DirectClientUpdater.instance.attach(prefs: prefs, servers: servers, autoCheck: true);
  HostedWebLeaseManager.instance.watch(servers);
  final workspace = Workspace(servers);
  // 側欄、頂欄的「有新版本」照工作區裡各台的相容等級判定，與設定頁同一套。
  DirectClientUpdater.instance.watchWorkspace(workspace);
  // 點通知打開的 tapcode:// 網址（Bark 的 url、通用 Webhook 的 appUrl）：記下來，工作區照它打開那個會話，必要時先換到那台伺服器
  // （見 state/app_links.dart）。冷啟動時點的那一則先拿到，工作區第一次決定打開哪個會話時就照它，不先打開上次看的。
  await AppLinkChannel.listen(AppLinks.instance.receive).timeout(const Duration(seconds: 1), onTimeout: () {});
  // macOS 版：點系統通知打開 App 的那一次也先拿到（同一套，見 state/desktop_notices.dart），順便讀一次通知權限。
  await DesktopNotices.instance.listen().timeout(const Duration(seconds: 1), onTimeout: () {});
  // macOS 版：啟動前先取得紅黃綠視窗按鈕區域與全螢幕狀態，使首幀即讓出正確寬度不閃動。
  await WindowChrome.instance.initialize().timeout(const Duration(milliseconds: 250), onTimeout: () {});
  // 網頁版打開時的網址（`#/s/<會話>`：點通知開的新視窗、書籤）也一樣先記下；之後聽上一頁、下一頁。
  BrowserRoute.instance.start();
  // 這台裝置在那台的憑據失效（被撤銷、過期）：移除它，回到登入頁重新登入。
  workspace.onUnauthorized = (server) => servers.remove(server.id);
  // 插件照本機的開關啟用、停用 Dart 版（代码高亮、图表与公式、语言转换；見 plugins/host.dart）。
  PluginHost.shared.watch(workspace);
  // 主題的清單跟著本機（設定 → 主题商店裝的、另一台裝置改的；見 state/themes.dart）。
  ThemeHost.shared.watch(workspace);
  // 網頁版：部署了新版時提示或在閒著時重新載入（state/client_update.dart）。原生版不做。
  ClientUpdate.instance.watch(workspace);
  // 網頁版：手機上的頁面診斷（state/page_trace.dart）。
  PageTrace.instance.watch(workspace);
  // 網頁版：系統推送，點通知回到會話（state/web_push.dart）。
  WebPush.instance.watch(workspace, prefs);
  // macOS 版：系統通知，連著目前那台伺服器的通知串流（state/desktop_notices.dart）。
  DesktopNotices.instance.watch(servers, prefs);
  // 效能指標：這台裝置「收到 → 处理完、画完」攢夠一批從本機的事件連線交給伺服器（見 state/render_timing.dart）。
  RenderTiming.instance.install((message) {
    final events = workspace.spaces.firstOrNull?.events;
    if (events == null || !events.ready) return false;
    events.send(message);
    return true;
  });
  runApp(TapApp(servers: servers, workspace: workspace, prefs: prefs));
}

class TapApp extends StatefulWidget {
  const TapApp({super.key, required this.servers, required this.workspace, required this.prefs});

  final Servers servers;
  final Workspace workspace;
  final Prefs prefs;

  @override
  State<TapApp> createState() => _TapAppState();
}

class _TapAppState extends State<TapApp> with WidgetsBindingObserver {
  Servers get servers => widget.servers;
  Workspace get workspace => widget.workspace;
  Prefs get prefs => widget.prefs;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    DirectClientUpdater.instance.attach(prefs: prefs, servers: servers, autoCheck: true);
    SelfUpdateController.instance.ensureSynced();
    HostedWebLeaseManager.instance.watch(servers);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(DirectClientUpdater.instance.checkIfStale());
      SelfUpdateController.instance.ensureSynced();
    }
  }

  @override
  void didHaveMemoryPressure() {
    ClientMemoryRegistry.instance.handleMemoryPressure();
  }

  @override
  Widget build(BuildContext context) {
    PasteFiles.listen();
    return ListenableBuilder(
      // 設定「外观」保存了主題、深淺、介面字號、字體：整個 App 跟著換；主題清單變了（另一台裝置卸載了選著的主題）也重新套用。
      // 字體換了（要的字型載好之後）整棵樹重建一次，Material 的主題也照新的字（見 theme/fonts.dart）。
      listenable: Listenable.merge([prefs, ThemeHost.shared, ThemeStyles.shared]),
      builder: (context, _) => TapFontScope(
        ui: prefs.uiFont,
        mono: prefs.monoFont(touch: coarsePointer),
        chat: prefs.chatFont,
        weight: prefs.fontWeight,
        // 主題包的 --sans、--mono 與它自帶的字體（設定選「系统」「系统等宽」時照主題的；見 theme/theme_fonts.dart）。
        theme: themeFontsFor(prefs, ThemeHost.shared.list),
        builder: _app,
      ),
    );
  }

  Widget _app(BuildContext context) {
    // 選著的主題（不能用了照官方的「默认」）與它用的那一套深淺；只有一套的主題包一律用那一套。
    final theme = appliedTheme(prefs, ThemeHost.shared.list);
    final schemes = theme.pack?.build.schemes ?? const <String>[];
    final variant = schemes.length == 1 ? schemes.single : theme.variant;
    final harness = currentHarness(prefs);
    final lightColors = theme.pack?.look(dark: false, terminal: theme.terminal, harness: harness).colors;
    final darkColors = theme.pack?.look(dark: true, terminal: theme.terminal, harness: harness).colors;
    return MaterialApp(
      title: 'Tap Code',
      debugShowCheckedModeBanner: false,
      // 方向鍵沒有元件接時捲動焦點所在的捲動區，不在按鈕之間跳（網頁端的行為，見 ui/key_focus.dart）。
      shortcuts: arrowScrollShortcuts(WidgetsApp.defaultShortcuts),
      // Material 自己畫的字（選字選單、輸入框）也用打包的內文字。深淺色跟著系統（TapThemeScope 也照系統）：輸入框
      // 叫出來的鍵盤、選字選單照 Material／Cupertino 的主題挑深淺色，避免深色模式下鍵盤仍維持淺色。
      theme: materialTheme(Brightness.light, colors: lightColors),
      darkTheme: materialTheme(Brightness.dark, colors: darkColors),
      themeMode: switch (variant) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      },
      // 介面文字是簡體中文（新加坡）：系統的選字選單（拷贝、全选）、日期這類照它。要給支援的語系與翻譯，不然
      // 解析出來是 en_US，選單是英文、中文的全形標點也可能挑到日文字形。
      locale: const Locale('zh', 'SG'),
      supportedLocales: const [Locale('zh', 'SG')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      // 電腦上整個畫面放大 14/13（網頁端的介面大小，見 ui/ui_scale.dart）。浮出的小框在原生平台的無障礙樹裡接在
      // FloatHost 底下（撐滿畫面），iOS 照手指的位置才找得到（見 ui/float_portal.dart）。最外層的 AppShot 是「标注这个画面…」
      // 截圖的範圍（整個視窗，見 ui/app_shot.dart）。
      builder: (context, child) => AppShot(
        child: UiScale(
          size: prefs.uiSize(touch: coarsePointer),
          // 設定存的偏好（對話字號、回車發送、終端按鍵、像素小圖…）往下傳，各處照它畫。
          child: ViewPrefs.from(
            prefs,
            touch: coarsePointer,
            child: TapThemeScope(
              variant: variant,
              pack: theme.pack,
              terminal: theme.terminal,
              harness: currentHarness(prefs),
              // 鍵盤上方的「完成」那一列算成鍵盤的一部分（見 ui/keyboard_bar.dart）。主題包的整個介面最底層的底（--app-bg）
              // 畫在所有畫面底下（見 ui/theme_surface.dart）。
              child: WindowChromeScope(
                child: ThemeCanvas(
                  child: PerformanceMonitor(
                    enabled: prefs.performanceMonitor,
                    compact: prefs.compactPerformanceMonitor,
                    child: SelectionCursor(
                      child: KeyboardBar(child: FloatHost(child: child!)),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      home: ListenableBuilder(
        listenable: Listenable.merge([servers, workspace.changingRoot]),
        builder: (context, _) {
          // 還沒讀完鑰匙圈：先畫底色，免得閃一下登入頁。
          if (!servers.loaded) {
            return Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(color: TapTheme.colorsOf(context).surface),
                if (WindowChrome.isMacOS)
                  const Positioned(top: 0, left: 0, right: 0, height: 46, child: WindowDragSurface()),
              ],
            );
          }
          if (workspace.switching) {
            return Stack(
              fit: StackFit.expand,
              children: [
                Center(
                  child: Text('正在切换服务器…', style: TapText.sans(14, color: TapTheme.colorsOf(context).fg)),
                ),
                if (WindowChrome.isMacOS)
                  const Positioned(top: 0, left: 0, right: 0, height: 46, child: WindowDragSurface()),
              ],
            );
          }
          if (servers.list.isEmpty) {
            // 配對的進度跟記住的伺服器存在一起：上次的配對還沒做完時，登入頁接著那一次（見 pages/login.dart）。
            return LoginPage(
              servers: servers,
              prefs: prefs,
              onConnect: (server, remember) => servers.add(server, remember: remember),
            );
          }
          return WorkspacePage(key: ValueKey(servers.active?.id), workspace: workspace, prefs: prefs);
        },
      ),
    );
  }
}

/// Material 的主題：管 Material、Cupertino 自己畫的東西（選字選單、輸入框選字高亮與水滴把手、鍵盤深淺色）。
ThemeData materialTheme(Brightness brightness, {TapColors? colors}) {
  final c = colors ?? (brightness == Brightness.dark ? TapColors.dark : TapColors.light);
  return ThemeData(
    brightness: brightness,
    fontFamily: TapText.sansFamily,
    fontFamilyFallback: TapText.sansFallback,
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: c.brand,
      selectionColor: c.selectionBg,
      selectionHandleColor: c.brand,
    ),
    cupertinoOverrideTheme: CupertinoThemeData(brightness: brightness, primaryColor: c.brand),
  );
}
