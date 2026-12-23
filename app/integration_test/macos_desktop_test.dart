// macOS 版照電腦版驗收，在 Mac 上跑：
// 1. 這台另開測試後端（PREVIEW_DIR、PREVIEW_PORT 換掉，見 app/tool/preview/backend.mjs），`tunnel.sh <Mac 的埠> <後端的埠>`
//    接到 Mac；app/ 打包傳過去（scp 一個檔），憑據寫成檔案傳過去（不印出來）。
// 2. Mac 上：flutter test integration_test/macos_desktop_test.dart -d macos \
//      --dart-define=TAP_BACKEND=http://127.0.0.1:<Mac 的埠> --dart-define=TAP_TOKEN=$(cat <憑據檔>)
// 3. 截圖拿回來看：App 不用沙盒，`Directory.systemTemp` 是 Mac 上的
//    $TMPDIR（/var/folders/…/T/），截圖在 $TMPDIR/tap-shots/（可於 Mac 上查 $TMPDIR 取回）。
// 用真的 App（TapApp、Workspace、事件連線、會話串流）。按鍵經 macos/Runner/MainFlutterWindow.swift 的 DebugHooks 由
// AppKit 送（跟實際按鍵走同一條路：選單的快捷鍵、FlutterViewController 的 performKeyEquivalent、文字輸入外掛）；滑鼠用
// Flutter 的測試手勢。SSH 截不了螢幕：每一步把畫面畫成 PNG 存在暫存資料夾的 tap-shots/（$TMPDIR/tap-shots/）。
// 會在測試後端開幾個會話（甲乙丙丁，重跑時沿用）、讓丙等你批准、結束丁：只對另開的測試後端跑。
// 經「服务器」標注的那一項要連著其他伺服器的測試後端（app/tool/preview/servers.mjs 的甲，用 `--dir` 另開一份）；
// 用 backend.mjs 時那一項略過。Git 推送那一段要專案有遠端：backend.mjs 用 PREVIEW_REMOTE=1 開，沒有時略過。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/main.dart';
import 'package:tap_code/pages/palette.dart';
import 'package:tap_code/pages/search_sheet.dart';
import 'package:tap_code/pages/session/approval.dart' show WaitingCard;
import 'package:tap_code/pages/session/chat_search.dart' show ChatSearchBar;
import 'package:tap_code/pages/session/file_annotator.dart' show FileAnnotator;
import 'package:tap_code/pages/session/git_menus.dart' show GitMenuItem;
import 'package:tap_code/pages/session/image_markup.dart' show ImageMarkup;
import 'package:tap_code/pages/session/inspector.dart' show Inspector;
import 'package:tap_code/pages/session/session_screen.dart' show SessionScreen;
import 'package:tap_code/pages/session_tabs.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/plugins/host.dart';
import 'package:tap_code/plugins/lang_convert/load.dart' show ZhTwLoader;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/sign_in.dart';
import 'package:tap_code/state/themes.dart' show themeStoreOf;
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/ui/agent_icon.dart';
import 'package:tap_code/ui/code_editor.dart';
import 'package:tap_code/ui/code_search_panel.dart';
import 'package:tap_code/ui/icon.dart' show TapIcon, TapIconView;
import 'package:tap_code/ui/menu_focus.dart' show FocusRingPainter;
import 'package:webview_flutter/webview_flutter.dart' show WebViewWidget;

const _backend = String.fromEnvironment('TAP_BACKEND', defaultValue: 'http://127.0.0.1:18095');
const _token = String.fromEnvironment('TAP_TOKEN');

const _debug = MethodChannel('tap-code/debug');

/// 測試後端的接口（準備資料用）。
Future<Object?> _api(String method, String path, [Object? body]) async {
  final request = http.Request(method, Uri.parse('$_backend/api/v1$path'))
    ..headers['Authorization'] = 'Bearer $_token'
    ..headers['Content-Type'] = 'application/json';
  if (body != null) request.body = jsonEncode(body);
  final response = await http.Response.fromStream(await request.send());
  if (response.statusCode >= 400) throw StateError('$method $path：${response.statusCode} ${response.body}');
  return response.body.isEmpty ? null : jsonDecode(response.body);
}

/// macOS 的虛擬鍵碼（kVK_*）與那個鍵打出的字。
const _keys = <String, (int, String)>{
  'a': (0, 'a'), 'b': (11, 'b'), 'f': (3, 'f'), 'k': (40, 'k'), 'z': (6, 'z'), //
  '1': (18, '1'), '2': (19, '2'), //
  'up': (126, '\u{F700}'), 'down': (125, '\u{F701}'), 'left': (123, '\u{F702}'), 'right': (124, '\u{F703}'),
  'escape': (53, '\u{1B}'), 'return': (36, '\r'), 'tab': (48, '\t'), 'backspace': (51, '\u{7F}'), 'space': (49, ' '),
};

/// 打得出的字的鍵碼（美式鍵盤）。
const _letters = <String, int>{
  'a': 0, 's': 1, 'd': 2, 'f': 3, 'h': 4, 'g': 5, 'z': 6, 'x': 7, 'c': 8, 'v': 9, 'b': 11, 'q': 12, 'w': 13, //
  'e': 14, 'r': 15, 'y': 16, 't': 17, '1': 18, '2': 19, '3': 20, '4': 21, '6': 22, '5': 23, '=': 24, '9': 25, //
  '7': 26, '-': 27, '8': 28, '0': 29, 'o': 31, 'u': 32, 'i': 34, 'p': 35, 'l': 37, 'j': 38, 'k': 40, ';': 41, //
  ',': 43, '/': 44, 'n': 45, 'm': 46, '.': 47, ' ': 49,
};

/// 經 AppKit 按一個鍵（[mods]：cmd、shift、alt、ctrl），再推幾格畫面。
Future<void> _press(WidgetTester tester, String key, [List<String> mods = const []]) async {
  final (code, chars) = _keys[key]!;
  // Shift+Tab 的字是 backtab（0x19，NSBackTabCharacter），跟實際的鍵盤一樣：照 `\t` 送的話，輸入框有焦點時 AppKit 把它
  // 當成 insertTab:，導致焦點反向移動。
  final shifted = key == 'tab' && mods.contains('shift')
      ? '\u{19}'
      : mods.contains('shift') && chars.length == 1 && chars.codeUnitAt(0) < 0x80
      ? chars.toUpperCase()
      : chars;
  final trace = await _debug.invokeMethod<String>('key', {
    'code': code,
    'chars': shifted,
    'plain': shifted,
    'mods': mods,
  });
  if (_traceKeys) debugPrint('按 ${[...mods, key].join('+')}：$trace；焦點 ${_focusInfo()}');
  await _frames(tester);
}

/// 焦點在哪裡：節點、在哪個會話的畫面裡、那個畫面是不是看得到的。
String _focusInfo() {
  final focus = FocusManager.instance.primaryFocus;
  final context = focus?.context;
  if (context == null) return '$focus';
  final screen = context.findAncestorWidgetOfExactType<SessionScreen>();
  return '$focus 會話=${screen?.session.title} 看得到=${TickerMode.valuesOf(context).enabled}';
}

/// 找問題時印出每個按鍵走了哪條路、Flutter 收到了什麼。
const _traceKeys = bool.fromEnvironment('TAP_TRACE_KEYS');

/// 經 AppKit 打一串 ASCII 字（一個字一個鍵）。
Future<void> _type(WidgetTester tester, String text) async {
  for (final char in text.split('')) {
    final lower = char.toLowerCase();
    final code = _letters[lower] ?? (throw ArgumentError('不會打「$char」'));
    await _debug.invokeMethod<void>('key', {
      'code': code,
      'chars': char,
      'plain': char,
      'mods': [if (char != lower) 'shift'],
    });
    await tester.pump(const Duration(milliseconds: 16));
  }
  await _frames(tester);
}

Future<void> _frames(WidgetTester tester, [int count = 6]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 30));
  }
}

/// 滑鼠點一下（[buttons]：右鍵是 kSecondaryMouseButton）。
Future<void> _click(WidgetTester tester, Offset at, {int buttons = kPrimaryButton, int times = 1}) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse, buttons: buttons);
  await mouse.addPointer(location: at);
  for (var i = 0; i < times; i++) {
    await mouse.down(at);
    await tester.pump(const Duration(milliseconds: 20));
    await mouse.up();
    await tester.pump(const Duration(milliseconds: 40));
  }
  await mouse.removePointer();
  await _frames(tester);
}

Future<void> _clickOn(WidgetTester tester, Finder finder, {int buttons = kPrimaryButton}) =>
    _click(tester, tester.getCenter(finder.first), buttons: buttons);

/// 畫面畫成 PNG（照視窗的像素密度），存在暫存資料夾的 tap-shots/（Mac 上的 $TMPDIR/tap-shots/）。
final _shotKey = GlobalKey();
final _shots = Directory('${Directory.systemTemp.path}/tap-shots');

Future<void> _shot(WidgetTester tester, String name) async {
  await tester.pump(const Duration(milliseconds: 60));
  final boundary = _shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: tester.view.devicePixelRatio);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  _shots.createSync(recursive: true);
  File('${_shots.path}/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
  debugPrint('截圖 $name');
}

/// 畫面上某一點的顏色（[at] 是邏輯像素，照視窗的像素密度讀）。
Future<Color> _pixel(WidgetTester tester, Offset at) async {
  await tester.pump(const Duration(milliseconds: 60));
  final ratio = tester.view.devicePixelRatio;
  final boundary = _shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: ratio);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  final x = (at.dx * ratio).round().clamp(0, image.width - 1);
  final y = (at.dy * ratio).round().clamp(0, image.height - 1);
  final offset = (y * image.width + x) * 4;
  final color = Color.fromARGB(
    bytes.getUint8(offset + 3),
    bytes.getUint8(offset),
    bytes.getUint8(offset + 1),
    bytes.getUint8(offset + 2),
  );
  image.dispose();
  return color;
}

/// 顏色差不多（每個色版差 2 以內：混色與色彩描述檔的進位）。
Matcher _near(Color expected) => predicate<Color>(
  (color) => [
    (color.r - expected.r).abs(),
    (color.g - expected.g).abs(),
    (color.b - expected.b).abs(),
  ].every((delta) => delta * 255 <= 2),
  '接近 $expected',
);

/// 一張圖的像素（RGBA）與大小。
typedef _Pixels = ({int width, int height, ByteData bytes});

/// 畫面現在的樣子：照 [_shotKey] 那一層的圖層樹畫（螢幕上有的都在，包括效能監看的浮窗）。
Future<_Pixels> _raw(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 60));
  final boundary = _shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: tester.view.devicePixelRatio);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  final pixels = (width: image.width, height: image.height, bytes: bytes);
  image.dispose();
  return pixels;
}

/// PNG 解回像素。
Future<_Pixels> _decode(Uint8List png) async {
  final codec = await ui.instantiateImageCodec(png);
  final frame = await codec.getNextFrame();
  codec.dispose();
  final bytes = (await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  final pixels = (width: frame.image.width, height: frame.image.height, bytes: bytes);
  frame.image.dispose();
  return pixels;
}

/// [rect]（邏輯像素，視窗是 [logical]）裡每隔 2 點取一點，兩張圖顏色相同（每個色版差 3 以內）的比例；兩張圖的像素密度可以不同。
double _sameShare(_Pixels a, _Pixels b, Rect rect, Size logical) {
  Color at(_Pixels image, double x, double y) {
    final px = (x * image.width / logical.width).floor().clamp(0, image.width - 1);
    final py = (y * image.height / logical.height).floor().clamp(0, image.height - 1);
    final offset = (py * image.width + px) * 4;
    final bytes = image.bytes;
    return Color.fromARGB(
      bytes.getUint8(offset + 3),
      bytes.getUint8(offset),
      bytes.getUint8(offset + 1),
      bytes.getUint8(offset + 2),
    );
  }

  var same = 0;
  var all = 0;
  for (var y = rect.top + 1; y < rect.bottom - 1; y += 2) {
    for (var x = rect.left + 1; x < rect.right - 1; x += 2) {
      final first = at(a, x, y);
      final second = at(b, x, y);
      all++;
      if ([
        (first.r - second.r).abs(),
        (first.g - second.g).abs(),
        (first.b - second.b).abs(),
      ].every((delta) => delta * 255 <= 3)) {
        same++;
      }
    }
  }
  return all == 0 ? 1 : same / all;
}

/// 一直推畫面直到條件成立（最多 [seconds] 秒）。
Future<void> _until(WidgetTester tester, bool Function() ready, {int seconds = 10, required String what}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ready()) {
    if (DateTime.now().isAfter(end)) {
      // 失敗時的畫面也存下來（看等不到的是什麼）。
      await _shot(tester, 'fail-${_failures++}');
      fail('等不到：$what');
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
}

var _failures = 0;

Finder _label(Pattern label) => find.bySemanticsLabel(label);
Finder _inSidebar(Pattern label) => find.descendant(of: find.byType(Sidebar), matching: _label(label));
Finder _tab(Pattern label) => find.descendant(of: find.byType(SessionTabs), matching: _label(label));
Finder _inInspector(Pattern label) => find.descendant(of: find.byType(Inspector), matching: _label(label));
bool _shown(Finder finder) => finder.evaluate().isNotEmpty;

const _names = ['甲：修复登录', '乙：整理样式', '丙：补充测试', '丁：临时会话'];

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  late Servers servers;
  late Workspace workspace;
  late Prefs prefs;
  final ids = <String, String>{};

  setUpAll(() async {
    expect(_token, isNotEmpty, reason: '要給 --dart-define=TAP_TOKEN');
    if (_traceKeys) {
      HardwareKeyboard.instance.addHandler((event) {
        debugPrint('Flutter 收到：${event.runtimeType} ${event.logicalKey.debugName} ${event.physicalKey.debugName}');
        return false;
      });
    }
    if (_shots.existsSync()) _shots.deleteSync(recursive: true);
    // 準備資料（重跑時沿用還在跑的）：甲乙丙丁四個 Claude Code 會話，乙置頂，丙在等你批准。
    var sessions = [
      for (final item in (await _api('GET', '/sessions'))! as List) (item as Map).cast<String, Object?>(),
    ];
    final project = sessions.firstWhere((s) => s['agent'] == 'claude')['projectId'];
    for (final name in _names) {
      final found = sessions.where((s) => s['name'] == name && s['status'] == 'running').firstOrNull;
      if (found != null) {
        ids[name] = found['id']! as String;
        continue;
      }
      final created =
          (await _api('POST', '/sessions', {'projectId': project, 'agent': 'claude', 'args': <String>[]}))! as Map;
      ids[name] = created['id']! as String;
      await _api('PATCH', '/sessions/${ids[name]}', {'name': name});
    }
    await _api('PUT', '/sessions/${ids['乙：整理样式']}/pin');
    Map<String, Object?> state(String name) => sessions.firstWhere((s) => s['id'] == ids[name]);
    String? cli(String name) => (state(name)['cli'] as Map?)?['state'] as String?;
    for (var i = 0; i < 100; i++) {
      sessions = [for (final item in (await _api('GET', '/sessions'))! as List) (item as Map).cast<String, Object?>()];
      if (_names.every((name) => cli(name) == 'idle' || cli(name) == 'waiting')) break;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    if (cli('丙：补充测试') != 'waiting') {
      await _api('POST', '/sessions/${ids['丙：补充测试']}/queue', {'text': '安装依赖'});
    }
    final server = await signIn(_backend, _token, register: false, phone: false);
    servers = Servers(MemoryStore([server]));
    await servers.load();
    workspace = Workspace(servers);
    // 淺色、上次看的是甲（截圖固定）。
    prefs = Prefs.memory({'themeVariant': 'light', 'lastSession': ids['甲：修复登录']});
    PluginHost.shared.watch(workspace);
  });

  tearDownAll(() => workspace.dispose());

  /// 打開 App（共用同一份工作區與偏好），等會話欄列出還在跑的甲乙丙丁。
  Future<void> open(WidgetTester tester) async {
    await _debug.invokeMethod<void>('resize', {'width': 1280, 'height': 860});
    await tester.pumpWidget(
      RepaintBoundary(
        key: _shotKey,
        child: TapApp(servers: servers, workspace: workspace, prefs: prefs),
      ),
    );
    // 丁在標籤列的測試裡結束（收進「已结束」）：只等還在跑的。
    final running = [
      for (final name in _names)
        if (workspace.session(ids[name]!)?.running != false) name,
    ];
    await _until(tester, () => running.every((name) => _shown(_inSidebar(name))), seconds: 20, what: '會話欄列出$running');
    await tester.pump(const Duration(milliseconds: 600));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 300));
  }

  test('視窗：1280×860、最小 720×520、標題 Tap Code、不併成分頁；選單是簡體中文，沒有範本的英文項目；App 叫「Tap Code」', () async {
    await _debug.invokeMethod<void>('resize', {'width': 1280, 'height': 860});
    final window = (await _debug.invokeMapMethod<String, Object?>('window'))!;
    debugPrint('視窗：${jsonEncode(window)}');
    expect(window['title'], 'Tap Code');
    expect(window['width'], 1280);
    expect(window['height'], 860);
    expect(window['minWidth'], 720);
    expect(window['minHeight'], 520);
    expect(window['tabbing'], isTrue);
    expect(window['autosave'], 'Main');
    expect(window['fullSizeContentView'], isTrue);
    expect(window['titleVisibilityHidden'], isTrue);
    expect(window['titlebarTransparent'], isTrue);
    // App 名稱與視窗標題統一為「Tap Code」，跟舊托管服務的 Tap-Code.app（帶連字號）分開。
    final menus = [for (final menu in window['menus']! as List) (menu as List).cast<String>()];
    expect([for (final menu in menus) menu.first], ['Tap Code', '编辑', '显示', '窗口']);
    final all = menus.expand((menu) => menu).join('\n');
    expect(all, contains('关于 Tap Code'));
    expect(all, contains('隐藏 Tap Code ⌘H'));
    expect(all, contains('退出 Tap Code ⌘Q'));
    expect(all, contains('关闭 ⌘W'));
    expect(all, isNot(contains('Find')));
    // 「进入全屏幕」看得到的只有一個（系統加的替代項目前面是「~」，按著修飾鍵才出現）。
    expect(
      [
        for (final item in menus[2].skip(1))
          if (!item.startsWith('~')) item.split(' ').first,
      ],
      ['进入全屏幕'],
    );
    // Finder、程序坞照 LaunchServices 的名稱（.app 的檔名）；執行檔是 ASCII，不跟托管服務的 App（Tap-Code）同名。
    final app = (await _debug.invokeMapMethod<String, Object?>('app'))!;
    debugPrint('App：${jsonEncode(app)}');
    expect(app['bundle'], 'Tap Code.app');
    expect(app['bundleName'], 'Tap Code');
    expect(app['displayName'], 'Tap Code');
    expect(app['executable'], 'Tap-Code-Client');
    // Finder 設成顯示所有副檔名時帶「.app」。
    expect(app['finderName'], matches(RegExp(r'^Tap Code(\.app)?$')));
    expect(app['runningName'], 'Tap Code');
  });

  test('鑰匙圈：臨時簽名的 debug 版沒有權限（-34018），記住的伺服器改存在 App 的資料夾，讀得回來', () async {
    final store = KeychainStore();
    final before = await store.load();
    const server = Server(id: 'mac7-check', name: '检查', address: 'http://127.0.0.1:1', token: 'not-a-secret');
    await store.save([server]);
    expect(store.inFile, isTrue);
    final again = await KeychainStore().load();
    expect([for (final item in again) item.id], ['mac7-check']);
    await store.save(before);
  });

  testWidgets('標籤列：點會話開標籤、點標籤換過去、拖動排序、右鍵選單、X 結束會話要確認', (tester) async {
    await open(tester);
    await _shot(tester, 'b0-home');
    for (final name in _names) {
      await _clickOn(tester, _inSidebar(name));
      await _until(tester, () => prefs.lastSession == ids[name] && _shown(_tab(name)), what: '點「$name」開標籤');
    }
    expect(
      [
        for (final id in prefs.tabs.ids)
          if (ids.containsValue(id)) id,
      ],
      [for (final name in _names) ids[name]],
    );
    await tester.pump(const Duration(milliseconds: 500));
    await _shot(tester, 'b1-tabs');
    // 點標籤換過去。
    await _clickOn(tester, _tab('乙：整理样式'));
    await _until(tester, () => prefs.lastSession == ids['乙：整理样式'], what: '點標籤換到乙');
    // 拖動排序：甲拖到丙的右邊。
    final from = tester.getCenter(_tab('甲：修复登录').first);
    final to = tester.getRect(_tab('丙：补充测试').first).centerRight - const Offset(4, 0);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: from);
    await mouse.down(from);
    await tester.pump(const Duration(milliseconds: 30));
    for (var step = 1; step <= 12; step++) {
      await mouse.moveTo(Offset.lerp(from, Offset(to.dx, from.dy), step / 12)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pump(const Duration(milliseconds: 200));
    await _shot(tester, 'b2-drag');
    await mouse.up();
    await mouse.removePointer();
    await _frames(tester);
    final order = [
      for (final id in prefs.tabs.ids)
        if (ids.containsValue(id)) id,
    ];
    expect(order, [ids['乙：整理样式'], ids['丙：补充测试'], ids['甲：修复登录'], ids['丁：临时会话']], reason: '拖動後的順序');
    expect(prefs.lastSession, ids['乙：整理样式'], reason: '拖動不算點選');
    // 右鍵選單。
    await _clickOn(tester, _tab('丙：补充测试'), buttons: kSecondaryMouseButton);
    await _until(tester, () => _shown(_label('关闭标签（继续运行）')), what: '標籤的右鍵選單');
    await tester.pump(const Duration(milliseconds: 200));
    await _shot(tester, 'b3-tab-menu');
    for (final item in ['关闭其他标签', '关闭右侧标签', '结束会话…']) {
      expect(_label(item), findsOneWidget);
    }
    await _clickOn(tester, _label('关闭标签（继续运行）'));
    await _until(tester, () => !prefs.tabs.ids.contains(ids['丙：补充测试']), what: '關掉丙的標籤');
    expect(workspace.session(ids['丙：补充测试']!)?.running, isTrue, reason: '只關標籤，會話繼續運行');
    // X：還在跑的先確認，0.6 秒後才按得下。
    await _clickOn(tester, _label('结束会话「丁：临时会话」'));
    await _until(tester, () => _shown(find.text('结束会话？CLI 进程会立即终止，保留的输出仍可查看。')), what: 'X 先問要不要結束');
    await tester.pump(const Duration(milliseconds: 700));
    await _shot(tester, 'b4-tab-confirm');
    await _clickOn(tester, _label('结束会话').last);
    await _until(
      tester,
      () => workspace.session(ids['丁：临时会话']!)?.running == false && !prefs.tabs.ids.contains(ids['丁：临时会话']),
      seconds: 15,
      what: '結束丁並關掉標籤',
    );
    await close(tester);
  });

  testWidgets('快捷鍵（經 AppKit 送）：⌘K、⌘⇧F、⌥↑↓、⌥⇧↓、⌘1、⌘F、⌘B；輸入卡有焦點時也照樣', (tester) async {
    await open(tester);
    await _clickOn(tester, _inSidebar('甲：修复登录'));
    await _until(tester, () => prefs.lastSession == ids['甲：修复登录'], what: '看甲');
    // ⌘K 打開、再按收起搜尋面板。
    await _press(tester, 'k', ['cmd']);
    await _until(tester, () => _shown(find.byType(Palette)), what: '⌘K 打開搜索会话与操作');
    await tester.pump(const Duration(milliseconds: 300));
    await _shot(tester, 'c1-palette');
    await _press(tester, 'k', ['cmd']);
    await _until(tester, () => !_shown(find.byType(Palette)), what: '⌘K 收起搜尋面板');
    // ⌘⇧F 搜索所有对话，Esc 收起。
    await _press(tester, 'f', ['cmd', 'shift']);
    await _until(tester, () => _shown(find.byType(SearchSheet)), what: '⌘⇧F 打開搜索所有对话');
    await tester.pump(const Duration(milliseconds: 300));
    await _shot(tester, 'c2-search');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(find.byType(SearchSheet)), what: 'Esc 收起搜索所有对话');
    // ⌥↓、⌥↑：會話欄裡看得到的下一個、上一個（換到哪一個由元件測試驗，這裡看按鍵經 AppKit 進得來）。
    await _press(tester, 'down', ['alt']);
    await _until(tester, () => prefs.lastSession != ids['甲：修复登录'], what: '⌥↓ 換到下一個會話');
    debugPrint('⌥↓ 換到：${workspace.session(prefs.lastSession!)?.title}');
    await _press(tester, 'up', ['alt']);
    await _until(tester, () => prefs.lastSession == ids['甲：修复登录'], what: '⌥↑ 換回甲');
    // ⌥⇧↓：下一個在等你或有新回复的（丙在等你批准；別的會話剛回過話也算，挑哪一個由元件測試驗）。
    await _press(tester, 'down', ['alt', 'shift']);
    await _until(tester, () => prefs.lastSession != ids['甲：修复登录'], what: '⌥⇧↓ 換到在等你的會話');
    debugPrint('⌥⇧↓ 換到：${workspace.session(prefs.lastSession!)?.name}');
    // 前面 ⌥↓ 看過終端會話：換走之後，藏起來的終端不能把焦點拿回去（不然 ⌘1 與打的字都進到那裡）。
    await _frames(tester, 10);
    final focus = FocusManager.instance.primaryFocus?.context;
    expect(focus == null || TickerMode.valuesOf(focus).enabled, isTrue, reason: '焦點不在看不到的會話裡：${_focusInfo()}');
    // ⌘1：第一個置頂的（乙）。
    await _press(tester, '1', ['cmd']);
    await _until(tester, () => prefs.lastSession == ids['乙：整理样式'], what: '⌘1 換到置頂的乙');
    // ⌘F：對話內搜尋；Esc 收起。
    await _press(tester, 'f', ['cmd']);
    await _until(tester, () => _shown(find.byType(ChatSearchBar)), what: '⌘F 打開對話內搜尋');
    await tester.pump(const Duration(milliseconds: 200));
    await _shot(tester, 'c3-find');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(find.byType(ChatSearchBar)), what: 'Esc 收起對話內搜尋');
    // ⌘B：收起、展開會話欄。
    await _press(tester, 'b', ['cmd']);
    await _until(tester, () => !prefs.sidebar, what: '⌘B 收起會話欄');
    await tester.pump(const Duration(milliseconds: 300));
    await _shot(tester, 'c4-rail');
    await _press(tester, 'b', ['cmd']);
    await _until(tester, () => prefs.sidebar, what: '⌘B 展開會話欄');
    // 輸入卡有焦點：打字進得去；⌥↓ 照樣換會話（不在輸入框裡移游標）、⌘K 照樣打開搜尋面板。
    await _clickOn(tester, _label('会话输入'));
    await _frames(tester);
    await _type(tester, 'hello mac');
    CupertinoTextField field() => tester.widget<CupertinoTextField>(find.byType(CupertinoTextField).first);
    expect(field().controller!.text, 'hello mac', reason: '經 AppKit 打的字進到輸入卡');
    await _shot(tester, 'c5-typed');
    await _press(tester, 'k', ['cmd']);
    await _until(tester, () => _shown(find.byType(Palette)), what: '輸入卡有焦點時 ⌘K 打開搜尋面板');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(find.byType(Palette)), what: 'Esc 收起搜尋面板');
    final before = prefs.lastSession;
    await _clickOn(tester, _label('会话输入'));
    await _press(tester, 'down', ['alt']);
    await _until(tester, () => prefs.lastSession != before, what: '輸入卡有焦點時 ⌥↓ 換會話');
    await _press(tester, 'up', ['alt']);
    await _until(tester, () => prefs.lastSession == before, what: '⌥↑ 換回來');
    // 回車送出：假的 Claude Code 回「收到：hello mac」。
    await _clickOn(tester, _label('会话输入'));
    expect(field().controller!.text, 'hello mac', reason: '換回來草稿還在');
    await _press(tester, 'return');
    await _until(tester, () => field().controller!.text.isEmpty, what: '回車送出');
    await _until(tester, () => _shown(_label(RegExp('收到：hello mac'))), seconds: 20, what: '收到假 Claude Code 的回覆');
    await tester.pump(const Duration(milliseconds: 500));
    await _shot(tester, 'c6-sent');
    await close(tester);
  });

  testWidgets('會話欄：右鍵選單、滑過浮出的「⋯」', (tester) async {
    await open(tester);
    await _clickOn(tester, _inSidebar('甲：修复登录'), buttons: kSecondaryMouseButton);
    await _until(tester, () => _shown(_label('管理会话…')), what: '會話列的右鍵選單');
    await tester.pump(const Duration(milliseconds: 200));
    await _shot(tester, 'd1-row-menu');
    for (final item in ['置顶', '重命名', '在这个项目新建会话', '选择多个', '结束或删除…']) {
      expect(_label(item), findsWidgets, reason: '選單裡有「$item」');
    }
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(_label('管理会话…')), what: 'Esc 收起右鍵選單');
    // 滑過：右邊浮出「⋯」，點了從按鈕下面打開同一份選單。
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(_inSidebar('甲：修复登录').first));
    await _frames(tester);
    await _until(tester, () => _shown(_label('「甲：修复登录」的操作')), what: '滑過浮出「⋯」');
    await _shot(tester, 'd2-hover');
    final more = tester.getCenter(_label('「甲：修复登录」的操作').first);
    await mouse.moveTo(more);
    await mouse.down(more);
    await tester.pump(const Duration(milliseconds: 20));
    await mouse.up();
    await mouse.removePointer();
    await _until(tester, () => _shown(_label('管理会话…')), what: '點「⋯」打開選單');
    await tester.pump(const Duration(milliseconds: 200));
    await _shot(tester, 'd3-more-menu');
    // 管理会话（電腦版是置中的對話框）。
    await _clickOn(tester, _label('管理会话…'));
    await tester.pump(const Duration(milliseconds: 600));
    await _shot(tester, 'e1-manage');
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 400));
    await close(tester);
  });

  testWidgets('選單的鍵盤：「改动」的檔案按右鍵在游標旁、方向鍵與 Esc；頂欄「⋯」的下一層焦點在選單裡時 ⌥↓ 不換會話；輸入卡的「+」收起後接著打字', (tester) async {
    await open(tester);
    await _clickOn(tester, _inSidebar('甲：修复登录'));
    await _until(tester, () => prefs.lastSession == ids['甲：修复登录'], what: '看甲');
    // 前面的測試可能已打開右側欄（記在偏好裡）：按鈕寫「展开／打开」時才點。
    final openInspector = _label(RegExp(r'^(展开|打开)右侧栏'));
    if (_shown(openInspector)) {
      await _clickOn(tester, openInspector);
      await tester.pump(const Duration(milliseconds: 400));
    }
    await _until(tester, () => _shown(_inInspector(RegExp('^改动'))), what: '右側欄');
    await _clickOn(tester, _inInspector(RegExp('^改动')));
    await _until(tester, () => _shown(_inInspector(RegExp(r'^login\.ts'))), what: '「改动」列出 login.ts');
    String? focusedText() =>
        FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>()?.controller.text;
    final row = tester.getRect(_inInspector(RegExp(r'^login\.ts')).first);
    final at = Offset(row.left + 60, row.center.dy);
    await _click(tester, at, buttons: kSecondaryMouseButton);
    await _until(tester, () => _shown(_label('查看整个文件')), what: '「改动」的檔案按右鍵');
    await tester.pump(const Duration(milliseconds: 300));
    await _shot(tester, 'g1-changes-menu');
    // 選單在游標旁：右邊放不下時右緣貼著游標，上緣在游標那一行（元件測試驗到小數，這裡看實機上沒有偏到別處）。
    final item = tester.getRect(_label('查看整个文件').first);
    debugPrint('右鍵在 $at，「查看整个文件」在 $item');
    expect(item.top, inInclusiveRange(at.dy - 8, at.dy + 80), reason: '選單從游標那一行往下');
    expect(item.right, inInclusiveRange(at.dx - 16, at.dx + 240), reason: '選單貼著游標');
    // 方向鍵在選單裡移動、Esc 收起。滑鼠按在列上時輸入框已先失焦（macOS 上點到輸入框外面就失焦，網頁端按在列上也會），
    // 收起後焦點不回輸入卡，跟網頁端一樣；再點輸入卡照常打得進字。
    await _press(tester, 'down');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(_label('查看整个文件')), what: 'Esc 收起右鍵選單');
    await _clickOn(tester, _label('会话输入'));
    await _type(tester, 'menu ok');
    expect(focusedText(), contains('menu ok'), reason: '再點輸入卡打得進字：${_focusInfo()}');
    await _press(tester, 'a', ['cmd']);
    await _press(tester, 'backspace');
    // 頂欄「⋯」→「预览开发服务器…」：換到下一層時焦點放進選單，這時 ⌥↓ 不換會話；Tab 移動；兩次 Esc 收起。
    await _clickOn(tester, _label('更多操作'));
    await _until(tester, () => _shown(_label('预览开发服务器…')), what: '頂欄「⋯」');
    await tester.pump(const Duration(milliseconds: 200));
    await _clickOn(tester, _label('预览开发服务器…'));
    await _until(tester, () => _shown(_label(RegExp('^其他端口'))), what: '「预览开发服务器」那一層');
    await tester.pump(const Duration(milliseconds: 400));
    expect(focusedText(), isNull, reason: '換到下一層時焦點放進選單：${_focusInfo()}');
    final before = prefs.lastSession;
    await _press(tester, 'down', ['alt']);
    await _frames(tester, 10);
    expect(prefs.lastSession, before, reason: '焦點在選單裡時 ⌥↓ 不換會話');
    await _press(tester, 'tab');
    await _shot(tester, 'g2-dev-ports-tab');
    await _press(tester, 'escape');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(_label(RegExp('^其他端口'))), what: '兩次 Esc 收起選單');
    // 輸入卡的「+」：按鈕在輸入卡裡，點了輸入框不失焦；Esc 收起後焦點回輸入框，接著打字。
    await _clickOn(tester, _label('会话输入'));
    await _type(tester, 'plus');
    await _clickOn(tester, _label('更多输入方式'));
    await _until(tester, () => _shown(_label('上传图片')), what: '輸入卡的「+」選單');
    await tester.pump(const Duration(milliseconds: 200));
    await _shot(tester, 'g3-plus');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(_label('上传图片')), what: 'Esc 收起「+」選單');
    await _type(tester, ' ok');
    expect(focusedText(), contains('plus ok'), reason: '「+」收起後焦點回輸入框：${_focusInfo()}');
    await _press(tester, 'a', ['cmd']);
    await _press(tester, 'backspace');
    // 收回右側欄（偏好會留給後面的測試）。
    await _clickOn(tester, _label('收起右侧栏'));
    await tester.pump(const Duration(milliseconds: 400));
    await close(tester);
  });

  testWidgets('電腦版：審批模式選單、提醒讓出並排的右側欄、狀態列的小框、收尾列的「更多」與回退選單的鍵盤、終端的框線', (tester) async {
    // 甲要有一輪對話（收尾列與「更多」）：沒有時先送一則，等假的 CLI 做完。
    final first = ids['甲：修复登录']!;
    Future<bool> answered() async {
      final events = (await _api('GET', '/sessions/$first/transcript')) as Map?;
      return (events?['events'] as List? ?? const []).isNotEmpty;
    }

    if (!await answered()) await _api('POST', '/sessions/$first/queue', {'text': '跑一下测试，看看哪里有问题'});
    await open(tester);
    await _clickOn(tester, _inSidebar('甲：修复登录'));
    await _until(tester, () => prefs.lastSession == first, what: '看甲');
    // 1. 審批模式的選單（網頁端 1280×860：寬 260，一行的一項 32）。
    final modes = _label(RegExp('^审批模式'));
    // 換到甲的那一刻輸入卡可能還沒畫出膠囊：先等它出現。
    await _until(tester, () => _shown(modes), what: '審批模式膠囊');
    // 剛打開會話時還沒拿到輸入權，膠囊照設計是停用的（點了沒反應）：點到打開為止。
    for (var attempt = 0; attempt < 10 && !_shown(_label(RegExp('^Plan mode'))); attempt++) {
      await _clickOn(tester, modes);
      await tester.pump(const Duration(milliseconds: 500));
    }
    await _until(tester, () => _shown(_label(RegExp('^Plan mode'))), seconds: 5, what: '點了審批模式打開選單');
    await tester.pump(const Duration(milliseconds: 300));
    final plan = tester.getRect(_label(RegExp('^Plan mode')).first);
    debugPrint('Plan mode 那一項 $plan');
    await _shot(tester, 'h1-mode-menu');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(_label(RegExp('^Plan mode'))), what: 'Esc 收起審批模式的選單');
    // 2. 提醒小卡：右側欄並排時排在它左邊 16（網頁端 `.main > .toasts` 的 right 加上 --insp-col），上緣 58。
    final openInspector = _label(RegExp(r'^(展开|打开)右侧栏'));
    if (_shown(openInspector)) {
      await _clickOn(tester, openInspector);
      await tester.pump(const Duration(milliseconds: 400));
    }
    await _until(tester, () => _shown(find.byType(Inspector)), what: '右側欄');
    await _clickOn(tester, _label('更多操作'));
    await _until(tester, () => _shown(_label('复制终端输出')), what: '頂欄「⋯」');
    await tester.pump(const Duration(milliseconds: 200));
    await _clickOn(tester, _label('复制终端输出'));
    final toastText = find.textContaining(RegExp('已复制终端输出|终端还没有输出'));
    await _until(tester, () => _shown(toastText), what: '提醒小卡');
    await tester.pump(const Duration(milliseconds: 300));
    final card = tester.getRect(
      find
          .ancestor(
            of: toastText.first,
            matching: find.byWidgetPredicate((widget) => widget is Container && widget.decoration is BoxDecoration),
          )
          .first,
    );
    final inspector = tester.getRect(find.byType(Inspector).first);
    debugPrint('提醒 $card，右側欄 $inspector');
    await _shot(tester, 'h2-toast-docked');
    // 網頁端的 --insp-col 是卡片寬加上左右各一半的留白（inspectorLayout.ts 的 PANEL_GUTTER）：提醒的右緣在整欄的左緣
    // 再往左 16。卡片左右的留白一樣寬，照右邊那一段算。
    final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
    final gutter = width - inspector.right;
    expect(card.right, closeTo(inspector.left - gutter - 16, 1.5), reason: '提醒排在並排的右側欄（整欄）左邊 16');
    expect(card.top, closeTo(58, 1.5), reason: '上緣 58');
    await _clickOn(tester, _label('收起右侧栏'));
    await tester.pump(const Duration(milliseconds: 400));
    // 3. 狀態列的小框：整体状况、更多與「设备」那一層。
    await _clickOn(tester, _label(RegExp('^整体状况')));
    await tester.pump(const Duration(milliseconds: 400));
    await _shot(tester, 'h3-overview');
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 300));
    // 電腦版的狀態列沒有「更多」，设备直接是一顆小鈕（「1 台设备，查看设备」）。
    await _clickOn(tester, _label(RegExp('查看设备\$')));
    await tester.pump(const Duration(milliseconds: 500));
    await _shot(tester, 'h5-devices');
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 300));
    // 4. 收尾列的「更多」：最後一輪的「⋯」（从这里分叉、回到这一轮之前），選「回到这一轮之前」打開回退的動作選單，
    //    方向鍵移到「算了」按回車（不改對話），收起後對話照舊。
    final more = _label(RegExp('^更多操作：'));
    await _until(tester, () => _shown(more), seconds: 30, what: '收尾列的「更多」（甲做完一輪）');
    await _clickOn(tester, more.last);
    await _until(tester, () => _shown(_label('回到这一轮之前')), what: '「更多」選單');
    await tester.pump(const Duration(milliseconds: 300));
    await _shot(tester, 'h6-turn-more');
    await _clickOn(tester, _label('回到这一轮之前'));
    await _until(tester, () => _shown(_label('算了')), seconds: 15, what: '回退的動作選單');
    await tester.pump(const Duration(milliseconds: 300));
    await _shot(tester, 'h7-rewind-menu');
    for (var i = 0; i < 4; i++) {
      await _press(tester, 'down');
    }
    await _shot(tester, 'h8-rewind-keys');
    await _press(tester, 'return');
    await _until(tester, () => !_shown(_label('算了')), what: '回車選「算了」收起回退選單');
    await tester.pump(const Duration(milliseconds: 600));
    expect(_shown(more), isTrue, reason: '選了「算了」對話照舊');
    // 5. 終端：Claude Code 的框線是 1 個 CSS 像素的實線（照 xterm.js 自己畫），沒有焦點時不畫游標。
    final views = _label('显示方式');
    await _clickOn(tester, find.descendant(of: views, matching: _label('终端')));
    await tester.pump(const Duration(milliseconds: 900));
    await _shot(tester, 'h9-terminal');
    await _clickOn(tester, find.descendant(of: views, matching: _label('对话')));
    await tester.pump(const Duration(milliseconds: 400));
    await close(tester);
  });

  testWidgets('電腦版：膠囊與待發送清單的滑過底色、審批模式與思考強度選單的高、新会话頁 CLI 膠囊的圖示', (tester) async {
    await open(tester);
    await _clickOn(tester, _inSidebar('甲：修复登录'));
    await _until(tester, () => prefs.lastSession == ids['甲：修复登录'], what: '看甲');
    await tester.pump(const Duration(milliseconds: 600));
    // 1. 審批模式膠囊：滑鼠移上去是淡灰底 #f3f3f5、字 #090910（網頁端 `@media (hover: hover)`），移開就回去。
    final modes = _label(RegExp('^审批模式'));
    await _until(tester, () => _shown(modes), what: '審批模式膠囊');
    // 剛打開會話時還沒拿到輸入權，膠囊照設計是停用的（停用時滑過不變色）：等它可以點。
    await _until(
      tester,
      () => tester.getSemantics(modes.first).getSemanticsData().flagsCollection.isEnabled == ui.Tristate.isTrue,
      seconds: 15,
      what: '審批模式膠囊可以點（拿到輸入權）',
    );
    final chip = tester.getRect(modes.first);
    final before = await _pixel(tester, Offset(chip.left + 3, chip.center.dy));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: chip.center);
    await _frames(tester);
    final hovered = await _pixel(tester, Offset(chip.left + 3, chip.center.dy));
    debugPrint('審批模式膠囊 $chip：滑過前 $before，滑過 $hovered');
    await _shot(tester, 'k1-chip-hover');
    expect(hovered, _near(const Color(0xfff3f3f5)), reason: '滑過時淡灰底');
    await mouse.moveTo(Offset(chip.center.dx, chip.top - 120));
    await _frames(tester);
    expect(await _pixel(tester, Offset(chip.left + 3, chip.center.dy)), _near(before), reason: '移開後照原樣');
    await mouse.removePointer();
    // 2. 審批模式、思考強度的選單照網頁端的小數行高佔高（網頁端 1280×860：244、234）。
    Finder panel() => find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_MenuPanel');
    Future<Rect> menu(Finder chip) async {
      // 剛打開會話時還沒拿到輸入權，膠囊照設計是停用的：點到打開為止（打開了就不再點，再點會收起）。
      for (var attempt = 0; attempt < 10 && !_shown(panel()); attempt++) {
        await _clickOn(tester, chip);
        await tester.pump(const Duration(milliseconds: 500));
      }
      await _until(tester, () => _shown(panel()), seconds: 5, what: '打開選單');
      await tester.pump(const Duration(milliseconds: 400));
      return tester.getRect(panel().first);
    }

    final modeMenu = await menu(modes);
    debugPrint('審批模式的選單 $modeMenu');
    await _shot(tester, 'k2-mode-menu');
    expect(modeMenu.height, closeTo(244, 1), reason: '審批模式的選單高 244');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(panel()), what: 'Esc 收起審批模式的選單');
    final effort = _label(RegExp('^思考强度'));
    if (_shown(effort)) {
      final effortMenu = await menu(effort);
      debugPrint('思考強度的選單 $effortMenu');
      await _shot(tester, 'k3-effort-menu');
      expect(effortMenu.height, closeTo(234, 1), reason: '思考強度的選單高 234');
      await _press(tester, 'escape');
      await _until(tester, () => !_shown(panel()), what: 'Esc 收起思考強度的選單');
    } else {
      debugPrint('甲的輸入卡上沒有思考強度膠囊，略過');
    }
    // 3. 待發送清單：丙在等你批准，這時送的會排著（「安装依赖」已經送出、正等批准）；按鈕滑過淡灰底，只給滑鼠。
    //    排的這一則最後刪掉，不影響其他項目。
    final third = ids['丙：补充测试']!;
    final queued = (await _api('POST', '/sessions/$third/queue', {'text': '再看看日志'}))! as Map;
    await _clickOn(tester, _inSidebar('丙：补充测试'));
    await _until(tester, () => prefs.lastSession == ids['丙：补充测试'], what: '看丙');
    final edit = _label('编辑');
    await _until(tester, () => _shown(edit), seconds: 15, what: '待發送清單的「编辑」');
    await tester.pump(const Duration(milliseconds: 400));
    final button = tester.getRect(edit.last);
    final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await pointer.addPointer(location: button.center);
    await _frames(tester);
    final queueHover = await _pixel(tester, Offset(button.left + 2, button.center.dy));
    debugPrint('待發送清單的「编辑」$button：滑過 $queueHover');
    await _shot(tester, 'k4-queue-hover');
    await pointer.removePointer();
    await _api('DELETE', '/sessions/$third/queue/${queued['id']}');
    // 4. 新会话頁：CLI 膠囊的圖示 14 個 CSS 像素（以前沒乘 desktopPx，15.1），跟项目目录膠囊的資料夾圖示一樣大。
    await _clickOn(tester, _inSidebar('新会话'));
    final cli = _label(RegExp('^CLI：'));
    await _until(tester, () => _shown(cli), seconds: 10, what: '新会话頁的 CLI 膠囊');
    await tester.pump(const Duration(milliseconds: 400));
    final icon = tester.getRect(find.descendant(of: cli.first, matching: find.byType(AgentIcon)).first);
    debugPrint('CLI 膠囊的圖示 $icon');
    await _shot(tester, 'k5-new-draft');
    expect(icon.width, closeTo(14, 0.2), reason: 'CLI 膠囊的圖示 14');
    final pill = tester.getRect(cli.first);
    final hover = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await hover.addPointer(location: pill.center);
    await _frames(tester);
    await _shot(tester, 'k6-new-draft-hover');
    await hover.removePointer();
    await close(tester);
  });

  testWidgets('電腦版：狀態列照 CSS 像素、App 自己的提醒有「×」、「复制为图片」的小框、首頁的方案與最近的對話', (tester) async {
    await open(tester);
    await _clickOn(tester, _inSidebar('甲：修复登录'));
    await _until(tester, () => prefs.lastSession == ids['甲：修复登录'], what: '看甲');
    final modes = _label(RegExp('^审批模式'));
    await _until(tester, () => _shown(modes), what: '審批模式膠囊');
    await tester.pump(const Duration(milliseconds: 600));
    // 1. 狀態列：內距 7、圖示 13、各顆之間隔 8（跟網頁端 1280×860 的 status 情境比截圖）。
    await _shot(tester, 'm1-status');
    // 2. App 自己的提醒（「复制终端输出」的結果，網頁端是打開「复制输出」那一頁）有「×」，按了就收起。
    await _clickOn(tester, _label('更多操作'));
    await _until(tester, () => _shown(_label('复制终端输出')), what: '頂欄「⋯」');
    await tester.pump(const Duration(milliseconds: 200));
    await _clickOn(tester, _label('复制终端输出'));
    final dismiss = _label('关闭提示');
    await _until(tester, () => _shown(dismiss), what: '提醒的「×」');
    await tester.pump(const Duration(milliseconds: 300));
    final box = tester.getRect(dismiss.first);
    debugPrint('提醒的「×」$box');
    await _shot(tester, 'm2-toast-close');
    expect(box.width, closeTo(26, 0.5), reason: '「×」26 見方');
    await _clickOn(tester, dismiss);
    await _until(tester, () => !_shown(dismiss), what: '按「×」收起提醒');
    // 3. 「复制为图片」的小框：打開之後等兩秒照樣開著（以前對話一捲動就收起）。
    final share = _label(RegExp('^把这一轮复制为图片'));
    await _until(tester, () => _shown(share), seconds: 15, what: '收尾列的「复制为图片」');
    await _clickOn(tester, share.last);
    await _until(tester, () => _shown(_label('复制图片')), seconds: 10, what: '「复制为图片」的小框');
    await tester.pump(const Duration(seconds: 2));
    expect(_shown(_label('复制图片')), isTrue, reason: '小框照樣開著');
    await _shot(tester, 'm3-share');
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 400));
    // 4. 首頁：方案標籤、「＋」按鈕與最近的對話照 CSS 像素。
    await _clickOn(tester, _inSidebar('新会话'));
    await _until(tester, () => _shown(_label(RegExp('^CLI：'))), seconds: 10, what: '新会话頁');
    await tester.pump(const Duration(milliseconds: 400));
    await _shot(tester, 'm4-new-draft');
    await close(tester);
  });

  testWidgets('電腦版：繁體轉換字典的載入時間、等你卡片照 CSS 像素、搜索所有对话的說明靠上、網頁預覽的縮放、Agent 設定的下拉選單不省略', (tester) async {
    // 1. 繁體轉換的字典：另建一個載入器（App 共用的那一份可能已經被前面打開的輸入卡載好），量第一次載入（讀資源、在另一個
    //    isolate 解開 JSON、分段建引擎、自檢）要多久。Flutter 網頁版沒有 isolate，單執行緒耗時明顯更長。
    final watch = Stopwatch()..start();
    final engine = await ZhTwLoader().load();
    watch.stop();
    debugPrint('繁體轉換字典第一次載入：${watch.elapsedMilliseconds} ms');
    expect(engine.convert('这个软件'), '這個軟體');
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)), reason: '原生版第一次載入');
    await open(tester);
    // 2. 丙在等你批准：卡片的標題圖示 16、與標題隔 8（以前沒乘 CSS 像素：17.2、8.6）。
    await _clickOn(tester, _inSidebar('丙：补充测试'));
    await _until(tester, () => prefs.lastSession == ids['丙：补充测试'], what: '看丙');
    final card = find.byType(WaitingCard);
    await _until(tester, () => _shown(card), seconds: 15, what: '丙的等你卡片');
    await tester.pump(const Duration(milliseconds: 400));
    final shield = find.byWidgetPredicate((widget) => widget is TapIconView && widget.icon == TapIcon.shieldQuestion);
    final head = tester.getRect(find.descendant(of: card, matching: shield).first);
    final title = tester.getRect(find.descendant(of: card, matching: find.textContaining('在等你批准')).first);
    debugPrint('等你卡片：標題圖示 $head，標題 $title');
    await _shot(tester, 'n1-approval');
    expect(head.width, closeTo(16, 0.2), reason: '標題圖示 16');
    expect(title.left - head.right, closeTo(8, 0.2), reason: '圖示與標題隔 8');
    // 3. ⌘⇧F 搜索所有对话：還沒打字時的說明照文流靠上（網頁端 1280×860：範圍那一排的字 398.6、說明 442；以前 App 在
    //    120 高的區塊裡置中，低 43）。
    await _press(tester, 'f', ['cmd', 'shift']);
    final sheet = find.byType(SearchSheet);
    await _until(tester, () => _shown(sheet), what: '⌘⇧F 打開搜索所有对话');
    await tester.pump(const Duration(milliseconds: 400));
    final scope = tester.getRect(find.descendant(of: sheet, matching: find.text('提问与回复')).first);
    final note = tester.getRect(find.descendant(of: sheet, matching: find.textContaining('所有对话里的提问和回复')).first);
    debugPrint('搜索所有对话：範圍 $scope，說明 $note');
    await _shot(tester, 'n2-search');
    expect(note.top - scope.top, closeTo(442 - 398.6, 2), reason: '說明照文流靠上');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(sheet), what: 'Esc 收起搜索所有对话');
    // 4. 右側欄「文件」打開 page.html（測試後端的專案裡寬 200 的方塊）：框裡的 CSS 像素就是畫面上的點，網頁端的 iframe
    //    不跟著介面放大。電腦版整個畫面放大 14/13，以前框跟著放大（畫面上 400 寬的框裡 innerWidth 371），框反過來縮回去。
    await _clickOn(tester, _inSidebar('甲：修复登录'));
    await _until(tester, () => prefs.lastSession == ids['甲：修复登录'], what: '看甲');
    if (_shown(_label(RegExp(r'^(展开|打开)右侧栏')))) {
      await _clickOn(tester, _label(RegExp(r'^(展开|打开)右侧栏')));
      await tester.pump(const Duration(milliseconds: 400));
    }
    await _until(tester, () => _shown(_inInspector('文件')), what: '右側欄');
    await _clickOn(tester, _inInspector('文件'));
    await _until(tester, () => _shown(_inInspector('page.html')), what: '文件分頁列出 page.html');
    await _clickOn(tester, _inInspector('page.html'));
    final view = find.byType(WebViewWidget);
    await _until(tester, () => _shown(view), seconds: 15, what: 'page.html 的網頁預覽');
    final frame = tester.widget<WebViewWidget>(view.first).platform.params.controller;
    Object? state;
    for (var i = 0; i < 100 && state != 'complete'; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      try {
        state = await frame.runJavaScriptReturningResult('document.readyState');
      } on Object {
        state = null;
      }
    }
    expect(state, 'complete', reason: '網頁預覽載入完成');
    final inner = await frame.runJavaScriptReturningResult('window.innerWidth') as num;
    final ratio = await frame.runJavaScriptReturningResult('window.devicePixelRatio') as num;
    final shown = tester.getRect(view.first);
    debugPrint(
      '網頁預覽：框在畫面上 $shown，框裡 innerWidth $inner、devicePixelRatio $ratio（畫面寬 ÷ innerWidth = ${shown.width / inner}）',
    );
    await _shot(tester, 'n3-web-preview');
    expect(inner, closeTo(shown.width, 1), reason: '框裡的 innerWidth 是畫面上的寬');
    // 回到文件列表（後面「程式碼編輯器」那一項從檔案樹點 src）。
    await _clickOn(tester, _inInspector('回到文件列表'));
    await _until(tester, () => _shown(_inInspector('src')), what: '回到文件列表');
    // 5. 設定 → Agent → Claude Code → 权限：「审批模式」選中的那一項照 macOS 的系統字型也是完整的（以前寬少 2，截成
    //    「不设（每次询…」）。
    await _clickOn(tester, _inSidebar('设置'));
    await tester.pump(const Duration(milliseconds: 900));
    await _clickOn(tester, _label('Agent'));
    await _until(tester, () => _shown(_label('Claude Code 的设置')), what: '設定的 Agent 清單');
    await _clickOn(tester, _label('Claude Code 的设置'));
    await _until(tester, () => _shown(_label('权限')), seconds: 10, what: 'Claude Code 的設定');
    await _clickOn(tester, _label('权限'));
    final mode = _label('审批模式');
    await _until(tester, () => _shown(mode), seconds: 10, what: '权限頁的「审批模式」');
    await tester.pump(const Duration(milliseconds: 400));
    final value = find.descendant(of: mode.first, matching: find.byType(Text)).first;
    final paragraph = tester.renderObject<RenderParagraph>(value);
    debugPrint('审批模式：${tester.widget<Text>(value).data}，選單 ${tester.getRect(mode.first)}，字 ${tester.getRect(value)}');
    await _shot(tester, 'n4-permissions');
    expect(paragraph.didExceedMaxLines, isFalse, reason: '選中的那一項不省略');
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 500));
    await close(tester);
  });

  testWidgets('電腦版：開發伺服器預覽從狀態列打開，WKWebView 的外殼頁載得到開發伺服器的頁面', (tester) async {
    // 假的 Claude Code 收到「开发服务器 <埠>」在自己的程序樹裡開 http.server（列出專案的檔案）。預覽照網頁端只能在
    // iframe 裡打開：原生版先載一頁只有一個 iframe 的外殼頁（dev_preview.dart），這裡確認 macOS 的 WKWebView 這條路通。
    // 用乙（前面幾項的回退、收尾列都在甲上，甲多一輪會改到它們重跑時的樣子）。
    final first = ids['乙：整理样式']!;
    await _api('POST', '/sessions/$first/queue', {'text': '开发服务器 5174'});
    for (var i = 0; i < 60; i++) {
      final ports = (await _api('GET', '/sessions/$first/ports'))! as Map;
      if ((ports['ports'] as List).any((item) => (item as Map)['port'] == 5174)) break;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    await open(tester);
    await _clickOn(tester, _inSidebar('乙：整理样式'));
    await _until(tester, () => prefs.lastSession == first, what: '看乙');
    final chip = _label(RegExp(r'^预览开发服务器，端口 .*5174'));
    await _until(tester, () => _shown(chip), seconds: 15, what: '狀態列的「:5174」');
    await _clickOn(tester, chip);
    final view = find.byType(WebViewWidget);
    await _until(tester, () => _shown(view), seconds: 15, what: '預覽的框');
    final frame = tester.widget<WebViewWidget>(view.first).platform.params.controller;
    // 外殼頁裡的 iframe 是開發伺服器的頁面（另一個來源，讀不到內容）：等外殼頁載好、iframe 的大小撐滿外殼頁。
    Object? state;
    for (var i = 0; i < 100 && state != 'complete'; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      try {
        state = await frame.runJavaScriptReturningResult('document.readyState');
      } on Object {
        state = null;
      }
    }
    expect(state, 'complete', reason: '外殼頁載入完成');
    final frames = await frame.runJavaScriptReturningResult('document.querySelectorAll("iframe").length') as num;
    // 外殼頁的 baseUrl 是預覽的來源（cookie 才算同一個網站），iframe 跟它同源：讀得到框裡的字就是開發伺服器的頁面載進來了
    // （http.server 列出專案的檔案：「Directory listing for /」）。讀不到（跨來源）也代表框已經離開空白頁，照實記下。
    const probe =
        '(function(){var f=document.getElementById("frame");try{var d=f.contentDocument;'
        'return d&&d.body?d.body.innerText.slice(0,60):"";}catch(e){return "cross-origin";}})()';
    var inner = '';
    for (var i = 0; i < 100 && !inner.contains('Directory listing') && inner != 'cross-origin'; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      inner = '${await frame.runJavaScriptReturningResult(probe)}';
    }
    final shown = tester.getRect(view.first);
    debugPrint('開發伺服器預覽：框在畫面上 $shown，外殼頁裡 iframe $frames 個，框裡：$inner');
    await _shot(tester, 'p1-dev-preview');
    expect(frames, 1, reason: '外殼頁裡有一個 iframe');
    expect(inner.contains('Directory listing') || inner == 'cross-origin', isTrue, reason: '框裡載入了開發伺服器的頁面');
    // 停靠還是全屏照會話區的寬（780 以上才停靠，dev_preview_test 驗）：前面幾項打開過右側欄時會話區不夠寬，照設計全屏。
    expect(shown.width, greaterThan(300), reason: '預覽的框有畫出來');
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 500));
    await close(tester);
  });

  testWidgets('電腦版：HTML 檔的標注在 WKWebView 裡跑網頁端的標注腳本，點元素出現記號、截圖、放進輸入卡', (tester) async {
    // 假的 Claude Code 收到「写网页」用 Write 寫一頁 report.html（標題、兩個按鈕、一段字，載入完 console.error 一條、請求一個
    // 不存在的檔）。右側欄「文件」打開它、按預覽列的「标注」：原生版先載一頁外殼頁（放在 App 連的那台的來源），iframe 加沙盒載入
    // 開了標注的預覽網址，後端在網頁裡加進網頁端的標注腳本（tap-bridge.js），它只跟外殼頁說話，外殼頁轉給 App。框裡的點擊經
    // MainFlutterWindow.swift 的 DebugHooks 由 AppKit 送給 WKWebView（Flutter 的測試手勢送不進平台的框）。用乙（前面的開發
    // 伺服器預覽也在乙上，這一項在它後面）。
    final id = ids['乙：整理样式']!;
    await _api('POST', '/sessions/$id/queue', {'text': '写网页'});
    for (var i = 0; i < 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final list = (await _api('GET', '/sessions'))! as List;
      final state = ((list.firstWhere((item) => (item as Map)['id'] == id) as Map)['cli'] as Map?)?['state'];
      if (i > 5 && state == 'idle') break;
    }
    await open(tester);
    await _clickOn(tester, _inSidebar('乙：整理样式'));
    await _until(tester, () => prefs.lastSession == id, what: '看乙');
    if (_shown(_label(RegExp(r'^(展开|打开)右侧栏')))) {
      await _clickOn(tester, _label(RegExp(r'^(展开|打开)右侧栏')));
      await tester.pump(const Duration(milliseconds: 400));
    }
    // 分頁的名稱帶著數字（「文件 1」：這段對話寫出了 report.html）。
    final filesTab = _inInspector(RegExp(r'^文件( \d+)?$'));
    await _until(tester, () => _shown(filesTab), what: '右側欄');
    await _clickOn(tester, filesTab);
    await _until(tester, () => _shown(_inInspector('report.html')), seconds: 15, what: '文件分頁列出 report.html');
    await _clickOn(tester, _inInspector('report.html'));
    await _until(tester, () => _shown(_inInspector('标注')), seconds: 15, what: '預覽列的「标注」');
    await _clickOn(tester, _inInspector('标注'));
    final annotator = find.byType(FileAnnotator);
    Finder inPage(Pattern label) => find.descendant(of: annotator, matching: _label(label));
    await _until(tester, () => _shown(annotator), what: '標注頁');
    // 標注腳本連上（說了 ready）才有三種工具。
    await _until(tester, () => _shown(inPage('点元素')), seconds: 20, what: '標注腳本連上（工具出現）');
    await _shot(tester, 'q1-annotator-ready');
    await _clickOn(tester, inPage('点元素'));
    final view = find.descendant(of: annotator, matching: find.byType(WebViewWidget));
    final frame = tester.getRect(view.first);
    // 標題在網頁的左上（body 留白 24、字 28px）：點它。
    final target = await _debug.invokeMethod<String>('click', {'x': frame.left + 80, 'y': frame.top + 45});
    debugPrint('框裡點標題：交給 $target，框在 $frame');
    await _until(tester, () => _shown(find.text('body > h1.title')), seconds: 10, what: '點了的元素出現在面板上');
    // 頁面報錯：載入完 300 毫秒後報的兩條（標注腳本記的）。
    await _until(tester, () => _shown(inPage(RegExp(r'^附上页面报错'))), seconds: 10, what: '頁面報錯');
    await _shot(tester, 'q2-picked');
    // 截圖：標注腳本照這一屏（記號畫在上面），App 打開圖片標注。照不成時寫原因（WKWebView 裡做不到的照實記下）。
    await _clickOn(tester, inPage('截图'));
    final failed = find.textContaining('可以改成上传截图');
    await _until(tester, () => _shown(find.text('完成')) || _shown(failed), seconds: 25, what: '截圖回來（或寫明截不成）');
    final captured = _shown(find.text('完成'));
    debugPrint(captured ? '標注腳本的截圖：成功' : '標注腳本的截圖：失敗 ${tester.widget<Text>(failed.first).data}');
    if (captured) {
      await tester.pump(const Duration(milliseconds: 800));
      await _shot(tester, 'q3-captured');
      await _clickOn(tester, find.text('取消').last);
      await _until(tester, () => _shown(inPage('标注好的预览截图')), what: '截圖留在面板上');
      // 標注腳本照的那一張存下來看（記號是腳本畫的）。
      final image = tester.widget<Image>(find.descendant(of: inPage('标注好的预览截图'), matching: find.byType(Image)));
      final bytes = (image.image as MemoryImage).bytes;
      _shots.createSync(recursive: true);
      File('${_shots.path}/q4-bridge-capture.png').writeAsBytesSync(bytes);
      debugPrint('標注腳本的截圖 ${bytes.length} 位元組');
    }
    // 要改什么：寫一句，放進輸入框。
    await tester.enterText(find.descendant(of: inPage('要改什么'), matching: find.byType(EditableText)), 'title bigger');
    await tester.pump(const Duration(milliseconds: 200));
    await _shot(tester, 'q5-before-send');
    await _clickOn(tester, inPage('放进输入框'));
    await _until(tester, () => !_shown(annotator), seconds: 30, what: '放進輸入框後關掉標注');
    await _until(tester, () => prefs.drafts.text(id).contains('界面反馈'), seconds: 5, what: '輸入卡的草稿是那段話');
    final text = prefs.drafts.text(id);
    debugPrint('放進輸入卡的：\n$text');
    await _shot(tester, 'q6-composer');
    expect(text, startsWith('界面反馈：title bigger\n文件：'));
    expect(text, contains('1. body > h1.title「本周进展」'));
    expect(text, contains('页面报错（2 条）'));
    if (captured) expect(text, contains('截图：'));
    // 草稿清掉（後面的項目照舊）。
    prefs.drafts.change(id, '');
    await close(tester);
  });

  testWidgets('電腦版：經「服务器」連到的會話也能標注（本機轉送時帶上 App 的來源，那台的標注腳本跟外殼頁說話）', (tester) async {
    // 測試後端要是 app/tool/preview/servers.mjs 的甲（乙經配對加進甲的「服务器」）；沒有連著其他伺服器時略過。挑乙的一個
    // Claude Code 會話取名、叫它寫 report.html，在 App 裡經甲打開那台的 HTML 檔標注（請求的 Origin 是 App 連的那台，甲驗證過
    // 之後寫在 x-tap-code-origin 轉給乙）。
    final remote = [for (final item in (await _api('GET', '/servers'))! as List) item as Map].firstOrNull;
    if (remote == null) {
      debugPrint('略過：測試後端沒有連著其他伺服器（用 servers.mjs 的甲）');
      return;
    }
    // 連續 5 分鐘沒打開那台的會話時甲自動斷開（servers.rs 的 IDLE_AFTER）：先連上。
    if (remote['state'] != 'online') {
      await _api('PUT', '/servers/${remote['id']}/connection', {'connected': true});
      for (var i = 0; i < 50; i++) {
        final state = ((await _api('GET', '/servers/${remote['id']}'))! as Map)['state'];
        if (state == 'online') break;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    final relay = '/servers/${remote['id']}/api';
    Future<List<Map>> remoteSessions() async => [
      for (final item in (await _api('GET', '$relay/sessions'))! as List) item as Map,
    ];
    final target = (await remoteSessions()).lastWhere(
      (s) => s['agent'] == 'claude' && s['status'] == 'running' && (s['cli'] as Map?)?['state'] == 'idle',
    );
    final id = target['id']! as String;
    await _api('PATCH', '$relay/sessions/$id', {'name': '远端：写网页'});
    await _api('POST', '$relay/sessions/$id/queue', {'text': '写网页'});
    for (var i = 0; i < 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final state = ((await remoteSessions()).firstWhere((s) => s['id'] == id)['cli'] as Map?)?['state'];
      if (i > 5 && state == 'idle') break;
    }
    await open(tester);
    // App 記著那台斷開了（上面經接口連上不會通知 App）：照使用者那樣按那一組的「连接」。
    if (_shown(_inSidebar('连接'))) {
      await _clickOn(tester, _inSidebar('连接'));
      await tester.pump(const Duration(milliseconds: 400));
    }
    await _until(tester, () => _shown(_inSidebar('远端：写网页')), seconds: 20, what: '會話欄列出那台的會話');
    await _clickOn(tester, _inSidebar('远端：写网页'));
    await _until(tester, () => prefs.lastSession == id, what: '看那台的會話');
    if (_shown(_label(RegExp(r'^(展开|打开)右侧栏')))) {
      await _clickOn(tester, _label(RegExp(r'^(展开|打开)右侧栏')));
      await tester.pump(const Duration(milliseconds: 400));
    }
    final filesTab = _inInspector(RegExp(r'^文件( \d+)?$'));
    await _until(tester, () => _shown(filesTab), what: '右側欄');
    await _clickOn(tester, filesTab);
    await _until(tester, () => _shown(_inInspector('report.html')), seconds: 15, what: '文件分頁列出 report.html');
    await _clickOn(tester, _inInspector('report.html'));
    await _until(tester, () => _shown(_inInspector('标注')), seconds: 15, what: '預覽列的「标注」');
    await _clickOn(tester, _inInspector('标注'));
    final annotator = find.byType(FileAnnotator);
    Finder inPage(Pattern label) => find.descendant(of: annotator, matching: _label(label));
    await _until(tester, () => _shown(annotator), what: '標注頁');
    // 以前到這裡就停住：那台看不到 Origin，不加標注腳本，10 秒後寫「预览页没有回应标注脚本」。
    await _until(tester, () => _shown(inPage('点元素')), seconds: 20, what: '那台的標注腳本連上（工具出現）');
    await _shot(tester, 's1-relay-ready');
    await _clickOn(tester, inPage('点元素'));
    final view = find.descendant(of: annotator, matching: find.byType(WebViewWidget));
    final frame = tester.getRect(view.first);
    final target2 = await _debug.invokeMethod<String>('click', {'x': frame.left + 80, 'y': frame.top + 45});
    debugPrint('框裡點標題：交給 $target2，框在 $frame');
    await _until(tester, () => _shown(find.text('body > h1.title')), seconds: 10, what: '點了的元素出現在面板上');
    await _until(tester, () => _shown(inPage(RegExp(r'^附上页面报错'))), seconds: 10, what: '頁面報錯');
    await _shot(tester, 's2-relay-picked');
    await tester.enterText(find.descendant(of: inPage('要改什么'), matching: find.byType(EditableText)), 'title bigger');
    await tester.pump(const Duration(milliseconds: 200));
    await _clickOn(tester, inPage('放进输入框'));
    await _until(tester, () => !_shown(annotator), seconds: 30, what: '放進輸入框後關掉標注');
    await _until(tester, () => prefs.drafts.text(id).contains('界面反馈'), seconds: 5, what: '輸入卡的草稿是那段話');
    final text = prefs.drafts.text(id);
    debugPrint('放進那台會話的輸入卡的：\n$text');
    await _shot(tester, 's3-relay-composer');
    expect(text, startsWith('界面反馈：title bigger\n文件：'));
    expect(text, contains('截图：@.tap-code/uploads/'));
    expect(text, contains('1. body > h1.title「本周进展」'));
    expect(text, contains('页面报错（2 条）'));
    prefs.drafts.change(id, '');
    await close(tester);
  });

  testWidgets('電腦版：開著「显示性能监看」時，「标注这个画面…」截下的畫面裡沒有那個浮窗，畫面上照樣有', (tester) async {
    // 截圖照 AppShot 那一層的圖層樹另外組一份畫面，組的那一下藏起監看的浮窗（AppShotHidden），組好放回去：螢幕上一直有它。
    prefs.performanceMonitor = true;
    addTearDown(() => prefs.performanceMonitor = false);
    await open(tester);
    // 連著其他伺服器時那一組在上面，本機的甲可能在會話欄的可見範圍外：先捲過去再點。
    await tester.ensureVisible(_inSidebar('甲：修复登录').first);
    await tester.pump(const Duration(milliseconds: 300));
    await _clickOn(tester, _inSidebar('甲：修复登录'));
    await _until(tester, () => prefs.lastSession == ids['甲：修复登录'], what: '看甲');
    // 浮窗拖動的那一列的語意節點把裡面的字併進名稱：照 Semantics 元件的名稱找（同 test/performance_monitor_test.dart）。
    final handle = find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == '拖动性能监看');
    await _until(tester, () => _shown(handle), what: '性能監看的浮窗');
    await tester.pump(const Duration(milliseconds: 1500));
    final panel = tester.getRect(handle);
    final screen = await _raw(tester);
    await _shot(tester, 'r1-monitor-on');
    await _clickOn(tester, _label('更多操作'));
    await _until(tester, () => _shown(_label('标注这个画面…')), what: '頂欄「⋯」');
    await _clickOn(tester, _label('标注这个画面…'));
    final markup = find.byType(ImageMarkup);
    await _until(tester, () => _shown(markup), seconds: 10, what: '截好之後打開圖片標注');
    await tester.pump(const Duration(milliseconds: 600));
    expect(_shown(handle), isTrue, reason: '圖片標注上面照樣有監看的浮窗');
    await _shot(tester, 'r2-markup');
    final bytes = await tester.widget<ImageMarkup>(markup).load();
    _shots.createSync(recursive: true);
    File('${_shots.path}/r3-app-shot.png').writeAsBytesSync(bytes);
    final shot = await _decode(bytes);
    final logical = tester.view.physicalSize / tester.view.devicePixelRatio;
    // 浮窗那一塊：截圖跟螢幕對不上（螢幕上是浮窗，截圖是底下的畫面）；會話欄那一塊兩邊一樣。
    final onPanel = _sameShare(screen, shot, panel, logical);
    final onSidebar = _sameShare(screen, shot, const Rect.fromLTWH(12, 120, 230, 260), logical);
    debugPrint('浮窗 $panel 那一塊相同的比例 $onPanel，會話欄那一塊 $onSidebar');
    expect(onPanel, lessThan(0.5), reason: '截圖裡沒有監看的浮窗');
    expect(onSidebar, greaterThan(0.95), reason: '其他地方照畫面截');
    await _clickOn(tester, find.text('取消').last);
    await _until(tester, () => !_shown(markup), what: '取消圖片標注');
    await close(tester);
  });

  testWidgets('電腦版：標籤的說明停住 1.5 秒在游標下面浮出，跟系統的提示對照；Git 推送那一層 Tab、Shift+Tab 在項目之間移動、移出兩端收起', (tester) async {
    await open(tester);
    await tester.ensureVisible(_inSidebar('甲：修复登录').first);
    await tester.pump(const Duration(milliseconds: 300));
    await _clickOn(tester, _inSidebar('甲：修复登录'));
    await _until(tester, () => prefs.lastSession == ids['甲：修复登录'], what: '看甲');
    // 1. 標籤的說明（ui/title_tip.dart，網頁端標籤的 title）：游標停在甲的標籤上，量多久浮出、浮在哪。
    final tab = _tab('甲：修复登录');
    await _until(tester, () => _shown(tab), what: '甲的標籤');
    final at = tester.getCenter(tab.first);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(700, 520));
    await tester.pump(const Duration(milliseconds: 100));
    await mouse.moveTo(at);
    final hovered = DateTime.now();
    final tip = find.textContaining('甲：修复登录 · ');
    while (!_shown(tip) && DateTime.now().difference(hovered) < const Duration(seconds: 3)) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final appDelay = DateTime.now().difference(hovered).inMilliseconds;
    expect(_shown(tip), isTrue, reason: '停住之後浮出說明');
    expect(appDelay, inInclusiveRange(1480, 1900), reason: '停住 1.5 秒才浮出（量到 $appDelay 毫秒）');
    final message = tester.widget<Text>(tip.first).data!;
    final style = tester.widget<Text>(tip.first).style!;
    final text = tester.getRect(tip.first);
    // 畫面上的字級：電腦版整個畫面放大過（UiScale），照畫面上與排版時的高換算。
    final size = style.fontSize! * text.height / tester.getSize(tip.first).height;
    debugPrint('App 的說明「$message」：字 $text（${style.fontFamily} $size），游標 $at，停住 $appDelay 毫秒後浮出');
    expect(text.top - at.dy, inInclusiveRange(20, 27), reason: '在游標下面 20（框線與內距另算）');
    await _shot(tester, 'v1-title-tip');
    await mouse.moveTo(const Offset(700, 520));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_shown(tip), isFalse, reason: '移開收起');
    await mouse.removePointer();
    // 2. 系統的提示（網頁端 title 在 Mac 上的樣子）用的字與延遲：SSH 叫起的 App 不在前景、沒有真的滑鼠事件，系統的提示叫不
    //    出來（見 MainFlutterWindow.swift 的 tipStyle），只對照字級與延遲（使用者沒設過時是系統的預設）。
    final system = (await _debug.invokeMapMethod<String, Object?>('tipStyle'))!;
    debugPrint('系統的提示：${jsonEncode(system)}');
    expect(size, closeTo((system['fontSize']! as num).toDouble(), 0.2), reason: '字級跟系統的提示一樣');
    final delays = (system['delays'] as Map?)?.values.whereType<num>().toList() ?? const <num>[];
    final systemDelay = system['userDelay'] is num
        ? (system['userDelay']! as num) / 1000
        : (delays.isEmpty ? null : delays.first.toDouble());
    if (systemDelay != null) {
      expect(appDelay / 1000, closeTo(systemDelay, 0.35), reason: '延遲跟系統的提示差不多（系統 $systemDelay 秒）');
    }
    // 3. Git 推送那一層（網頁端 MenuLevel 的 render）：方向鍵移到第一項，Tab 往下、Shift+Tab 往上，移出兩端收起。推送那一層
    //    要列得出要推送的提交：測試後端用 PREVIEW_REMOTE=1 開（backend.mjs）；沒有遠端時這一段略過。
    final openInspector = _label(RegExp(r'^(展开|打开)右侧栏'));
    if (_shown(openInspector)) {
      await _clickOn(tester, openInspector);
      await tester.pump(const Duration(milliseconds: 400));
    }
    final gitTab = _inInspector(RegExp(r'^Git'));
    await _until(tester, () => _shown(gitTab), what: '右側欄的 Git 分頁');
    await _clickOn(tester, gitTab);
    final push = _inInspector('推送');
    await _until(tester, () => _shown(push), what: 'Git 頂欄的推送');
    String? focused() =>
        FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<GitMenuItem>()?.label;
    final first = _label(RegExp(r'^推送 \d+\+? 个提交$'));
    Future<bool> openPush() async {
      await _clickOn(tester, push.first);
      final end = DateTime.now().add(const Duration(seconds: 8));
      while (!_shown(first) && !_shown(find.textContaining('远程')) && DateTime.now().isBefore(end)) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pump(const Duration(milliseconds: 300));
      return _shown(first);
    }

    if (await openPush()) {
      await _press(tester, 'down');
      expect(focused(), startsWith('推送 '), reason: '↓ 移到第一項：${_focusInfo()}');
      await _shot(tester, 'v3-push-down');
      await _press(tester, 'tab');
      expect(focused(), '其他推送方式…', reason: 'Tab 移到下一項');
      expect(_shown(first), isTrue, reason: 'Tab 不收起推送那一層');
      await _shot(tester, 'v4-push-tab');
      await _press(tester, 'tab', ['shift']);
      expect(focused(), startsWith('推送 '), reason: 'Shift+Tab 回到上一項');
      await _press(tester, 'tab', ['shift']);
      await _until(tester, () => !_shown(first), what: 'Shift+Tab 移出第一項收起');
      expect(await openPush(), isTrue);
      await _press(tester, 'down');
      await _press(tester, 'tab');
      await _press(tester, 'tab');
      await _until(tester, () => !_shown(first), what: 'Tab 移出最後一項收起');
      await _shot(tester, 'v5-push-closed');
    } else {
      debugPrint('推送那一層沒有要推送的提交（測試後端沒有遠端，PREVIEW_REMOTE=1 才有）：Tab 那一段略過');
      await _press(tester, 'escape');
    }
    await _clickOn(tester, _label('收起右侧栏'));
    await tester.pump(const Duration(milliseconds: 400));
    await close(tester);
  });

  testWidgets('電腦版：按鈕的鍵盤焦點：Tab 照畫面的順序、Enter／空白鍵按下、只有鍵盤移到才畫外框；設定、右側欄、對話框與 Git 頂欄', (tester) async {
    await open(tester);
    await _clickOn(tester, _inSidebar('甲：修复登录'));
    await _until(tester, () => prefs.lastSession == ids['甲：修复登录'], what: '看甲');
    if (_shown(_label('收起右侧栏'))) {
      await _clickOn(tester, _label('收起右侧栏'));
      await tester.pump(const Duration(milliseconds: 400));
    }
    // 焦點在哪一顆按鈕上（往下找第一個有名稱的 Semantics）、畫面上畫著幾個焦點外框。
    String? name() {
      final context = FocusManager.instance.primaryFocus?.context;
      if (context == null) return null;
      final field = context.findAncestorWidgetOfExactType<EditableText>();
      if (field != null) return '输入框';
      String? label;
      void visit(Element element) {
        if (label != null) return;
        final widget = element.widget;
        if (widget is Semantics && (widget.properties.label?.isNotEmpty ?? false)) {
          label = widget.properties.label;
          return;
        }
        element.visitChildren(visit);
      }

      (context as Element).visitChildren(visit);
      return label ?? FocusManager.instance.primaryFocus?.debugLabel;
    }

    int rings() => tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .where((paint) => paint.foregroundPainter is FocusRingPainter)
        .length;
    Future<List<String?>> walk(int count, String shot, {bool back = false}) async {
      final seen = <String?>[];
      for (var i = 0; i < count; i++) {
        await _press(tester, 'tab', [if (back) 'shift']);
        seen.add(name());
        await _shot(tester, '$shot-${i.toString().padLeft(2, '0')}');
      }
      debugPrint('$shot：$seen');
      return seen;
    }

    // 輸入權留在上一次跑的 App 上時先切換到這台（輸入卡才能用）。
    await tester.pump(const Duration(milliseconds: 800));
    if (_shown(_label('切换到这台'))) {
      await _clickOn(tester, _label('切换到这台'));
      await _until(tester, () => _shown(_label('确认切换')), what: '確認切換');
      await _clickOn(tester, _label('确认切换'));
      await _until(tester, () => !_shown(_label('切换到这台')), what: '輸入權換到這台');
      await tester.pump(const Duration(milliseconds: 600));
    }
    // 1. 滑鼠點輸入卡，Tab 往後走：輸入卡的「+」、審批模式、模型、思考強度，再到狀態列（網頁端 Chromium 量的順序）。
    await _clickOn(tester, _label('会话输入'));
    expect(rings(), 0, reason: '滑鼠點了不畫外框');
    final composer = await walk(10, 'k1-composer');
    expect(composer.first, '更多输入方式');
    expect(composer.indexWhere((label) => label?.startsWith('审批模式') ?? false), 1);
    expect(rings(), 1, reason: '鍵盤移到才畫外框');
    // Shift+Tab 倒著走回輸入框。
    final back = await walk(10, 'k2-back', back: true);
    expect(back.last, '输入框');
    // 2. 滑鼠點狀態列中間的空白處（「项目动作」與「更多状态」之間）：按鈕失焦、外框收起；Tab 從頭（會話欄）走起（網頁端從點的
    //    地方起算）。
    await _press(tester, 'tab');
    expect(rings(), 1);
    Offset blankSpot() {
      final left = tester.getRect(_label('项目动作').first);
      final right = tester.getRect(_label(RegExp('^更多状态')).first);
      return Offset((left.right + right.left) / 2, left.center.dy);
    }

    await _click(tester, blankSpot());
    expect(rings(), 0, reason: '按下滑鼠就收起外框');
    final page = await walk(64, 'k3-page');
    final quick = page.indexOf('新会话');
    final settings = page.indexOf('设置');
    final toggle = page.indexOf('收起侧栏');
    final more = page.indexOf('更多操作');
    final field = page.indexOf('输入框');
    debugPrint('會話欄 $quick、设置 $settings、收起侧栏 $toggle、更多操作 $more、输入框 $field');
    expect(quick, greaterThanOrEqualTo(0));
    expect(settings, greaterThan(quick), reason: '會話欄走完');
    expect(toggle, greaterThan(settings), reason: '會話欄之後是收起鍵');
    expect(more, greaterThan(toggle), reason: '再來是頂欄');
    expect(field, greaterThan(more), reason: '對話之後是輸入卡');
    // 3. Enter 按下頂欄的「更多操作」，Esc 收起後焦點回到它（外框還在）。
    Future<void> tabTo(bool Function(String? name) found, String what) async {
      final passed = <String?>[];
      for (var i = 0; i < 140 && !found(name()); i++) {
        await _press(tester, 'tab');
        passed.add(name());
      }
      expect(found(name()), isTrue, reason: 'Tab 移不到$what：$passed');
    }

    await tabTo((name) => name == '更多操作', '「更多操作」');
    await _press(tester, 'return');
    // 從按鈕拉出的選單打開後焦點留在按鈕上（網頁端也是），↓ 才移進選單。
    await _until(tester, () => _shown(_label('管理会话…')), what: 'Enter 打開「更多操作」');
    expect(name(), '更多操作', reason: '打開後焦點留在按鈕上');
    await tester.pump(const Duration(milliseconds: 200));
    await _shot(tester, 'k4-more-open');
    // 確認框：↓ 移到「结束会话」、Enter 換成確認，Tab 在確認的按鈕之間移動。
    for (var i = 0; i < 20 && !(name()?.startsWith('结束会话') ?? false); i++) {
      await _press(tester, 'down');
    }
    expect(name(), startsWith('结束会话'), reason: '↓ 移到「结束会话」');
    await _press(tester, 'return');
    await tester.pump(const Duration(milliseconds: 400));
    await _shot(tester, 'k5-confirm');
    await _press(tester, 'tab');
    await _shot(tester, 'k6-confirm-tab');
    debugPrint('確認框裡 Tab 之後：${name()}');
    expect(name(), '结束进程', reason: '確認框裡 Tab 從「取消」移到「结束进程」');
    await _press(tester, 'escape');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(_label('结束进程')) && name() == '更多操作', what: 'Esc 收起選單');
    await _frames(tester, 10);
    expect(name(), '更多操作', reason: '收起後焦點回到打開它的按鈕：${_focusInfo()}');
    expect(rings(), 1);
    await _shot(tester, 'k7-more-back');
    // 4. 空白鍵：按著是按下的樣子，放開才算點。焦點移到「搜索对话」的圓鈕，空白鍵打開對話內搜尋。
    await tabTo((name) => name == '搜索对话', '「搜索对话」');
    await _shot(tester, 'k8-find-focus');
    await _press(tester, 'space');
    await _until(tester, () => _shown(find.byType(ChatSearchBar)), what: '空白鍵打開對話內搜尋');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(find.byType(ChatSearchBar)), what: 'Esc 收起對話內搜尋');
    // 5. 設定：對話框打開後 Tab 從關閉鍵起，在對話框裡輪流；分類欄走完才進右邊那一欄。
    await _clickOn(tester, _inSidebar('设置'));
    await _until(tester, () => _shown(_label('日志')), what: '打開設定');
    await tester.pump(const Duration(milliseconds: 500));
    // 打開後焦點在第一顆（關閉鍵），Tab 從搜尋起，分類欄走完才進右邊那一欄。
    expect(name(), '关闭');
    final inSettings = await walk(22, 'k9-settings');
    expect(inSettings.take(2), ['输入框', '外观']);
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 500));
    // 6. 右側欄：分頁列只有選中的那一格在 Tab 的順序裡，方向鍵換分頁、焦點跟著；Git 頂欄的获取、拉取、推送。
    await _clickOn(tester, _label(RegExp(r'^(展开|打开)右侧栏')));
    await _until(tester, () => _shown(_inInspector(RegExp('^详情'))), what: '右側欄');
    await tester.pump(const Duration(milliseconds: 400));
    // 選中的那一格（前面的測試可能停在 Git）：分頁列只有它在 Tab 的順序裡。
    // 狀態列的「改动：…」不算：分頁的名稱只有名字，後面可能接個數。
    final tabName = RegExp(r'^(详情|交付|改动|文件|Git|终端|子代理)( \d+)?$');
    bool isTab(String? name) =>
        name != null &&
        tabName.hasMatch(name) &&
        FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<Inspector>() != null;
    await tabTo(isTab, '右側欄的分頁列');
    final selected = name();
    await _shot(tester, 'k10-tabs');
    // 換到旁邊的分頁，不換到「终端」（附屬終端一出現就拿走焦點，那是終端自己的行為）：選中的是第一格時往右，不然往左。
    final step = selected?.startsWith('详情') ?? false ? 'right' : 'left';
    await _press(tester, step);
    await _frames(tester, 10);
    debugPrint('$step 之後：${name()}');
    expect(isTab(name()) && name() != selected, isTrue, reason: '方向鍵換到下一個分頁，焦點跟著：${name()}');
    expect(rings(), 1);
    await _shot(tester, 'k11-tabs-step');
    for (var i = 0; i < 8 && !(name()?.startsWith('Git') ?? false); i++) {
      await _press(tester, 'right');
      await _frames(tester, 6);
    }
    expect(name(), startsWith('Git'), reason: '→ 換到 Git 分頁');
    await tester.pump(const Duration(milliseconds: 600));
    final git = await walk(6, 'k12-git');
    expect(git, containsAllInOrder([startsWith('获取'), startsWith('拉取'), startsWith('推送')]));
    await _clickOn(tester, _label('收起右侧栏'));
    await tester.pump(const Duration(milliseconds: 400));
    // 7. 深色：輸入卡與設定再截一次。
    prefs.themeVariant = 'dark';
    await tester.pump(const Duration(milliseconds: 400));
    await _clickOn(tester, _label('会话输入'));
    await walk(3, 'k13-dark-composer');
    await _clickOn(tester, _inSidebar('设置'));
    await _until(tester, () => _shown(_label('日志')), what: '打開設定（深色）');
    await tester.pump(const Duration(milliseconds: 500));
    await walk(4, 'k14-dark-settings');
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 500));
    prefs.themeVariant = 'light';
    await tester.pump(const Duration(milliseconds: 400));
    await close(tester);
  });

  testWidgets('電腦版：補完的鍵盤焦點：目标、對話裡的檔案與連結、縮圖、提問的選項、待發送清單、右側欄換到终端、外观的主題與字體、定时任务、首頁的方案', (tester) async {
    // 準備資料（全新的測試後端；重跑時沿用已經有的）：戊送「格式示例」「配图」、設目標；己送「问我」；丙（在等你批准）排兩則
    // 待發送；兩個定時任務；裝好 claude 主題（外观的主題有兩個才看得出 radio 只停選中的）。
    Future<List<Map<String, Object?>>> sessions() async => [
      for (final item in (await _api('GET', '/sessions'))! as List) (item as Map).cast<String, Object?>(),
    ];
    final project = (await sessions()).firstWhere((s) => s['agent'] == 'claude')['projectId'];
    Future<(String, bool)> named(String name) async {
      final found = (await sessions()).where((s) => s['name'] == name && s['status'] == 'running').firstOrNull;
      if (found != null) return (found['id']! as String, false);
      final created =
          (await _api('POST', '/sessions', {'projectId': project, 'agent': 'claude', 'args': <String>[]}))! as Map;
      await _api('PATCH', '/sessions/${created['id']}', {'name': name});
      return (created['id']! as String, true);
    }

    Future<void> cli(String id, String state) async {
      for (var i = 0; i < 150; i++) {
        final s = (await sessions()).firstWhere((s) => s['id'] == id);
        if ((s['cli'] as Map?)?['state'] == state) return;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      fail('等不到 $id 變成 $state');
    }

    final (wu, wuNew) = await named('戊：格式示例');
    if (wuNew) {
      await cli(wu, 'idle');
      await _api('POST', '/sessions/$wu/queue', {'text': '格式示例'});
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      await cli(wu, 'idle');
      await _api('POST', '/sessions/$wu/queue', {'text': '配图'});
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      await cli(wu, 'idle');
      await _api('PUT', '/sessions/$wu/goal', {
        'text': '修好登录，测试全部通过',
        'conditions': [
          {'text': '登录页能输入密码'},
          {'text': '单元测试通过'},
        ],
      });
    }
    final (ji, jiNew) = await named('己：问我');
    if (jiNew) {
      await cli(ji, 'idle');
      await _api('POST', '/sessions/$ji/queue', {'text': '问我'});
      await cli(ji, 'waiting');
    }
    final bing = ids['丙：补充测试']!;
    final bingQueue = ((await sessions()).firstWhere((s) => s['id'] == bing)['queue'] as List?) ?? const [];
    if (bingQueue.length < 2) {
      await _api('POST', '/sessions/$bing/queue', {'text': '接着运行测试'});
      await _api('POST', '/sessions/$bing/queue', {'text': '然后整理提交说明'});
    }
    final autos = ((await _api('GET', '/automations'))! as Map)['automations'] as List;
    if (autos.isEmpty) {
      await _api('POST', '/automations', {
        'name': '每日巡检',
        'projectId': project,
        'agent': 'claude',
        'prompt': '检查依赖更新',
        'schedule': {'kind': 'daily', 'time': '09:00'},
        'timeZone': 'Asia/Shanghai',
      });
      await _api('POST', '/automations', {
        'name': '每周总结',
        'projectId': project,
        'agent': 'claude',
        'prompt': '总结本周的改动',
        'schedule': {
          'kind': 'weekly',
          'days': [1, 3, 5],
          'time': '18:00',
        },
        'timeZone': 'Asia/Shanghai',
      });
    }
    await _api('POST', '/themes/claude/install');
    // 前面幾項打開設定時已經讀過主題清單：裝了之後重讀一次（外观才列得出 Claude）。
    for (final space in workspace.spaces) {
      await themeStoreOf(space.api).refresh();
    }

    await open(tester);
    await _clickOn(tester, _inSidebar('戊：格式示例'));
    await _until(tester, () => prefs.lastSession == wu, what: '看戊');
    if (_shown(_label('收起右侧栏'))) {
      await _clickOn(tester, _label('收起右侧栏'));
      await tester.pump(const Duration(milliseconds: 400));
    }
    // 輸入權在別的 App（上一次跑的）上時先切換到這台（輸入卡才出來）。
    Future<void> take() async {
      await tester.pump(const Duration(milliseconds: 800));
      if (!_shown(_label('切换到这台'))) return;
      await _clickOn(tester, _label('切换到这台'));
      await _until(tester, () => _shown(_label('确认切换')), what: '確認切換');
      await _clickOn(tester, _label('确认切换'));
      await _until(tester, () => !_shown(_label('切换到这台')), what: '輸入權換到這台');
      await tester.pump(const Duration(milliseconds: 600));
    }

    await take();
    // 焦點的名稱：往下找第一個有名稱的 Semantics；Markdown 裡的檔案與連結沒有自己的語意節點，照焦點的標籤（「markdown 第 N
    // 个链接」）。
    String? name() {
      final context = FocusManager.instance.primaryFocus?.context;
      if (context == null) return null;
      if (context.findAncestorWidgetOfExactType<EditableText>() != null) return '输入框';
      final debug = FocusManager.instance.primaryFocus?.debugLabel;
      if (debug != null && debug.startsWith('markdown')) return debug;
      String? label;
      void visit(Element element) {
        if (label != null) return;
        final widget = element.widget;
        if (widget is Semantics && (widget.properties.label?.isNotEmpty ?? false)) {
          label = widget.properties.label;
          return;
        }
        element.visitChildren(visit);
      }

      (context as Element).visitChildren(visit);
      return label ?? debug;
    }

    int rings() => tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .where((paint) => paint.foregroundPainter is FocusRingPainter)
        .length;
    Future<void> tabTo(bool Function(String? name) found, String what, {int limit = 160}) async {
      final passed = <String?>[];
      for (var i = 0; i < limit && !found(name()); i++) {
        await _press(tester, 'tab');
        passed.add(name());
      }
      debugPrint('Tab 到$what：$passed');
      expect(found(name()), isTrue, reason: 'Tab 移不到$what：$passed');
    }

    // 1. 目标那一行：從輸入卡往回（Shift+Tab）走到對話最上面的目标；Enter 點開，焦點留在那一行，Tab 進面板的完成條件。
    await _clickOn(tester, _label('会话输入'));
    final up = <String?>[];
    for (var i = 0; i < 60 && !(name()?.startsWith('目标') ?? false); i++) {
      await _press(tester, 'tab', ['shift']);
      up.add(name());
    }
    debugPrint('k35 輸入卡往回：$up');
    expect(name(), startsWith('目标'), reason: 'Shift+Tab 走到目标那一行：$up');
    expect(rings(), 1);
    await _shot(tester, 'k35-01-goal');
    await _press(tester, 'return');
    await _until(tester, () => _shown(find.text('登录页能输入密码')), what: 'Enter 點開目标');
    await tester.pump(const Duration(milliseconds: 300));
    expect(name(), startsWith('目标'), reason: '點開後焦點留在那一行');
    await _press(tester, 'tab');
    expect(name(), '登录页能输入密码', reason: 'Tab 進面板');
    await _shot(tester, 'k35-02-goal-check');
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 300));
    // 2. 往下走過對話：檔案小膠囊、連結、縮圖都停（網頁端的順序：工作過程、檔案、交付卡、收尾列…、連結、表格裡的檔案、縮圖）。
    await _clickOn(tester, _label('会话输入'));
    for (var i = 0; i < 60 && !(name()?.startsWith('目标') ?? false); i++) {
      await _press(tester, 'tab', ['shift']);
    }
    final chat = <String?>[];
    for (var i = 0; i < 45 && name() != '输入框'; i++) {
      await _press(tester, 'tab');
      chat.add(name());
      final now = name() ?? '';
      if (now == 'markdown 第 1 个链接' && !File('${_shots.path}/k35-03-file.png').existsSync()) {
        await _shot(tester, 'k35-03-file');
      }
      if (now == 'markdown 第 2 个链接' && chat.where((n) => n == now).length == 1) {
        await _shot(tester, 'k35-04-link');
      }
      if (now.startsWith('查看图片') && !File('${_shots.path}/k35-05-thumb.png').existsSync()) {
        await _shot(tester, 'k35-05-thumb');
      }
    }
    debugPrint('k35 對話：$chat');
    expect(chat.first, '搜索对话', reason: '目标那一行之後是搜尋圓鈕，再進對話（網頁端的 DOM 順序）');
    expect(
      chat.indexWhere((n) => n?.startsWith('第 1 轮') ?? false),
      greaterThan(chat.lastIndexWhere((n) => n?.startsWith('查看图片') ?? false)),
      reason: '跳轉點排在整段對話後面',
    );
    expect(chat.where((n) => n?.startsWith('markdown') ?? false).length, greaterThanOrEqualTo(5), reason: '$chat');
    expect(chat.where((n) => n?.startsWith('查看图片') ?? false).length, 2, reason: '$chat');
    // 3. 提問表單：己在问我，每一個選項都停，Enter 選。
    await _clickOn(tester, _inSidebar('己：问我'));
    await _until(tester, () => prefs.lastSession == ji, what: '看己');
    await tester.pump(const Duration(milliseconds: 800));
    await take();
    await tabTo((n) => n?.startsWith('SQLite') ?? false, '提問的第一個選項');
    final options = <String?>[name()];
    for (var i = 0; i < 6; i++) {
      await _press(tester, 'tab');
      options.add(name());
    }
    debugPrint('k35 提問：$options');
    expect(options.take(3), [startsWith('SQLite'), startsWith('Postgres'), startsWith('其他')]);
    await _press(tester, 'tab', ['shift']);
    await _press(tester, 'return');
    await _shot(tester, 'k35-06-ask');
    // 4. 待發送清單：丙在等你批准、排了兩則，每一則的編輯、刪除都停。
    await _clickOn(tester, _inSidebar('丙：补充测试'));
    await _until(tester, () => prefs.lastSession == bing, what: '看丙');
    await tester.pump(const Duration(milliseconds: 800));
    await take();
    await _clickOn(tester, _label('会话输入'));
    final queue = <String?>[];
    for (var i = 0; i < 6; i++) {
      await _press(tester, 'tab', ['shift']);
      queue.add(name());
    }
    debugPrint('k35 待發送（往回）：$queue');
    expect(queue.take(4), ['删除', '编辑', '删除', '编辑']);
    for (var i = 0; i < 3; i++) {
      await _press(tester, 'tab');
    }
    await _shot(tester, 'k35-07-queue');
    // 5. 右側欄：方向鍵換到「终端」分頁，焦點留在分頁上（網頁端也是）；有附屬終端時也一樣。
    await _clickOn(tester, _inSidebar('戊：格式示例'));
    await _until(tester, () => prefs.lastSession == wu, what: '回到戊');
    await take();
    await _clickOn(tester, _label(RegExp(r'^(展开|打开)右侧栏')));
    await _until(tester, () => _shown(_inInspector(RegExp('^详情'))), what: '右側欄');
    await tester.pump(const Duration(milliseconds: 400));
    final tabName = RegExp(r'^(详情|交付|改动|文件|Git|终端|子代理)( \d+)?$');
    bool isTab(String? n) =>
        n != null &&
        tabName.hasMatch(n) &&
        FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<Inspector>() != null;
    Future<void> toTerminal(String shot) async {
      await _clickOn(tester, _label('会话输入'));
      await tabTo(isTab, '右側欄的分頁列');
      for (var i = 0; i < 8 && !(name()?.startsWith('终端') ?? false); i++) {
        await _press(tester, 'right');
        await _frames(tester, 6);
      }
      expect(name(), startsWith('终端'));
      await tester.pump(const Duration(milliseconds: 1500));
      await _frames(tester, 10);
      debugPrint('k35 换到终端 1.5 秒后：${name()} ${_focusInfo()}');
      await _shot(tester, shot);
      expect(name(), startsWith('终端'), reason: '換到「终端」分頁後焦點留在分頁上：${_focusInfo()}');
    }

    await toTerminal('k35-08-terminal-empty');
    final shells = (await _api('GET', '/sessions/$wu/shells'))! as List;
    if (shells.isEmpty) await _api('POST', '/sessions/$wu/shells', <String, Object?>{});
    await tester.pump(const Duration(milliseconds: 1500));
    // 換到別的分頁再回來：附屬終端出現時。
    await _press(tester, 'left');
    await _frames(tester, 10);
    await toTerminal('k35-09-terminal-shell');
    await _clickOn(tester, _label('收起右侧栏'));
    await tester.pump(const Duration(milliseconds: 400));
    // 6. 外观：主題是一組 radio，只停選中的「默认」，下一站是「主题商店」；方向鍵換到 Claude、焦點跟著，再換回來。
    await _clickOn(tester, _inSidebar('设置'));
    await _until(tester, () => _shown(_label('日志')), what: '打開設定');
    await _until(tester, () => _shown(_label('Claude')), what: '外观列出裝好的 Claude');
    await tester.pump(const Duration(milliseconds: 600));
    await tabTo((n) => n == '默认', '主題「默认」');
    await _shot(tester, 'k35-10-theme');
    await _press(tester, 'tab');
    expect(name(), '主题商店', reason: '沒選中的主題不停');
    await _press(tester, 'tab', ['shift']);
    await _press(tester, 'right');
    await _frames(tester, 10);
    expect(name(), 'Claude', reason: '方向鍵換主題、焦點跟著');
    await _shot(tester, 'k35-11-theme-claude');
    await _press(tester, 'left');
    await _frames(tester, 10);
    expect(name(), '默认');
    // 字體：打開「字体」那一頁，焦點在關閉鍵，下一站是選中的字體；方向鍵換字體、焦點跟著，再換回來。
    // 「字体」那一列的名稱寫在外層（往下找不到），照位置找：「放大界面」的下一站。
    await tabTo((n) => n == '放大界面', '「放大界面」');
    await _press(tester, 'tab');
    await _press(tester, 'return');
    await tester.pump(const Duration(milliseconds: 600));
    await _press(tester, 'tab');
    final font = name();
    debugPrint('k35 字體：$font');
    await _shot(tester, 'k35-12-font');
    await _press(tester, 'down');
    await _frames(tester, 10);
    final next = name();
    debugPrint('k35 字體換到：$next');
    expect(next, isNot(font), reason: '方向鍵換字體、焦點跟著');
    await _shot(tester, 'k35-13-font-next');
    await _press(tester, 'up');
    await _frames(tester, 10);
    expect(name(), font);
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 500));
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 600));
    // 7. 定时任务：「任务」那一段裡每個任務的列、立即运行、開關都停（網頁端的順序）。
    await _clickOn(tester, _inSidebar('定时任务'));
    await tester.pump(const Duration(milliseconds: 900));
    await _clickOn(tester, _label(RegExp(r'^任务')));
    await tester.pump(const Duration(milliseconds: 600));
    final tasks = <String?>[];
    for (var i = 0; i < 9; i++) {
      await _press(tester, 'tab');
      tasks.add(name());
    }
    debugPrint('k35 定时任务：$tasks');
    await tabTo((n) => n?.startsWith('每日巡检') ?? false, '第一個定時任務');
    await _shot(tester, 'k35-14-automation');
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 500));
    // 8. 首頁：「＋ 方案」加上方案 B，方案標籤與移除鍵都停。
    await _clickOn(tester, _inSidebar('新会话'));
    await _until(tester, () => _shown(_label(RegExp('^CLI：'))), seconds: 10, what: '新会话頁');
    await tester.pump(const Duration(milliseconds: 600));
    await tabTo((n) => n == '添加方案', '「＋ 方案」');
    await _press(tester, 'return');
    await tester.pump(const Duration(milliseconds: 600));
    await tabTo((n) => n?.startsWith('方案 A') ?? false, '方案 A 的標籤');
    final plans = <String?>[name()];
    for (var i = 0; i < 4; i++) {
      await _press(tester, 'tab');
      plans.add(name());
    }
    debugPrint('k35 方案：$plans');
    await tabTo((n) => n?.startsWith('方案 B') ?? false, '方案 B 的標籤');
    await _shot(tester, 'k35-15-plan');
    // 9. 深色：對話裡的檔案小膠囊與提問的選項再截一次。
    prefs.themeVariant = 'dark';
    await tester.pump(const Duration(milliseconds: 400));
    await _clickOn(tester, _inSidebar('戊：格式示例'));
    await _until(tester, () => prefs.lastSession == wu, what: '看戊（深色）');
    await tester.pump(const Duration(milliseconds: 600));
    await tabTo((n) => n == 'markdown 第 1 个链接', '檔案小膠囊（深色）');
    await _shot(tester, 'k35-16-dark-file');
    await _clickOn(tester, _inSidebar('己：问我'));
    await _until(tester, () => prefs.lastSession == ji, what: '看己（深色）');
    await tester.pump(const Duration(milliseconds: 600));
    await tabTo((n) => n?.startsWith('Postgres') ?? false, '提問的選項（深色）');
    await _shot(tester, 'k35-17-dark-ask');
    prefs.themeVariant = 'light';
    await tester.pump(const Duration(milliseconds: 400));
    await close(tester);
  });

  testWidgets('M6 的頁（電腦版）：用量统计、定时任务、本机、设置', (tester) async {
    await open(tester);
    for (final (label, name) in [('用量统计', 'e2-usage'), ('定时任务', 'e3-automations'), ('设置', 'e5-settings')]) {
      await _clickOn(tester, _inSidebar(label));
      await tester.pump(const Duration(milliseconds: 900));
      await _shot(tester, name);
      await _press(tester, 'escape');
      await tester.pump(const Duration(milliseconds: 500));
    }
    // 本机：從搜尋面板打開（會話欄底下的「本机」只在占用高時出現）。
    await _press(tester, 'k', ['cmd']);
    await _until(tester, () => _shown(find.byType(Palette)), what: '⌘K 打開搜尋面板');
    await _clickOn(tester, find.descendant(of: find.byType(Palette), matching: _label('本机')));
    await tester.pump(const Duration(milliseconds: 900));
    await _shot(tester, 'e4-machine');
    await _press(tester, 'escape');
    await tester.pump(const Duration(milliseconds: 500));
    // 深色。
    prefs.themeVariant = 'dark';
    await tester.pump(const Duration(milliseconds: 600));
    await _shot(tester, 'e6-dark');
    prefs.themeVariant = 'light';
    await tester.pump(const Duration(milliseconds: 300));
    await close(tester);
  });

  testWidgets('視窗縮到最小（720×520）：寬度不到 768 換成手機版的排法', (tester) async {
    await open(tester);
    await _debug.invokeMethod<void>('resize', {'width': 720, 'height': 520});
    await tester.pump(const Duration(milliseconds: 800));
    expect(tester.view.physicalSize / tester.view.devicePixelRatio, const Size(720, 520));
    expect(find.byType(SessionTabs), findsNothing, reason: '手機版沒有標籤列');
    await _shot(tester, 'g1-min');
    await _debug.invokeMethod<void>('resize', {'width': 1280, 'height': 860});
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.byType(SessionTabs), findsOneWidget, reason: '拉寬回到電腦版');
    await close(tester);
  });

  testWidgets('程式碼編輯器（右側欄文件的「编辑」）：鍵盤與滑鼠', (tester) async {
    await open(tester);
    await _clickOn(tester, _inSidebar('甲：修复登录'));
    await _until(tester, () => prefs.lastSession == ids['甲：修复登录'], what: '看甲');
    if (_shown(_label(RegExp(r'^(展开|打开)右侧栏')))) {
      await _clickOn(tester, _label(RegExp(r'^(展开|打开)右侧栏')));
      await tester.pump(const Duration(milliseconds: 400));
    }
    await _until(tester, () => _shown(_inInspector('文件')), what: '右側欄');
    await _clickOn(tester, _inInspector('文件'));
    // 檔案樹：先展開 src。
    await _until(tester, () => _shown(_inInspector('src')), what: '文件分頁列出 src');
    await _clickOn(tester, _inInspector('src'));
    await _until(tester, () => _shown(_inInspector('login.ts')), what: '展開 src 列出 login.ts');
    await _clickOn(tester, _inInspector('login.ts'));
    await _until(tester, () => _shown(_inInspector('编辑')), what: '打開 login.ts');
    await _clickOn(tester, _inInspector('编辑'));
    await _until(tester, () => _shown(find.byType(CodeEditor)), what: '打開程式碼編輯器');
    await tester.pump(const Duration(milliseconds: 500));
    final controller = tester.widget<CodeEditor>(find.byType(CodeEditor)).controller;
    final original = controller.text;
    expect(original, contains('export function login'));
    // 點進去、⌘A 全選、→ 到最後、打字。
    final box = tester.getRect(find.byType(CodeEditor));
    await _click(tester, box.topLeft + const Offset(160, 14));
    await _press(tester, 'a', ['cmd']);
    expect(controller.selection.start, 0);
    expect(controller.selection.end, original.length);
    await _press(tester, 'right');
    expect(controller.selection.isCollapsed, isTrue);
    expect(controller.selection.baseOffset, original.length);
    await _type(tester, '// mac');
    expect(controller.text, '$original// mac');
    await _shot(tester, 'f1-typed');
    // ⌘Z 復原、⇧⌘Z 重做。
    await _press(tester, 'z', ['cmd']);
    expect(controller.text, original, reason: '⌘Z 復原');
    await _press(tester, 'z', ['cmd', 'shift']);
    expect(controller.text, '$original// mac', reason: '⇧⌘Z 重做');
    await _press(tester, 'z', ['cmd']);
    // Tab 縮排（游標在第一行行首）。
    await _press(tester, 'up', ['cmd']);
    expect(controller.selection.baseOffset, 0, reason: '⌘↑ 到開頭');
    await _press(tester, 'tab');
    expect(controller.text.startsWith(RegExp(r'[ \t]')), isTrue, reason: 'Tab 縮排');
    await _press(tester, 'z', ['cmd']);
    expect(controller.text, original);
    // ⇧→ 選字。
    await _press(tester, 'right', ['shift']);
    await _press(tester, 'right', ['shift']);
    expect(controller.selection.end - controller.selection.start, 2, reason: '⇧→ 選兩個字');
    // 滑鼠：拖選、連點兩下選一個詞。
    final start = box.topLeft + const Offset(120, 14);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: start);
    await mouse.down(start);
    await tester.pump(const Duration(milliseconds: 30));
    for (var step = 1; step <= 8; step++) {
      await mouse.moveTo(start + Offset(30.0 * step, 22.0 * step / 8));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await mouse.up();
    await mouse.removePointer();
    await _frames(tester);
    expect(controller.selection.isCollapsed, isFalse, reason: '拖選');
    await _shot(tester, 'f2-drag');
    await _click(tester, box.topLeft + const Offset(200, 14), times: 2);
    expect(controller.selection.isCollapsed, isFalse, reason: '連點兩下選一個詞');
    final word = controller.text.substring(controller.selection.start, controller.selection.end);
    debugPrint('連點兩下選到：$word');
    expect(word, matches(RegExp(r'^\w+$')));
    // ⌘F 是編輯器自己的搜尋，對話的搜尋不打開。
    await _press(tester, 'f', ['cmd']);
    await _until(tester, () => _shown(find.byType(CodeSearchPanel)), what: '⌘F 打開編輯器的搜尋');
    expect(_shown(find.byType(ChatSearchBar)), isFalse, reason: '對話的搜尋不打開');
    await _type(tester, 'name');
    await _press(tester, 'return');
    expect(controller.text.substring(controller.selection.start, controller.selection.end), 'name');
    await _shot(tester, 'f3-find');
    await _press(tester, 'escape');
    await _until(tester, () => !_shown(find.byType(CodeSearchPanel)), what: 'Esc 收起編輯器的搜尋');
    expect(controller.text, original, reason: '沒有改動');
    await close(tester);
  });
}
