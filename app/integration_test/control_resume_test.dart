// 輸入權被自己的舊連線佔著（server/src/stream.rs 登入訊息的 page、sessions.rs 的 Runtime::attend；App 是 api/stream.dart 的
// SessionStream.page）在 macOS 版上的驗收：真的 App（TapApp、會話串流）連另開的測試後端，中間隔著 app/tool/preview/flaky.mjs。
// App 拿到輸入權之後網路斷掉：flaky.mjs 把已接上的 WebSocket 停住（不轉送、不關閉），再把 App 那一頭關掉（換網路時系統關掉
// 舊連線），後端那一頭仍停著（後端以為舊的連線還在、仍握著輸入權，要等 TCP 逾時）。App 照 backoff 重新連上：
// - 後端認得同一頁：一接上輸入權就是這一條的，不浮出「输入权属于其他设备」、不變灰，能直接送出；後端斷開舊的那一條，「设备」
//   只有這台的一筆。
// - 舊版的後端不認得：3 秒後浮出「输入权属于其他设备」（拿改之前的後端跑，這一項不過）。
// 步驟：
// 1. 這台：測試後端（backend.mjs，PREVIEW_DIR、PREVIEW_PORT 另開）、`node app/tool/preview/flaky.mjs <轉發的埠> <後端的埠>`、
//    `tunnel.sh <Mac 的埠> <轉發的埠>`；app/ 打包傳過去，憑據寫成檔案傳過去（不印出來）。
// 2. Mac 上：flutter test integration_test/control_resume_test.dart -d macos \
//      --dart-define=TAP_BACKEND=http://127.0.0.1:<Mac 的埠> --dart-define=TAP_TOKEN=$(cat <憑據檔>)
// 3. 截圖在暫存資料夾的 tap-shots/control-*.png（Mac 上為 $TMPDIR/tap-shots/）。
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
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
import 'package:tap_code/pages/session/handoff.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/sign_in.dart';
import 'package:tap_code/state/workspace.dart';

const _backend = String.fromEnvironment('TAP_BACKEND', defaultValue: 'http://127.0.0.1:18141');
const _token = String.fromEnvironment('TAP_TOKEN');

const _debug = MethodChannel('tap-code/debug');

/// 測試後端的接口（經 flaky.mjs 轉過去）。
Future<Object?> _api(String method, String path, [Object? body]) async {
  final request = http.Request(method, Uri.parse('$_backend/api/v1$path'))
    ..headers['Authorization'] = 'Bearer $_token'
    ..headers['Content-Type'] = 'application/json';
  if (body != null) request.body = jsonEncode(body);
  final response = await http.Response.fromStream(await request.send());
  if (response.statusCode >= 400) throw StateError('$method $path：${response.statusCode} ${response.body}');
  return response.body.isEmpty ? null : jsonDecode(response.body);
}

/// 切換 flaky.mjs：freeze（已接上的 WebSocket 停住）、cut（停住的把 App 那一頭關掉）、release（收尾）；傳回現在的狀態。
Future<Map<String, Object?>> _flaky([String? step]) async {
  final uri = Uri.parse('$_backend/__flaky${step == null ? '' : '/$step'}');
  final response = step == null ? await http.get(uri) : await http.post(uri);
  expect(response.statusCode, 200, reason: '要經 app/tool/preview/flaky.mjs 連到測試後端');
  return (jsonDecode(response.body) as Map).cast<String, Object?>();
}

/// 另開一條只看的連線（經 flaky.mjs，網路回來之後新接上的照常轉送）：會話「设备」清單（不送 acquire）。
Future<List<Map<String, Object?>>> _devices(String session) async {
  final socket = await WebSocket.connect('${_backend.replaceFirst('http', 'ws')}/api/v1/sessions/$session/stream');
  socket.add(jsonEncode({'type': 'auth', 'token': _token, 'after': 0, 'tail': 1, 'client': '验收脚本'}));
  try {
    await for (final data in socket.timeout(const Duration(seconds: 10))) {
      if (data is! String) continue;
      final message = (jsonDecode(data) as Map).cast<String, Object?>();
      if (message['type'] != 'devices') continue;
      return [
        for (final item in message['items']! as List)
          if ((item as Map)['client'] != '验收脚本') item.cast<String, Object?>(),
      ];
    }
    throw StateError('没有收到 devices');
  } finally {
    await socket.close();
  }
}

/// 打得出的字的鍵碼（美式鍵盤）。
const _letters = <String, int>{
  'a': 0, 's': 1, 'd': 2, 'f': 3, 'h': 4, 'g': 5, 'z': 6, 'x': 7, 'c': 8, 'v': 9, 'b': 11, 'q': 12, 'w': 13, //
  'e': 14, 'r': 15, 'y': 16, 't': 17, 'o': 31, 'u': 32, 'i': 34, 'p': 35, 'l': 37, 'j': 38, 'k': 40, //
  'n': 45, 'm': 46, ' ': 49,
};

/// 經 AppKit 打一串小寫英文（一個字一個鍵）。
Future<void> _type(WidgetTester tester, String text) async {
  for (final char in text.split('')) {
    await _debug.invokeMethod<void>('key', {
      'code': _letters[char] ?? (throw ArgumentError('不會打「$char」')),
      'chars': char,
      'plain': char,
      'mods': <String>[],
    });
    await tester.pump(const Duration(milliseconds: 16));
  }
  await tester.pump(const Duration(milliseconds: 200));
}

/// 經 AppKit 按回車（電腦版輸入卡按回車送出）。
Future<void> _enter(WidgetTester tester) async {
  await _debug.invokeMethod<void>('key', {'code': 36, 'chars': '\r', 'plain': '\r', 'mods': <String>[]});
  await tester.pump(const Duration(milliseconds: 200));
}

/// 滑鼠點擊。
Future<void> _click(WidgetTester tester, Finder finder) async {
  final at = tester.getCenter(finder.first);
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer(location: at);
  await mouse.down(at);
  await tester.pump(const Duration(milliseconds: 20));
  await mouse.up();
  await mouse.removePointer();
  await tester.pump(const Duration(milliseconds: 200));
}

final _shotKey = GlobalKey();
final _shots = Directory('${Directory.systemTemp.path}/tap-shots');

/// 畫面畫成 PNG（照視窗的像素密度），存在暫存資料夾的 tap-shots/。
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

/// 一直推畫面直到條件成立（最多 [seconds] 秒）。
Future<void> _until(WidgetTester tester, bool Function() ready, {int seconds = 10, required String what}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ready()) {
    if (DateTime.now().isAfter(end)) {
      await _shot(tester, 'control-fail');
      fail('等不到：$what');
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 這一格輸入區的樣子：能不能輸入、浮出切換的入口沒有、變灰沒有、輸入框有沒有焦點。
typedef _Look = ({bool canInput, bool handoff, bool grey, bool focused});

_Look _look(WidgetTester tester) {
  final composer = tester.widget<Composer>(find.byType(Composer).first);
  final fade = tester.widget<AnimatedOpacity>(
    find.ancestor(of: find.byType(Composer).first, matching: find.byType(AnimatedOpacity)).first,
  );
  return (
    canInput: composer.canInput,
    handoff: find.byType(HandoffLayer).evaluate().isNotEmpty,
    grey: fade.opacity < 1,
    focused: composer.focusNode.hasFocus,
  );
}

bool _hasComposer() => find.byType(Composer).evaluate().isNotEmpty;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  late Servers servers;
  late Workspace workspace;
  late Prefs prefs;
  late String session;

  setUpAll(() async {
    expect(_token, isNotEmpty, reason: '要給 --dart-define=TAP_TOKEN');
    if (_shots.existsSync()) {
      for (final file in _shots.listSync()) {
        if (file.path.contains('/control-')) file.deleteSync();
      }
    }
    final sessions = [
      for (final item in (await _api('GET', '/sessions'))! as List) (item as Map).cast<String, Object?>(),
    ];
    session = sessions.firstWhere((s) => s['agent'] == 'claude' && s['status'] == 'running')['id']! as String;
    final server = await signIn(_backend, _token, register: false, phone: false);
    servers = Servers(MemoryStore([server]));
    await servers.load();
    workspace = Workspace(servers);
    prefs = Prefs.memory({'themeVariant': 'light', 'lastSession': session});
  });

  tearDownAll(() async {
    workspace.dispose();
    await _flaky('release');
  });

  testWidgets('握著輸入權時網路斷掉（後端還以為舊的連著）、重新連上：直接拿回輸入權，不浮出「输入权属于其他设备」，能送出', (tester) async {
    await _debug.invokeMethod<void>('resize', {'width': 1280, 'height': 860});
    await tester.pumpWidget(
      RepaintBoundary(
        key: _shotKey,
        child: TapApp(servers: servers, workspace: workspace, prefs: prefs),
      ),
    );
    await _until(tester, () => _hasComposer() && _look(tester).canInput, seconds: 30, what: '拿到輸入權');
    await tester.pump(const Duration(seconds: 2));
    await _click(tester, find.descendant(of: find.byType(Composer).first, matching: find.byType(EditableText)));
    expect(_look(tester).focused, isTrue, reason: '點進輸入框');
    final before = await _devices(session);
    debugPrint('斷網前的「设备」：${jsonEncode(before)}');
    await _shot(tester, 'control-0-before');

    // 網路斷掉：停住所有 WebSocket，再把 App 那一頭關掉（後端那一頭仍停著，以為還連著）。
    final looks = <_Look>[];
    final dropped = DateTime.now();
    await _flaky('freeze');
    await _flaky('cut');
    // 先等到斷線（不能輸入），再等重新連上之後能輸入。
    await _until(tester, () {
      looks.add(_look(tester));
      return !looks.last.canInput;
    }, what: '斷線之後不能輸入');
    await _until(
      tester,
      () {
        looks.add(_look(tester));
        return looks.last.canInput;
      },
      seconds: 15,
      what: '重新連上之後能輸入',
    );
    final back = DateTime.now().difference(dropped);
    debugPrint('斷線後 ${back.inMilliseconds} 毫秒能再輸入');
    // 等過接回的 3 秒：舊版的後端這時浮出「输入权属于其他设备」。
    final end = DateTime.now().add(const Duration(seconds: 4));
    while (DateTime.now().isBefore(end)) {
      await tester.pump(const Duration(milliseconds: 50));
      looks.add(_look(tester));
    }
    await _shot(tester, 'control-1-reconnected');
    final after = await _devices(session);
    debugPrint('重新連上後的「设备」：${jsonEncode(after)}');
    final state = await _flaky();
    final frozen = [
      for (final item in state['sockets']! as List)
        if ((item as Map)['frozen'] == true && (item['url'] as String).contains('/stream')) item,
    ];
    debugPrint('停住的會話串流：${jsonEncode(frozen)}');

    expect(looks.where((look) => look.handoff), isEmpty, reason: '重新連上之後浮出過「输入权属于其他设备」');
    expect(looks.where((look) => look.grey), isEmpty, reason: '重新連上之後輸入區變灰過');
    expect(_look(tester).canInput, isTrue);
    expect(after.where((item) => item['client'] == 'Tap-Code 应用'), hasLength(1), reason: '「设备」留著舊的那一筆');
    expect(after.singleWhere((item) => item['client'] == 'Tap-Code 应用')['controlling'], isTrue);
    expect(frozen, isNotEmpty);
    expect(frozen.every((item) => item['closed'] == true), isTrue, reason: '後端沒有斷開舊的那一條');

    // 直接能送出：打一句按回車，假的 Claude Code 回「收到：…」（每次跑帶一個不同的字，前一次的回覆不算）。
    final random = math.Random();
    final said = 'back online ${String.fromCharCodes([for (var i = 0; i < 6; i++) 97 + random.nextInt(26)])}';
    await _click(tester, find.descendant(of: find.byType(Composer).first, matching: find.byType(EditableText)));
    await _type(tester, said);
    await _enter(tester);
    await _until(
      tester,
      () => find.textContaining('收到：$said', findRichText: true).evaluate().isNotEmpty,
      seconds: 20,
      what: '假的 Claude Code 回覆',
    );
    await tester.pump(const Duration(milliseconds: 500));
    await _shot(tester, 'control-2-sent');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 300));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
