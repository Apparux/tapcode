// 在 macOS 實機 App 驗收系統通知（lib/state/desktop_notices.dart、macos/Runner/AppDelegate.swift 的 SystemNotices）：
// 1. App 在眼前時後端不送：讓假的 Claude Code 等你批准，通知中心裡沒有這個 App 的通知。
// 2. App 隱藏（⌘H，生命週期變成 hidden，工作區報給後端不在眼前）之後再等你批准：通知串流送來一則，顯示成系統通知（標題寫會話與
//    CLI、內文寫要批准什麼、帶「允许」「拒绝」），程序坞圖示寫卡在你身上的會話數。
// 3. 按通知上的「允许」：經審批接口回應，假的 Claude Code 接著做完這一輪；「完成了 · …」那一則取代同一個會話的那一則。
// 4. 點那一則：視窗叫到前面，從終端換到那個會話、打開交付卡。
// 5. 設定的「测试通知」那一條（POST /push/test，local）：通知中心多一則測試通知。
// SSH 無法截取螢幕、點不到通知中心：經 macos/Runner/MainFlutterWindow.swift 的 DebugHooks 問通知中心裡這個 App 的通知（`notices`）、
// 點其中一則（`noticeRespond`，跟真的點走同一條路），權限用「提供時不打擾」（`noticeProvisional`，不跳出要權限的提示，通知直接進
// 通知中心；真的要權限需由使用者在設定的「系统通知」按一次）。
// 步驟跟 composer_drop_macos_test.dart 一樣：這台另開測試後端（app/tool/preview/backend.mjs）、`tunnel.sh` 接到 Mac，app/ 與
// scripts/tap-code.sh 傳過去、bundle ID 換掉（換過才是一個還沒問過權限的 App），Mac 上：
//   flutter test integration_test/notices_macos_test.dart -d macos \
//     --dart-define=TAP_BACKEND=http://127.0.0.1:<Mac 的埠> --dart-define=TAP_TOKEN=$(cat <憑據檔>)
// 截圖在 Mac 的 $TMPDIR/tap-shots/（notice-*）。跑完 `lsregister -u` 建出來的 App，刪掉 App 的資料夾。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/main.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/app_links.dart';
import 'package:tap_code/state/desktop_notices.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/sign_in.dart';
import 'package:tap_code/state/web_push.dart' show PushTest;
import 'package:tap_code/state/workspace.dart';

const _backend = String.fromEnvironment('TAP_BACKEND', defaultValue: 'http://127.0.0.1:19745');
const _token = String.fromEnvironment('TAP_TOKEN');
const _debug = MethodChannel('tap-code/debug');

Future<Object?> _api(String method, String path, [Object? body]) async {
  final request = http.Request(method, Uri.parse('$_backend/api/v1$path'))
    ..headers['Authorization'] = 'Bearer $_token'
    ..headers['Content-Type'] = 'application/json';
  if (body != null) request.body = jsonEncode(body);
  final response = await http.Response.fromStream(await request.send());
  if (response.statusCode >= 400) throw StateError('$method $path：${response.statusCode} ${response.body}');
  return response.body.isEmpty ? null : jsonDecode(response.body);
}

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

/// 等到 [ready] 傳回非 null（每 200 毫秒看一次，畫面照常往前走）。
Future<T> _until<T>(WidgetTester tester, Future<T?> Function() ready, {int seconds = 30, required String what}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (true) {
    final value = await ready();
    if (value != null) return value;
    if (DateTime.now().isAfter(end)) {
      await _shot(tester, 'notice-fail-${what.hashCode}');
      fail('等不到：$what');
    }
    await tester.pump(const Duration(milliseconds: 200));
  }
}

/// 通知中心裡這個 App 的通知（舊的在前）、權限與程序坞圖示上的數字。
Future<Map<String, Object?>> _notices() async => (await _debug.invokeMapMethod<String, Object?>('notices'))!;

Future<List<Map<String, Object?>>> _delivered() async => [
  for (final item in (await _notices())['delivered']! as List) (item as Map).cast<String, Object?>(),
];

Future<Map<String, Object?>?> _session(String id) async {
  for (final item in await _api('GET', '/sessions') as List) {
    final session = (item as Map).cast<String, Object?>();
    if (session['id'] == id) return session;
  }
  return null;
}

String? _shown(WidgetTester tester) {
  final screens = tester.widgetList<SessionScreen>(find.byType(SessionScreen)).where((screen) => screen.visible);
  return screens.length == 1 ? screens.single.session.id : null;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('macOS：在眼前時後端不送；不在眼前時顯示系統通知，按「允许」回應，點擊後打開那個會話與交付卡', (tester) async {
    expect(_token, isNotEmpty, reason: '要給 --dart-define=TAP_TOKEN=…');
    await _debug.invokeMethod<Object?>('noticeClear');
    await DesktopNotices.instance.listen();
    // 換過 bundle ID、第一次跑時是還沒問過（default）；重跑時是上次給的「提供時不打擾」。
    debugPrint('權限（打開時）：${DesktopNotices.instance.permission}（系統 ${(await _notices())['status']}）');
    expect(await _debug.invokeMethod<String>('noticeProvisional'), 'granted');
    await DesktopNotices.instance.refresh();
    expect(DesktopNotices.instance.permission, 'granted');

    final server = await signIn(_backend, _token, register: false, phone: false);
    final servers = Servers(MemoryStore([server.copyWith(selected: true)]));
    await servers.load();
    final workspace = Workspace(servers);
    final prefs = Prefs.memory({'themeVariant': 'light', 'notify': true});
    DesktopNotices.instance.watch(servers, prefs);
    final list = [for (final item in await _api('GET', '/sessions') as List) (item as Map).cast<String, Object?>()];
    final claude = list.firstWhere((session) => session['agent'] == 'claude' && session['status'] == 'running');
    final shell = list.firstWhere((session) => session['agent'] == 'shell' && session['status'] == 'running');
    final claudeId = claude['id']! as String;
    final shellId = shell['id']! as String;
    // 先看終端：點通知之後要換到 Claude Code 的那個會話。
    AppLinks.instance.openSession(shellId);
    await tester.pumpWidget(
      RepaintBoundary(
        key: _shotKey,
        child: TapApp(servers: servers, workspace: workspace, prefs: prefs),
      ),
    );
    await _until(tester, () async => _shown(tester) == shellId ? true : null, what: '打開終端');
    await _until(tester, () async => DesktopNotices.instance.streaming ? true : null, what: '連上通知串流');
    debugPrint('生命週期（打開後）：${WidgetsBinding.instance.lifecycleState}，${await _debug.invokeMethod<Object?>('active')}');

    // 1. 在眼前：照 App 在前景時那樣報給後端（SSH 叫起的 App 不一定在前景），等你批准時不送。
    workspace.foreground(true, viewing: shellId);
    await tester.pump(const Duration(seconds: 1));
    await _api('POST', '/sessions/$claudeId/queue', {'text': '安装依赖'});
    final first = await _until(
      tester,
      () async => ((await _session(claudeId))?['approval'] as Map?)?.cast<String, Object?>(),
      what: '第一次等你批准',
    );
    await tester.pump(const Duration(seconds: 5));
    expect(await _delivered(), isEmpty, reason: '在眼前時後端不該送');
    await _api('POST', '/sessions/$claudeId/approvals/${first['id']}', {'decision': 'deny'});
    await _until(
      tester,
      () async =>
          (await _session(claudeId))?['approval'] == null &&
              ((await _session(claudeId))?['cli'] as Map?)?['state'] == 'idle'
          ? true
          : null,
      what: '拒絕之後回到空閒',
    );
    await tester.pump(const Duration(seconds: 3));
    expect(await _delivered(), isEmpty, reason: '在眼前時「完成了」也不該送');

    // 2. 隱藏 App：生命週期變成 hidden，工作區報給後端不在眼前；再等你批准就收到系統通知。Mac 鎖著螢幕時（SSH 叫起的 App 從沒
    //    到過前景、視窗一直被遮住），引擎不送生命週期（macOS 的 FlutterEngine 照 App 的 active 與視窗的 occlusion 換），這時照
    //    工作區頁收到 hidden 時那樣報（pages/workspace.dart 的 didChangeAppLifecycleState）。
    await _debug.invokeMethod<Object?>('hide');
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (WidgetsBinding.instance.lifecycleState != AppLifecycleState.hidden && DateTime.now().isBefore(end)) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    debugPrint('生命週期（隱藏後）：$lifecycle，${await _debug.invokeMethod<Object?>('active')}');
    if (lifecycle != AppLifecycleState.hidden) {
      debugPrint('引擎沒有送生命週期（螢幕鎖著？），照 hidden 報給後端');
      workspace.foreground(false, viewing: shellId);
    }
    // 後端把 10 秒內再變成等你的當成同一件事（server/src/push.rs 的 RECENT_MS，從第一次「需要你」算起，那一次在眼前沒送）：
    // 隔開再讓它等你。
    await tester.pump(const Duration(seconds: 11));
    await _api('POST', '/sessions/$claudeId/queue', {'text': '安装依赖'});
    final second = await _until(
      tester,
      () async => ((await _session(claudeId))?['approval'] as Map?)?.cast<String, Object?>(),
      what: '第二次等你批准',
    );
    final asking = await _until(
      tester,
      () async => (await _delivered()).where((notice) => notice['id'] == claudeId).firstOrNull,
      what: '等你批准的系統通知',
    );
    debugPrint('通知：${jsonEncode(asking)}');
    expect(asking['title'], endsWith('Claude Code'));
    expect(asking['body'], startsWith('等你批准'));
    expect(asking['category'], 'approval');
    final info = (asking['info']! as Map).cast<String, Object?>();
    expect(info['server'], server.id);
    expect(info['url'], '/#/s/$claudeId');
    expect(info['session'], claudeId);
    expect(info['approval'], second['id']);
    expect((await _notices())['badge'], isNotEmpty);

    // 3. 按「允许」：經審批接口回應（不打開視窗），這一輪做完，「完成了」那一則取代它。
    expect(await _debug.invokeMethod<bool>('noticeRespond', {'id': claudeId, 'action': 'allow'}), isTrue);
    await _until(tester, () async => (await _session(claudeId))?['approval'] == null ? true : null, what: '允許之後請求收掉');
    final done = await _until(
      tester,
      () async => (await _delivered())
          .where((notice) => notice['id'] == claudeId && (notice['body']! as String).startsWith('完成了'))
          .firstOrNull,
      what: '「完成了」的系統通知',
    );
    debugPrint('完成：${jsonEncode(done)}');
    expect(done['category'], '');
    expect((done['info']! as Map)['url'], '/#/s/$claudeId?result');
    expect((await _delivered()).where((notice) => notice['id'] == claudeId), hasLength(1));
    expect(_shown(tester), shellId);

    // 4. 點那一則：視窗叫到前面，換到那個會話、打開交付卡。
    expect(find.textContaining('任务：'), findsNothing);
    expect(await _debug.invokeMethod<bool>('noticeRespond', {'id': claudeId, 'action': 'open'}), isTrue);
    await _until(tester, () async => _shown(tester) == claudeId ? true : null, what: '換到 Claude Code 的會話');
    // 右側欄換到「交付」（看哪一輪照 logic/turn_result.dart 的 latestFinished，跟網頁端一樣，這裡不比）。
    await _until(tester, () async => find.textContaining('任务：').evaluate().isNotEmpty ? true : null, what: '右側欄的交付卡');
    await tester.pump(const Duration(milliseconds: 600));
    debugPrint('生命週期（點擊之後）：${WidgetsBinding.instance.lifecycleState}，${await _debug.invokeMethod<Object?>('active')}');
    await _shot(tester, 'notice-1-opened-result');

    // 5. 「测试通知」：送到通知串流，連著它的 App 顯示一則。
    // 經 SSH 通道時共用的連線偶爾被收掉（「无法连接执行内核」）：再試一次。
    PushTest? tested;
    for (var attempt = 0; tested == null && attempt < 3; attempt++) {
      try {
        tested = await DesktopNotices.instance.test(workspace.spaces.first.api);
      } on ApiError catch (error) {
        debugPrint('测试通知第 ${attempt + 1} 次：$error');
        await tester.pump(const Duration(seconds: 1));
      }
    }
    expect(tested?.ok, isTrue, reason: tested?.reason);
    final test = await _until(
      tester,
      () async => (await _delivered()).where((notice) => notice['id'] == 'tap-code-test').firstOrNull,
      what: '測試通知',
    );
    expect(test['body'], '测试通知：这台设备收得到推送');

    await _debug.invokeMethod<Object?>('noticeClear');
    DesktopNotices.instance.reset();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 300));
    workspace.dispose();
  });
}
