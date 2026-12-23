// 點通知打開的 App 網址（tapcode://session/<會話>?server=<backendId>）在 macOS 版上從頭走一遍：網址經 LaunchServices 交給
// 正在跑的 App（macos/Runner/AppDelegate.swift 的 AppLinks，FlutterAppDelegate 轉來的 handleOpenURLs），經平台通道
// `tap-code/links` 到 Dart（lib/platform/app_link_channel.dart），工作區照它換伺服器、打開會話、找不到時提示。冷啟動時點的
// 通知：網址在 Dart 接上之前就到了，原生那邊先排著，main.dart 接上時一次拿走（第一段照這個順序做）。
// 在 macOS 上執行：
// 1. 這台另開兩台測試後端（app/tool/preview/backend.mjs，PREVIEW_DIR、PREVIEW_PORT 各換一個），`tunnel.sh` 各接到 Mac 的一個埠；
//    憑據寫成檔案傳過去（umask 077，不印出來）。
// 2. Mac 上把副本的 bundle ID 換掉（macos/Runner/Configs/AppInfo.xcconfig 的 PRODUCT_BUNDLE_IDENTIFIER，例如
//    com.tap-code.client.test）：同一個 ID 的話，`open tapcode://…` 可能交給已開啟的 Tap-Code 客户端，App 的資料夾也是同一個。
// 3. flutter test integration_test/app_link_macos_test.dart -d macos --dart-define=TAP_A=http://127.0.0.1:<甲的埠> \
//      --dart-define=TAP_B=http://127.0.0.1:<乙的埠> --dart-define=TAP_TOKEN_A=<憑據檔> --dart-define=TAP_TOKEN_B=<憑據檔>
// 4. 截圖在 $TMPDIR/tap-shots/link-*.png。跑完 `lsregister -u` 取消登記建出來的 App，刪掉 App 的資料夾。
// 記住的伺服器放在記憶體裡（MemoryStore），不碰鑰匙圈與 App 資料夾裡存的。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/api/api.dart' show Api;
import 'package:tap_code/main.dart';
import 'package:tap_code/pages/session/session_screen.dart' show SessionScreen;
import 'package:tap_code/platform/app_link_channel.dart';
import 'package:tap_code/state/app_links.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/sign_in.dart';
import 'package:tap_code/state/workspace.dart';

const _a = String.fromEnvironment('TAP_A', defaultValue: 'http://127.0.0.1:18391');
const _b = String.fromEnvironment('TAP_B', defaultValue: 'http://127.0.0.1:18392');
const _tokenA = String.fromEnvironment('TAP_TOKEN_A', defaultValue: '/tmp/tap-b25-tokA');
const _tokenB = String.fromEnvironment('TAP_TOKEN_B', defaultValue: '/tmp/tap-b25-tokB');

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

Future<void> _until(WidgetTester tester, bool Function() ready, {int seconds = 20, required String what}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ready()) {
    if (DateTime.now().isAfter(end)) {
      await _shot(tester, 'link-fail-${what.hashCode}');
      fail('等不到：$what');
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 眼前的會話（藏起來的不算）。
String? _shown(WidgetTester tester) {
  final screens = tester.widgetList<SessionScreen>(find.byType(SessionScreen)).where((screen) => screen.visible);
  return screens.length == 1 ? screens.single.session.id : null;
}

/// 經 LaunchServices 打開網址（跟點了 Bark 通知、在終端機 `open` 一樣）。
Future<void> _open(String url) async {
  final result = await Process.run('/usr/bin/open', [url]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Server a;
  late Server b;
  late Servers servers;
  late Workspace workspace;
  late Prefs prefs;
  // 兩台各一個 Claude Code 會話、一個終端（backend.mjs 開的），照「甲:claude」這樣記。
  final ids = <String, String>{};

  Future<void> show(WidgetTester tester) => tester.pumpWidget(
    RepaintBoundary(
      key: _shotKey,
      child: TapApp(servers: servers, workspace: workspace, prefs: prefs),
    ),
  );

  setUpAll(() async {
    a = await signIn(_a, File(_tokenA).readAsStringSync().trim(), register: false, phone: false);
    b = await signIn(_b, File(_tokenB).readAsStringSync().trim(), register: false, phone: false);
    for (final (name, server) in [('甲', a), ('乙', b)]) {
      for (final item in await Api(server.address, server.token).get<List<dynamic>>('/sessions')) {
        final session = (item as Map).cast<String, Object?>();
        ids['$name:${session['agent']}'] = session['id']! as String;
      }
    }
    servers = Servers(MemoryStore([a.copyWith(selected: true), b]));
    await servers.load();
    workspace = Workspace(servers);
    prefs = Prefs.memory({'themeVariant': 'light'});
    // 跟冷啟動時點了通知一樣：Dart 接上之前網址就到了（原生那邊先排著），main.dart 在 runApp 之前接上時一次拿走。
    await _open('tapcode://session/${ids['乙:claude']}?server=${b.id}');
    await Future<void>.delayed(const Duration(seconds: 2));
    await AppLinkChannel.listen(AppLinks.instance.receive);
    expect(AppLinks.instance.pending?.session, ids['乙:claude']);
  });

  tearDownAll(() => workspace.dispose());

  testWidgets('macOS：Dart 接上之前收到的網址（冷啟動時點的通知）先排著，App 一打開就換到那台、打開那個會話', (tester) async {
    await show(tester);
    await _until(
      tester,
      () => servers.active?.id == b.id && _shown(tester) == ids['乙:claude'],
      what: '換到乙、打開乙的 Claude Code 會話',
    );
    await tester.pump(const Duration(milliseconds: 800));
    await _shot(tester, 'link-1-queued-switch-to-b');
  });

  testWidgets('macOS：App 開著時 open tapcode://…，換到那台、打開那個會話；找不到時提示', (tester) async {
    await show(tester);
    await _until(tester, () => _shown(tester) == ids['乙:claude'], what: '乙的 Claude Code 會話');

    // 1. 回到甲的終端（換回去）。
    final shellA = ids['甲:shell']!;
    await _open('tapcode://session/$shellA?server=${a.id}');
    await _until(tester, () => servers.active?.id == a.id && _shown(tester) == shellA, what: '換回甲、打開甲的終端');
    await tester.pump(const Duration(milliseconds: 800));
    await _shot(tester, 'link-2-back-to-a');

    // 2. 同一台的另一個會話：不換伺服器。
    final claudeA = ids['甲:claude']!;
    await _open('tapcode://session/$claudeA?server=${a.id}');
    await _until(tester, () => _shown(tester) == claudeA, what: '打開甲的 Claude Code 會話');
    expect(servers.active?.id, a.id);
    await tester.pump(const Duration(milliseconds: 800));
    await _shot(tester, 'link-3-same-server');

    // 3. 會話不存在、伺服器沒記住、網址格式有誤：提示，留在原本的會話。
    await _open('tapcode://session/00000000-0000-4000-8000-000000000000?server=${a.id}');
    await _until(tester, () => find.text('未找到该会话，可能已删除。').evaluate().isNotEmpty, what: '找不到會話的提示');
    await _shot(tester, 'link-4-missing-session');
    expect(_shown(tester), claudeA);
    await tester.pump(const Duration(seconds: 5));
    await _open('tapcode://session/00000000-0000-4000-8000-000000000000?server=ffffffff-ffff-4fff-8fff-ffffffffffff');
    await _until(
      tester,
      () => find.text('此设备未保存该会话所在的服务器。可在「设置 → 服务器」添加直接连接。').evaluate().isNotEmpty,
      what: '找不到伺服器的提示',
    );
    await _shot(tester, 'link-5-missing-server');
    expect(servers.active?.id, a.id);
    await tester.pump(const Duration(seconds: 5));
    await _open('tapcode://session');
    await _until(tester, () => find.text('链接格式有误。').evaluate().isNotEmpty, what: '格式有誤的提示');
    await _shot(tester, 'link-6-bad-link');
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 300));
  });
}
