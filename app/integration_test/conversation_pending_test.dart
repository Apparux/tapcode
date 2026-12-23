// 對話步驟預覽、待插入氣泡與未送出提示的 macOS 整合驗收：
// 1. 另開測試後端（app/tool/preview/backend.mjs，PREVIEW_DIR、PREVIEW_PORT 換掉；用改過的 fake-claude.mjs：工作中送進來的
//    訊息改成這一輪結束後的新一輪、「stuck in input」第一下回車沒收到），用第三輪的 edit-round.mjs
//    在一個 Claude Code 會話後面接上讀檔、改檔的一輪，會話 ID 給
//    TAP_EDIT_SESSION；tunnel.sh 接到 Mac，憑據寫成檔案傳過去（不印出來）。
// 2. Mac 上（副本帶 scripts/tap-code.sh 並換測試用 bundle ID）：
//      flutter test integration_test/conversation_pending_test.dart -d macos --dart-define=TAP_BACKEND=http://127.0.0.1:<埠> \
//        --dart-define=TAP_TOKEN=$(cat <憑據檔>) --dart-define=TAP_EDIT_SESSION=<會話>
// 3. 截圖在 Mac 的 $TMPDIR/tap-shots/b27-*.png。
// 用真的 App（TapApp、Workspace、事件連線、會話串流）；打字經 macos/Runner/MainFlutterWindow.swift 的 DebugHooks 由 AppKit 送，
// 滑鼠用 Flutter 的測試手勢。會在測試後端開兩個會話（戊、己），做完結束掉。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/main.dart';
import 'package:tap_code/pages/session/diff_view.dart' show DiffView;
import 'package:tap_code/pages/session/inspector.dart' show Inspector;
import 'package:tap_code/pages/session/session_screen.dart' show DockNote, SessionScreen;
import 'package:tap_code/pages/session/topbar.dart' show Topbar;
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/plugins/host.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/sign_in.dart';
import 'package:tap_code/state/workspace.dart';

const _backend = String.fromEnvironment('TAP_BACKEND', defaultValue: 'http://127.0.0.1:18572');
const _token = String.fromEnvironment('TAP_TOKEN');
const _editSession = String.fromEnvironment('TAP_EDIT_SESSION');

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

/// 打得出的字的鍵碼（美式鍵盤，macOS 的 kVK_*）。
const _letters = <String, int>{
  'a': 0, 's': 1, 'd': 2, 'f': 3, 'h': 4, 'g': 5, 'z': 6, 'x': 7, 'c': 8, 'v': 9, 'b': 11, 'q': 12, 'w': 13, //
  'e': 14, 'r': 15, 'y': 16, 't': 17, 'o': 31, 'u': 32, 'i': 34, 'p': 35, 'l': 37, 'j': 38, 'k': 40, 'n': 45, //
  'm': 46, ' ': 49,
};

/// 經 AppKit 打一串小寫英文與空白（一個字一個鍵）。
Future<void> _type(WidgetTester tester, String text) async {
  for (final char in text.split('')) {
    final code = _letters[char] ?? (throw ArgumentError('不會打「$char」'));
    await _debug.invokeMethod<void>('key', {'code': code, 'chars': char, 'plain': char, 'mods': <String>[]});
    await tester.pump(const Duration(milliseconds: 16));
  }
  await _frames(tester);
}

/// 經 AppKit 按回車。
Future<void> _enter(WidgetTester tester) async {
  await _debug.invokeMethod<void>('key', {'code': 36, 'chars': '\r', 'plain': '\r', 'mods': <String>[]});
  await _frames(tester);
}

Future<void> _frames(WidgetTester tester, [int count = 6]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 30));
  }
}

/// 滑鼠點一下。
Future<void> _click(WidgetTester tester, Offset at) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer(location: at);
  await mouse.down(at);
  await tester.pump(const Duration(milliseconds: 20));
  await mouse.up();
  await tester.pump(const Duration(milliseconds: 40));
  await mouse.removePointer();
  await _frames(tester);
}

Future<void> _clickOn(WidgetTester tester, Finder finder) => _click(tester, tester.getCenter(finder));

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

/// 一直推畫面直到條件成立（最多 [seconds] 秒）；等不到時存下那時的畫面。
Future<void> _until(WidgetTester tester, bool Function() ready, {int seconds = 10, required String what}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ready()) {
    if (DateTime.now().isAfter(end)) {
      await _shot(tester, 'b27-fail-${_failures++}');
      fail('等不到：$what');
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
}

var _failures = 0;

Finder _label(Pattern label) => find.bySemanticsLabel(label);
Finder _inSidebar(Pattern label) => find.descendant(of: find.byType(Sidebar), matching: _label(label));
Finder _inTopbar(Pattern label) => find.descendant(of: find.byType(Topbar), matching: _label(label));
bool _shown(Finder finder) => finder.evaluate().isNotEmpty;

/// 照名稱點最後一個（對話裡最下面的那一個）。
Future<void> _clickLast(WidgetTester tester, Pattern label) async {
  final found = _label(label);
  await _until(tester, () => _shown(found), what: '「$label」');
  await tester.ensureVisible(found.last);
  await _frames(tester);
  await _clickOn(tester, found.last);
}

/// 會話的 CLI 狀態（後端每秒推送的那一份）。
Future<String?> _cliState(String id) async {
  final list = (await _api('GET', '/sessions'))! as List;
  final session = list.cast<Map>().where((item) => item['id'] == id).firstOrNull;
  return (session?['cli'] as Map?)?['state'] as String?;
}

/// 等 CLI 到那個狀態（真的時間）。
Future<void> _waitCli(WidgetTester tester, String id, String state, {int seconds = 30}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (await _cliState(id) != state) {
    if (DateTime.now().isAfter(end)) fail('CLI 一直不是 $state');
    await tester.pump(const Duration(milliseconds: 300));
  }
}

/// 開一個 Claude Code 會話、取名字，等它做完開頭那一輪。
Future<String> _newSession(String name) async {
  final sessions = (await _api('GET', '/sessions'))! as List;
  final project = sessions.cast<Map>().firstWhere((s) => s['agent'] == 'claude')['projectId'];
  final created =
      (await _api('POST', '/sessions', {'projectId': project, 'agent': 'claude', 'args': <String>[]}))! as Map;
  final id = created['id']! as String;
  await _api('PATCH', '/sessions/$id', {'name': name});
  for (var i = 0; i < 100 && await _cliState(id) != 'idle'; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  return id;
}

/// 點輸入卡的輸入框（打字之前），等焦點真的落在 [session] 那個會話畫面的輸入框裡：剛從會話欄換過去時，點到的可能還是
/// 換走之前那個會話的輸入卡，否則最前幾個字可能遺失。
Future<void> _focusComposer(WidgetTester tester, String session) async {
  final field = _label(RegExp('^会话输入'));
  bool focused() =>
      FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<SessionScreen>()?.session.id ==
      session;
  final end = DateTime.now().add(const Duration(seconds: 10));
  while (!focused()) {
    if (DateTime.now().isAfter(end)) {
      await _shot(tester, 'b27-fail-${_failures++}');
      fail('焦點一直不在那個會話的輸入框裡');
    }
    if (_shown(field)) await _clickOn(tester, field.last);
    await tester.pump(const Duration(milliseconds: 200));
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  late Servers servers;
  late Workspace workspace;
  late Prefs prefs;
  final made = <String>[];

  setUpAll(() async {
    expect(_token, isNotEmpty, reason: '要給 --dart-define=TAP_TOKEN');
    expect(_editSession, isNotEmpty, reason: '要給 --dart-define=TAP_EDIT_SESSION（接上改檔那一輪的會話）');
    if (_shots.existsSync()) {
      for (final file in _shots.listSync()) {
        if (file.path.contains('/b27-')) file.deleteSync();
      }
    }
    final server = await signIn(_backend, _token, register: false, phone: false);
    servers = Servers(MemoryStore([server]));
    await servers.load();
    workspace = Workspace(servers);
    prefs = Prefs.memory({'themeVariant': 'light', 'lastSession': _editSession});
    PluginHost.shared.watch(workspace);
  });

  tearDownAll(() async {
    for (final id in made) {
      await _api('POST', '/sessions/$id/terminate', {}).catchError((Object _) => null);
    }
    workspace.dispose();
  });

  Future<void> open(WidgetTester tester) async {
    await _debug.invokeMethod<void>('resize', {'width': 1280, 'height': 860});
    await tester.pumpWidget(
      RepaintBoundary(
        key: _shotKey,
        child: TapApp(servers: servers, workspace: workspace, prefs: prefs),
      ),
    );
    await _until(tester, () => _shown(_label(RegExp('^会话输入'))), seconds: 20, what: '會話畫面');
    await tester.pump(const Duration(milliseconds: 600));
  }

  testWidgets('展開「编辑」那一步看改動，「预览文件」在右側欄打開那個檔', (tester) async {
    await open(tester);
    await _clickLast(tester, RegExp('工作了'));
    if (!_shown(_label(RegExp(r'^编辑')))) await _clickLast(tester, RegExp('个步骤'));
    await _clickLast(tester, RegExp(r'^编辑'));
    await _until(tester, () => _shown(find.byType(DiffView)), what: '改動（DiffView）');
    expect(
      find.descendant(of: find.byType(DiffView), matching: find.text('  if (!password) throw new Error("请输入密码");')),
      findsOneWidget,
    );
    await tester.ensureVisible(_label('预览文件'));
    await _frames(tester);
    await _shot(tester, 'b27-edit');
    await _clickOn(tester, _label('预览文件'));
    await _until(
      tester,
      () => _shown(find.descendant(of: find.byType(Inspector), matching: find.textContaining('login.ts'))),
      what: '右側欄打開 login.ts',
    );
    await tester.pump(const Duration(milliseconds: 800));
    await _shot(tester, 'b27-edit-preview');
  });

  testWidgets('工作中打字按 ⚡，對話最後面畫待插入的氣泡；看終端時待發送清單列「待插入」；這一輪結束後改成新的一輪送出', (tester) async {
    final id = await _newSession('戊：插入测试');
    made.add(id);
    await _api('POST', '/sessions/$id/queue', {'text': '慢慢整理一遍依赖 20 秒'});
    await _waitCli(tester, id, 'busy');
    await open(tester);
    await _until(tester, () => _shown(_inSidebar('戊：插入测试')), seconds: 20, what: '會話欄的戊');
    await _clickOn(tester, _inSidebar('戊：插入测试'));
    // 換過去之後才點輸入框（不然點到的是換走之前那個會話的輸入卡）：工作中的輸入卡寫「工作中，发送会排队…」。
    await tester.pump(const Duration(milliseconds: 800));
    await _until(tester, () => _shown(find.textContaining('工作中，发送会排队')), what: '戊的輸入卡（工作中）');
    await _focusComposer(tester, id);
    await _type(tester, 'also check the logs');
    await _until(tester, () => _shown(find.text('also check the logs')), what: '輸入框裡的「also check the logs」');
    await _until(tester, () => _shown(_label('插入当前回合')), what: '⚡ 插入当前回合');
    await _clickOn(tester, _label('插入当前回合').last);
    await _until(tester, () => _shown(find.text('插入当前回合 · 正在写回复，写完还没插入就作为新的一轮发送')), what: '待插入的氣泡');
    expect(find.text('also check the logs'), findsWidgets);
    await tester.pump(const Duration(milliseconds: 400));
    await _shot(tester, 'b27-steer');
    // 看終端：電腦上拿得到輸入權就直接鍵入（輸入卡藏著，網頁端也一樣），按狀態列的「返回输入框」回到輸入卡，待發送清單
    // 列「待插入」。
    await _clickOn(tester, _inTopbar('终端').first);
    await _until(tester, () => _shown(_label('返回输入框')), what: '狀態列的「返回输入框」');
    await _clickOn(tester, _label('返回输入框'));
    await _until(tester, () => _shown(find.textContaining('待插入', findRichText: true)), what: '待發送清單的「待插入」');
    await tester.pump(const Duration(milliseconds: 400));
    await _shot(tester, 'b27-steer-term');
    await _clickOn(tester, _inTopbar('对话').first);
    // 這一輪結束後 CLI 把它改成新的一輪送出：氣泡拿掉，那則底下註明一句。
    await _until(tester, () => _shown(find.text('插入前这一轮已经结束，作为新的一轮发送')), seconds: 40, what: '改成新的一輪送出的註明');
    expect(find.text('插入当前回合 · 正在写回复，写完还没插入就作为新的一轮发送'), findsNothing);
    await tester.pump(const Duration(milliseconds: 600));
    await _shot(tester, 'b27-late');
  });

  testWidgets('送出的訊息留在 CLI 的輸入框裡，4 秒後提示；按「按回车送出」替你按回車，送出了提示收起', (tester) async {
    final id = await _newSession('己：输入框测试');
    made.add(id);
    await open(tester);
    await _until(tester, () => _shown(_inSidebar('己：输入框测试')), seconds: 20, what: '會話欄的己');
    await _clickOn(tester, _inSidebar('己：输入框测试'));
    await tester.pump(const Duration(milliseconds: 800));
    await _focusComposer(tester, id);
    await _type(tester, 'stuck in input please');
    await _until(tester, () => _shown(find.text('stuck in input please')), what: '輸入框裡的「stuck in input please」');
    await _enter(tester);
    const note = '这条消息还在 Claude Code 的输入框里，没有送出';
    await _until(tester, () => _shown(find.text(note)), seconds: 15, what: '留在輸入框裡的提示');
    expect(find.descendant(of: find.byType(DockNote), matching: _label('按回车送出')), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    await _shot(tester, 'b27-unsent');
    await _clickOn(tester, _label('按回车送出'));
    await _until(tester, () => !_shown(find.text(note)), what: '提示收起');
    await _until(
      tester,
      () => _shown(find.textContaining('收到：stuck in input please', findRichText: true)),
      seconds: 15,
      what: '假的 Claude Code 收到並回覆',
    );
    // 送出了：之後不再提示。
    await tester.pump(const Duration(seconds: 6));
    expect(find.text(note), findsNothing);
    await _shot(tester, 'b27-unsent-sent');
  });
}
