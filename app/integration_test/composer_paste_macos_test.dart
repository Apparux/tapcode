// 在 macOS 實機 App 驗收輸入卡貼上行為：
// - ↑、↓ 取回送過的訊息（網頁端 Composer.tsx 的 keyDown）：送出兩則之後，游標在最前面按 ↑ 換成上一則，↓ 回到草稿。
// - ⌘V 貼上截圖與 Finder 拷貝的檔案（網頁端 Composer.tsx 的 onPaste）：上傳之後引用接在草稿後面，畫成小膠囊；只有文字時照常
//   貼文字。選單列的「编辑 → 粘贴」也一樣（macos/Runner/AppDelegate.swift 的 PasteFiles 替引擎的文字輸入先看一次）。
// 按鍵與選單經 macos/Runner/MainFlutterWindow.swift 的 DebugHooks 由 AppKit 送（跟實際按鍵、點選單走同一條路）；剪貼簿經 pasteboard
// 套件寫進 NSPasteboard（跟從別的 App 拷貝一樣，App 只照系統的剪貼簿讀）。
// 步驟（跟 macos_desktop_test.dart 一樣）：這台另開測試後端（backend.mjs，PREVIEW_DIR、PREVIEW_PORT 換掉）、`tunnel.sh` 接到 Mac，
// app/ 與 scripts/tap-code.sh 傳過去並換測試用 bundle ID，Mac 上：
//   flutter test integration_test/composer_paste_macos_test.dart -d macos \
//     --dart-define=TAP_BACKEND=http://127.0.0.1:<Mac 的埠> --dart-define=TAP_TOKEN=$(cat <憑據檔>)
// 截圖在 Mac 的 $TMPDIR/tap-shots/（paste-*）。會在測試後端開一個會話「戊：粘贴与历史」（重跑時沿用）。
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
import 'package:pasteboard/pasteboard.dart';
import 'package:tap_code/main.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/composer_pills.dart' show ComposerPill;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/sign_in.dart';
import 'package:tap_code/state/workspace.dart';

const _backend = String.fromEnvironment('TAP_BACKEND', defaultValue: 'http://127.0.0.1:18695');
const _token = String.fromEnvironment('TAP_TOKEN');
const _debug = MethodChannel('tap-code/debug');
const _name = '戊：粘贴与历史';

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
  'v': (9, 'v'),
  'up': (126, '\u{F700}'),
  'down': (125, '\u{F701}'),
  'return': (36, '\r'),
};

/// 打得出的字的鍵碼（美式鍵盤）。
const _letters = <String, int>{
  'a': 0, 's': 1, 'd': 2, 'f': 3, 'h': 4, 'g': 5, 'z': 6, 'x': 7, 'c': 8, 'v': 9, 'b': 11, 'q': 12, 'w': 13, //
  'e': 14, 'r': 15, 'y': 16, 't': 17, 'o': 31, 'u': 32, 'i': 34, 'p': 35, 'l': 37, 'j': 38, 'k': 40, 'n': 45, //
  'm': 46, ' ': 49,
};

Future<void> _frames(WidgetTester tester, [int count = 6]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 30));
  }
}

Future<void> _press(WidgetTester tester, String key, [List<String> mods = const []]) async {
  final (code, chars) = _keys[key]!;
  await _debug.invokeMethod<String>('key', {'code': code, 'chars': chars, 'plain': chars, 'mods': mods});
  await _frames(tester);
}

Future<void> _type(WidgetTester tester, String text) async {
  for (final char in text.split('')) {
    await _debug.invokeMethod<void>('key', {
      'code': _letters[char] ?? (throw ArgumentError('不會打「$char」')),
      'chars': char,
      'plain': char,
      'mods': const <String>[],
    });
    await tester.pump(const Duration(milliseconds: 16));
  }
  await _frames(tester);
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
      await _shot(tester, 'paste-fail-${_failures++}');
      fail('等不到：$what');
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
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
        if (file.path.contains('/paste-')) file.deleteSync();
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

  /// 打開 App、等輸入卡能輸入，點一下輸入框。
  Future<void> open(WidgetTester tester) async {
    await _debug.invokeMethod<void>('resize', {'width': 1280, 'height': 860});
    await tester.pumpWidget(
      RepaintBoundary(
        key: _shotKey,
        child: TapApp(servers: servers, workspace: workspace, prefs: prefs),
      ),
    );
    await _until(
      tester,
      () => find.byType(Composer).evaluate().isNotEmpty && composer(tester).canInput,
      seconds: 20,
      what: '輸入卡能輸入',
    );
    final field = find.descendant(of: find.byType(Composer).first, matching: find.byType(EditableText));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(field));
    await mouse.down(tester.getCenter(field));
    await tester.pump(const Duration(milliseconds: 20));
    await mouse.up();
    await mouse.removePointer();
    await _frames(tester);
  }

  testWidgets('↑、↓：送出兩則之後，游標在最前面按 ↑ 換成上一則，↓ 回到草稿', (tester) async {
    await open(tester);
    for (final text in ['first note', 'second note']) {
      await _type(tester, text);
      expect(draft(tester), text);
      await _press(tester, 'return');
      await _until(tester, () => draft(tester).isEmpty, what: '送出「$text」');
      // 等假的 Claude Code 回完、空下來（不然下一則排進佇列，也記得下來）。
      await _until(tester, () => workspace.session(id)?.cli?.state == 'idle', seconds: 15, what: '空下來');
    }
    await _press(tester, 'up');
    expect(draft(tester), 'second note');
    await _shot(tester, 'paste-history-up');
    // 游標在最後：先移到最前面，再換成更早的一則。
    await _press(tester, 'up');
    expect(draft(tester), 'second note');
    await _press(tester, 'up');
    expect(draft(tester), 'first note');
    // 最早的一則：游標移到最前面之後再按 ↑ 不換。
    await _press(tester, 'up');
    await _press(tester, 'up');
    expect(draft(tester), 'first note');
    expect(composer(tester).controller.selection.baseOffset, 0);
    // ↓：游標不在最後面時先移到最後，再按才換成下一則，過了最新的一則回到原本空著的草稿。
    await _press(tester, 'down');
    expect(draft(tester), 'first note', reason: '游標不在最後面：先移到最後');
    await _press(tester, 'down');
    expect(draft(tester), 'second note');
    await _press(tester, 'down');
    expect(draft(tester), '');
    await _shot(tester, 'paste-history-back');
  });

  testWidgets('⌘V：截圖與 Finder 拷貝的檔案上傳成引用、畫成小膠囊；只有文字時照常貼文字；選單列的「粘贴」也一樣', (tester) async {
    await open(tester);
    composer(tester).controller.clear();
    await _frames(tester);
    // 截圖：剪貼簿裡是 NSImage（跟從「预览」拷貝的一樣是 TIFF，App 轉成 PNG）。
    await Pasteboard.writeImage(await _png());
    await _press(tester, 'v', ['cmd']);
    await _until(tester, () => draft(tester).contains('@.tap-code/uploads/'), seconds: 15, what: '截圖上傳成引用');
    expect(draft(tester), matches(RegExp(r'^@\.tap-code/uploads/image-[0-9a-f]+\.png $')));
    await _until(tester, () => find.byType(ComposerPill).evaluate().length == 1, what: '畫成小膠囊');
    await tester.pump(const Duration(milliseconds: 400));
    await _shot(tester, 'paste-image');
    // Finder 拷貝的檔案：照檔名上傳。
    final file = File('${Directory.systemTemp.path}/tap-paste-notes.log')..writeAsStringSync('粘贴文件的验收日志\n');
    await Pasteboard.writeFiles([file.path]);
    await _press(tester, 'v', ['cmd']);
    await _until(tester, () => draft(tester).contains('tap-paste-notes-'), seconds: 15, what: '檔案上傳成引用');
    expect(find.byType(ComposerPill), findsNWidgets(2));
    await _shot(tester, 'paste-file');
    // 只有文字：照常貼文字（不上傳）。
    final before = draft(tester);
    await Clipboard.setData(const ClipboardData(text: 'plain words'));
    await _press(tester, 'v', ['cmd']);
    await _until(tester, () => draft(tester).endsWith('plain words'), what: '貼上文字');
    expect(draft(tester), '${before}plain words');
    // 選單列的「编辑 → 粘贴」：剪貼簿有截圖時一樣上傳。
    await Pasteboard.writeImage(await _png());
    final window = (await _debug.invokeMapMethod<String, Object?>('window'))!;
    debugPrint('第一回應者：${window['responder']}');
    expect(await _debug.invokeMethod<bool>('menu', {'title': '粘贴'}), isTrue, reason: '「粘贴」要能按');
    await _until(
      tester,
      () => RegExp('@\\.tap-code/uploads/image-').allMatches(draft(tester)).length == 2,
      seconds: 15,
      what: '選單的「粘贴」上傳截圖',
    );
    expect(find.byType(ComposerPill), findsNWidgets(3));
    await tester.pump(const Duration(milliseconds: 400));
    await _shot(tester, 'paste-menu');
    file.deleteSync();
    composer(tester).controller.clear();
    await _frames(tester);
  });
}
