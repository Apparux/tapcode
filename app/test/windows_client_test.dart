// Windows 原生用戶端（C1）平台分支測試：裝置名稱、User-Agent、檔名清理、檔案管理員按鈕、無 WebView 降級、系統字型與視窗外觀同步。
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/pairing.dart' show deviceName;
import 'package:tap_code/logic/devices.dart' show describeAgent;
import 'package:tap_code/logic/file_download.dart' show safeFileName;
import 'package:tap_code/logic/view_prefs.dart' show fontNote, fontOf;
import 'package:tap_code/pages/session/dev_preview.dart';
import 'package:tap_code/pages/session/file_annotator.dart';
import 'package:tap_code/platform/file_download_native.dart'
    show NativeDownloader, windowsExplorerArgs, windowsRevealChannel, windowsRevealPath;
import 'package:tap_code/platform/native.dart' show nativeUserAgentFor;
import 'package:tap_code/platform/window_chrome.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/theme/theme_fonts.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/web_frame.dart';

class _RecordingApi extends Api {
  _RecordingApi() : super('http://fake');

  final paths = <String>[];

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    paths.add(path);
    return <String, Object?>{} as T;
  }

  @override
  Future<T> postWith<T>(String path, Object? body, Map<String, String> headers) async {
    paths.add(path);
    return <String, Object?>{} as T;
  }
}

class _StubSpace extends ServerSpace {
  _StubSpace(this.fake, {Server? server})
    : super(server ?? const Server(id: 'srv1', name: 'srv1', address: 'http://fake', token: 'tok'));

  final _RecordingApi fake;

  @override
  Api get api => fake;
}

Widget _wrap(Widget child, {bool dark = false}) => Directionality(
  textDirection: TextDirection.ltr,
  child: TapTheme(
    dark: dark,
    colors: dark ? TapColors.dark : TapColors.light,
    shadows: dark ? TapShadows.dark : TapShadows.light,
    child: UiScale(touch: false, child: child),
  ),
);

void main() {
  test('deviceName 在 Windows 回傳 Windows · Tap-Code 应用，其他桌面維持 Mac', () {
    expect(deviceName(phone: false, platform: TargetPlatform.windows), 'Windows · Tap-Code 应用');
    expect(deviceName(phone: true, platform: TargetPlatform.windows), 'Windows · Tap-Code 应用');
    expect(deviceName(phone: false, platform: TargetPlatform.macOS), 'Mac · Tap-Code 应用');
    expect(deviceName(phone: true, platform: TargetPlatform.iOS), 'iPhone · Tap-Code 应用');

    final prev = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = prev);
    expect(deviceName(phone: false), 'Windows · Tap-Code 应用');
  });

  test('User-Agent 與 describeAgent 對 Windows 大小寫皆辨識為桌面 Windows', () {
    expect(nativeUserAgentFor('windows'), 'Tap-Code-App/0.1.0 (Windows)');
    expect(nativeUserAgentFor('macos'), 'Tap-Code-App/0.1.0 (Macintosh)');
    expect(nativeUserAgentFor('ios'), 'Tap-Code-App/0.1.0 (iPhone)');

    final upper = describeAgent(nativeUserAgentFor('windows'));
    expect(upper.device, 'Windows');
    expect(upper.kind, 'desktop');

    final lower = describeAgent('Tap-Code-App/0.1.0 (windows)');
    expect(lower.device, 'Windows');
    expect(lower.kind, 'desktop');
  });

  test('safeFileName 的 Windows 規則僅於 Windows 套用，其他平台維持原名稱', () {
    // Windows：過濾禁止字元、保留裝置名、尾端句點與空白。
    expect(safeFileName('a<b>c:d"e/f\\g|h?i*j.txt', platform: TargetPlatform.windows), 'a_b_c_d_e_f_g_h_i_j.txt');
    expect(safeFileName('line\u0000\u001fname.md', platform: TargetPlatform.windows), 'line__name.md');

    for (final reserved in ['CON', 'prn', 'Aux.txt', 'nul.md', 'COM1', 'com9.log', 'LPT1', 'lpt9.tar.gz', 'CON .txt']) {
      expect(safeFileName(reserved, platform: TargetPlatform.windows), '_$reserved', reason: '保留名 $reserved 應加前綴');
    }

    expect(safeFileName('COM0.txt', platform: TargetPlatform.windows), 'COM0.txt');
    expect(safeFileName('LPT0', platform: TargetPlatform.windows), 'LPT0');
    expect(safeFileName('CONSOLE.log', platform: TargetPlatform.windows), 'CONSOLE.log');
    expect(safeFileName('.env', platform: TargetPlatform.windows), '.env');

    expect(safeFileName('report.md... ', platform: TargetPlatform.windows), 'report.md');
    expect(safeFileName('notes. ', platform: TargetPlatform.windows), 'notes');
    expect(safeFileName('CON.txt...', platform: TargetPlatform.windows), '_CON.txt');
    expect(safeFileName('...', platform: TargetPlatform.windows), 'download');
    expect(safeFileName(' . ', platform: TargetPlatform.windows), 'download');
    expect(safeFileName('..', platform: TargetPlatform.windows), 'download');

    // macOS／iOS：僅擋路徑分隔、冒號與控制字元，不更動保留名、問號或尾端句點。
    for (final other in [TargetPlatform.macOS, TargetPlatform.iOS]) {
      expect(safeFileName('aux.c', platform: other), 'aux.c');
      expect(safeFileName('nul.txt', platform: other), 'nul.txt');
      expect(safeFileName('a?b.txt', platform: other), 'a?b.txt');
      expect(safeFileName('notes.', platform: other), 'notes.');
      expect(safeFileName('a/b:c\\d.txt', platform: other), 'a_b_c_d.txt');
      expect(safeFileName('..', platform: other), 'download');
    }
  });

  testWidgets('Windows 檔案總管選取參數與原生通道處理逗號、空白與中文路徑', (tester) async {
    expect(
      windowsRevealPath('C:/Users/测试/Downloads/report, final (1).md'),
      r'C:\Users\测试\Downloads\report, final (1).md',
    );
    expect(windowsExplorerArgs('C:/Users/测试/Downloads/a,b.txt'), ['/select,', r'C:\Users\测试\Downloads\a,b.txt']);

    final prevPlatform = debugDefaultTargetPlatformOverride;
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(windowsRevealChannel, (
      call,
    ) async {
      calls.add(call);
      return true;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        windowsRevealChannel,
        null,
      );
      debugDefaultTargetPlatformOverride = prevPlatform;
    });

    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await NativeDownloader().reveal('C:/Users/测试/Downloads/a,b (1).txt');
    expect(calls, hasLength(1));
    expect(calls.single.method, 'reveal');
    expect(calls.single.arguments, r'C:\Users\测试\Downloads\a,b (1).txt');
  });

  test('NativeDownloader.revealLabel 在 Windows 顯示「在资源管理器中显示」', () {
    final prev = debugDefaultTargetPlatformOverride;
    addTearDown(() => debugDefaultTargetPlatformOverride = prev);

    final downloader = NativeDownloader();
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(downloader.revealLabel, '在资源管理器中显示');

    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    expect(downloader.revealLabel, '在访达中显示');

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(downloader.revealLabel, isNull);

    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(downloader.revealLabel, isNull);
  });

  test('Windows 啟用系統字型並選用 Segoe UI／Cascadia Mono，不覆蓋其他平台預設', () {
    final prevPlatform = debugDefaultTargetPlatformOverride;
    final prevOverride = systemFontsOverride;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = prevPlatform;
      systemFontsOverride = prevOverride;
    });

    systemFontsOverride = null;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(systemFontsUsable, isTrue);

    expect(faceFor('system', system: true), TapFaces.windowsSans);
    expect(faceFor('system-mono', system: true), TapFaces.windowsMono);
    expect(TapFaces.windowsSans.family, 'Segoe UI');
    expect(TapFaces.windowsSans.fallback, ['Microsoft YaHei UI', 'Segoe UI Emoji']);
    expect(TapFaces.windowsMono.family, 'Cascadia Mono');
    expect(TapFaces.windowsMono.fallback, ['Consolas', 'Microsoft YaHei', 'Segoe UI Emoji']);

    final choices = FontChoices.of(ui: 'system', mono: 'system-mono', chat: 'ui', system: true);
    expect(choices.ui, TapFaces.windowsSans);
    expect(choices.mono, TapFaces.windowsMono);
    expect(choices.terminal, TapFaces.windowsMono);
    expect(choices.chat, TapFaces.windowsSans);

    final themed = themeFaceOf('"PingFang SC", sans-serif', ThemeFontSet.none, system: true);
    expect(themed?.family, 'Microsoft YaHei UI');

    expect(fontNote(fontOf('system')!, system: true, web: false, windows: true), 'Segoe UI、微软雅黑');
    expect(fontNote(fontOf('system-mono')!, system: true, web: false, windows: true), 'Cascadia Mono、Consolas');

    // 非 Windows 仍回傳 Apple 系統字設定，維持既有行為。
    expect(faceFor('system', system: true, platform: TargetPlatform.macOS), TapFaces.appleSans);
    expect(faceFor('system-mono', system: true, platform: TargetPlatform.macOS), TapFaces.appleMono);
  });

  testWidgets('DevViewer 在無 WebView 平台（!webFramesAvailable）顯示不支援提示且不發請求', (tester) async {
    final prevFrame = debugFrameBuilder;
    debugFrameBuilder = null;
    addTearDown(() => debugFrameBuilder = prevFrame);

    final api = _RecordingApi();
    await tester.pumpWidget(_wrap(DevViewer(api: api, port: 5173, mobile: false, onClose: () {}, onHide: () {})));
    await tester.pump();

    expect(webFramesAvailable, isFalse);
    expect(find.text('本机暂不支持在应用内预览网页。'), findsOneWidget);
    expect(find.byType(WebFrame), findsNothing);
    expect(api.paths, isEmpty);
  });

  testWidgets('FileAnnotator 在無 WebView 平台（!webFramesAvailable）顯示不支援提示且不發請求', (tester) async {
    final prevFrame = debugFrameBuilder;
    debugFrameBuilder = null;
    addTearDown(() => debugFrameBuilder = prevFrame);

    final api = _RecordingApi();
    final space = _StubSpace(api);
    addTearDown(space.dispose);

    await tester.pumpWidget(
      _wrap(
        FileAnnotator(
          space: space,
          session: 's1',
          path: 'dist/index.html',
          mobile: false,
          onFeedback: (_) async => true,
          onClose: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.text('本机暂不支持在应用内标注网页。'), findsOneWidget);
    expect(find.byType(WebFrame), findsNothing);
    expect(api.paths, isEmpty);
  });

  testWidgets('WindowChrome 在 Windows 僅同步 appearance，不啟用紅黃綠與頂列拖動', (tester) async {
    final prevPlatform = debugDefaultTargetPlatformOverride;
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(WindowChrome.channel, (
      call,
    ) async {
      calls.add(call);
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        WindowChrome.channel,
        null,
      );
      WindowChrome.instance.resetForTest();
      debugDefaultTargetPlatformOverride = prevPlatform;
    });

    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    WindowChrome.instance.resetForTest();

    expect(WindowChrome.isWindows, isTrue);
    expect(WindowChrome.isMacOS, isFalse);

    double? leading;
    double? height;
    await tester.pumpWidget(
      _wrap(
        WindowChromeScope(
          child: Builder(
            builder: (context) {
              leading = WindowChrome.leadingOf(context);
              height = WindowChrome.heightOf(context);
              return const SizedBox.expand();
            },
          ),
        ),
        dark: true,
      ),
    );
    await tester.pump();

    expect(leading, 0);
    expect(height, 0);
    expect(calls, hasLength(1));
    expect(calls.single.method, 'appearance');
    final args = calls.single.arguments as Map<Object?, Object?>;
    expect(args['dark'], isTrue);
    expect(args['color'], isA<int>());
    expect(args.containsKey('centerY'), isFalse);

    // Windows 不應呼叫 macOS 專用的 startDrag / doubleClick。
    WindowChrome.instance.startDrag();
    WindowChrome.instance.doubleClick();
    await tester.pump();
    expect(calls, hasLength(1));
  });
}
