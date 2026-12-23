// 在 macOS 實機 App 驗收「把檔案拖進會話」（對應網頁端 SessionView.tsx 的 onDragEnter…onDrop）：
// 從 Finder 拖兩個檔案到會話畫面上，浮出「松开即可加到输入框」；移到上方的取消區寫「松开即取消」、在那裡鬆手不加入；在會話欄
// 上不收；回到會話畫面鬆手，兩個檔案上傳成引用、畫成小膠囊。
// SSH 叫不出真的滑鼠拖放：拖放經 macos/Runner/MainFlutterWindow.swift 的 DebugHooks（`drop`）照 AppKit 拖放的順序直接問蓋在
// Flutter 畫面上的那一層（AppDelegate.swift 的 DropView：draggingEntered、draggingUpdated、performDragOperation…），檔案放在
// 只給這次用的剪貼簿（不動使用者的剪貼簿）。AppKit 把拖動交給那一層的這一段要用實體滑鼠測試。
// 步驟跟 composer_paste_macos_test.dart 一樣：這台另開測試後端、`tunnel.sh` 接到 Mac，app/ 與 scripts/tap-code.sh 傳過去、
// bundle ID 換掉，Mac 上：
//   flutter test integration_test/composer_drop_macos_test.dart -d macos \
//     --dart-define=TAP_BACKEND=http://127.0.0.1:<Mac 的埠> --dart-define=TAP_TOKEN=$(cat <憑據檔>)
// 截圖在 Mac 的 $TMPDIR/tap-shots/（drop-*）。會在測試後端開一個會話「己：拖入文件」（重跑時沿用）。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/main.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/composer_pills.dart' show ComposerPill;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/sign_in.dart';
import 'package:tap_code/state/workspace.dart';

const _backend = String.fromEnvironment('TAP_BACKEND', defaultValue: 'http://127.0.0.1:19645');
const _token = String.fromEnvironment('TAP_TOKEN');
const _debug = MethodChannel('tap-code/debug');
const _name = '己：拖入文件';

Future<Object?> _api(String method, String path, [Object? body]) async {
  final request = http.Request(method, Uri.parse('$_backend/api/v1$path'))
    ..headers['Authorization'] = 'Bearer $_token'
    ..headers['Content-Type'] = 'application/json';
  if (body != null) request.body = jsonEncode(body);
  final response = await http.Response.fromStream(await request.send());
  if (response.statusCode >= 400) throw StateError('$method $path：${response.statusCode} ${response.body}');
  return response.body.isEmpty ? null : jsonDecode(response.body);
}

Future<void> _frames(WidgetTester tester, [int count = 6]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 30));
  }
}

final _shotKey = GlobalKey();
final _shots = Directory('${Directory.systemTemp.path}/tap-shots');
var _failures = 0;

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

Future<void> _until(WidgetTester tester, bool Function() ready, {int seconds = 10, required String what}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ready()) {
    if (DateTime.now().isAfter(end)) {
      await _shot(tester, 'drop-fail-${_failures++}');
      fail('等不到：$what');
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 滑鼠點一下（Flutter 的測試手勢）。
Future<void> _click(WidgetTester tester, Offset at) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer(location: at);
  await mouse.down(at);
  await tester.pump(const Duration(milliseconds: 20));
  await mouse.up();
  await mouse.removePointer();
  await _frames(tester);
}

/// 一張 120×80 的截圖（PNG）。
Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)
    ..drawRect(const Rect.fromLTWH(0, 0, 120, 80), Paint()..color = const Color(0xff5b5bd6));
  canvas.drawRect(const Rect.fromLTWH(30, 20, 60, 40), Paint()..color = const Color(0xfff2c94c));
  final image = await recorder.endRecording().toImage(120, 80);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  late Servers servers;
  late Workspace workspace;
  late Prefs prefs;
  late String id;

  setUpAll(() async {
    expect(_token, isNotEmpty, reason: '要給 --dart-define=TAP_TOKEN');
    if (_shots.existsSync()) {
      for (final file in _shots.listSync()) {
        if (file.path.contains('/drop-')) file.deleteSync();
      }
    }
    var sessions = [
      for (final item in (await _api('GET', '/sessions'))! as List) (item as Map).cast<String, Object?>(),
    ];
    final found = sessions.where((s) => s['name'] == _name && s['status'] == 'running').firstOrNull;
    if (found != null) {
      id = found['id']! as String;
    } else {
      final project = sessions.firstWhere((s) => s['agent'] == 'claude')['projectId'];
      final created =
          (await _api('POST', '/sessions', {'projectId': project, 'agent': 'claude', 'args': <String>[]}))! as Map;
      id = created['id']! as String;
      await _api('PATCH', '/sessions/$id', {'name': _name});
    }
    for (var i = 0; i < 100; i++) {
      sessions = [for (final item in (await _api('GET', '/sessions'))! as List) (item as Map).cast<String, Object?>()];
      if ((sessions.firstWhere((s) => s['id'] == id)['cli'] as Map?)?['state'] == 'idle') break;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    final server = await signIn(_backend, _token, register: false, phone: false);
    servers = Servers(MemoryStore([server]));
    await servers.load();
    workspace = Workspace(servers);
    prefs = Prefs.memory({'themeVariant': 'light', 'lastSession': id});
  });

  tearDownAll(() => workspace.dispose());

  Composer composer(WidgetTester tester) => tester.widget<Composer>(find.byType(Composer).first);
  String draft(WidgetTester tester) => composer(tester).controller.text;

  /// 照拖放的順序問原生那一層（見 MainFlutterWindow.swift 的 DebugHooks `drop`）：傳回每一步的回答。
  Future<List<String>> drag(
    WidgetTester tester,
    List<String> paths,
    List<Offset> points, {
    bool enter = true,
    String end = 'drop',
  }) async {
    final answers = await _debug.invokeListMethod<String>('drop', {
      'paths': paths,
      'points': [
        for (final point in points) [point.dx, point.dy],
      ],
      'enter': enter,
      'end': end,
    });
    await _frames(tester);
    return answers ?? const [];
  }

  testWidgets('從 Finder 拖兩個檔案進會話：浮出提示；取消區、會話欄不收；在會話畫面上鬆手就上傳成引用', (tester) async {
    await _debug.invokeMethod<void>('resize', {'width': 1280, 'height': 860});
    await tester.pumpWidget(
      RepaintBoundary(
        key: _shotKey,
        child: TapApp(servers: servers, workspace: workspace, prefs: prefs),
      ),
    );
    // 輸入權留在上一次跑的 App 上時先切換到這台（跟 macos_desktop_test.dart 一樣）。
    final switchHere = find.bySemanticsLabel('切换到这台');
    await _until(
      tester,
      () =>
          (find.byType(Composer).evaluate().isNotEmpty && composer(tester).canInput) ||
          switchHere.evaluate().isNotEmpty,
      seconds: 20,
      what: '輸入卡能輸入或「切换到这台」',
    );
    if (switchHere.evaluate().isNotEmpty) {
      await _click(tester, tester.getCenter(switchHere.first));
      final confirm = find.bySemanticsLabel('确认切换');
      await _until(tester, () => confirm.evaluate().isNotEmpty, what: '確認切換');
      await _click(tester, tester.getCenter(confirm.first));
    }
    await _until(
      tester,
      () => find.byType(Composer).evaluate().isNotEmpty && composer(tester).canInput,
      seconds: 20,
      what: '輸入卡能輸入',
    );
    composer(tester).controller.clear();
    await _frames(tester, 20);
    final folder = Directory.systemTemp.createTempSync('tap-drop-');
    final shot = File('${folder.path}/drop-shot.png')..writeAsBytesSync(await _png());
    final notes = File('${folder.path}/drop-notes.log')..writeAsStringSync('拖放文件的验收日志\n');
    final paths = [shot.path, notes.path];
    // 會話畫面在會話欄右邊（電腦版）：整個視窗的邏輯座標跟原生那邊一樣。
    final area = tester.getRect(find.byType(SessionScreen).first);
    final middle = area.center;
    final sidebar = Offset(area.left / 2, area.center.dy);
    debugPrint('會話畫面：$area');

    // 經過會話畫面：收（游標帶「+」），浮出提示。
    expect(await drag(tester, paths, [middle], end: 'hold'), ['copy']);
    await _until(tester, () => find.text('松开即可加到输入框').evaluate().isNotEmpty, what: '浮出提示');
    expect(find.text('移到这里取消'), findsOneWidget);
    // 取消區在標籤列（46）下面（網頁端的會話區在標籤列下面），離 8、高 76。
    final cancelBox = tester.getRect(find.ancestor(of: find.text('移到这里取消'), matching: find.byType(Container)).first);
    debugPrint('取消區：$cancelBox');
    expect(cancelBox.top, closeTo(area.top + 46 + 8, 0.5));
    expect(cancelBox.height, closeTo(76, 0.5));
    final cancel = cancelBox.center;
    await tester.pump(const Duration(milliseconds: 200));
    await _shot(tester, 'drop-hint');
    // 移到取消區：不收，寫「松开即取消」；在那裡鬆手不加入。
    expect(await drag(tester, paths, [cancel], enter: false, end: 'hold'), ['none']);
    await _until(tester, () => find.text('松开即取消').evaluate().isNotEmpty, what: '取消區');
    await tester.pump(const Duration(milliseconds: 200));
    await _shot(tester, 'drop-cancel');
    expect(await drag(tester, paths, [cancel], enter: false), ['none', 'refused']);
    await _until(tester, () => find.text('松开即取消').evaluate().isEmpty, what: '提示收起');
    // 會話欄上：不收、不浮出提示。
    if (area.left > 40) {
      expect(await drag(tester, paths, [sidebar]), ['none', 'refused']);
      expect(find.text('松开即可加到输入框'), findsNothing);
    }
    // 離開視窗：提示收起。
    expect(await drag(tester, paths, [middle], end: 'exit'), ['copy']);
    await _until(tester, () => find.text('松开即可加到输入框').evaluate().isEmpty, what: '離開後收起');
    await tester.pump(const Duration(seconds: 1));
    expect(draft(tester), isEmpty, reason: '取消、離開都不上傳');

    // 在會話畫面上鬆手：兩個檔案一個一個上傳，引用接在草稿後面。
    expect(await drag(tester, paths, [middle, middle.translate(20, 10)]), ['copy', 'copy', 'dropped']);
    await _until(
      tester,
      () => draft(tester).contains('drop-shot-') && draft(tester).contains('drop-notes-'),
      seconds: 15,
      what: '兩個檔案上傳成引用',
    );
    expect(
      draft(tester),
      matches(RegExp(r'^@\.tap-code/uploads/drop-shot-[0-9a-f]+\.png @\.tap-code/uploads/drop-notes-')),
    );
    expect(find.text('松开即可加到输入框'), findsNothing);
    await _until(tester, () => find.byType(ComposerPill).evaluate().length == 2, what: '畫成小膠囊');
    await tester.pump(const Duration(milliseconds: 400));
    await _shot(tester, 'drop-done');
    folder.deleteSync(recursive: true);
    composer(tester).controller.clear();
    await _frames(tester);
  });
}
