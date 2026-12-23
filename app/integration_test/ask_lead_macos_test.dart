// 等你的卡片照回覆樣式繪製 Markdown 的 macOS 整合驗收：
// 1. 另開測試後端（app/tool/preview/backend.mjs，PREVIEW_DIR、PREVIEW_PORT 換掉；用改過的 fake-claude.mjs：「ask with
//    lead」提問前經 MessageDisplay hook 交出 Markdown 的說明，「plan approval」交出計畫等你批准）；tunnel.sh 接到 Mac，憑據
//    寫成檔案傳過去（不印出來）。
// 2. Mac 上（副本帶 scripts/tap-code.sh 並換測試用 bundle ID）：
//      flutter test integration_test/ask_lead_macos_test.dart -d macos --dart-define=TAP_BACKEND=http://127.0.0.1:<埠> \
//        --dart-define=TAP_TOKEN=$(cat <憑據檔>)
// 3. 截圖在 Mac 的 $TMPDIR/tap-shots/b29-*.png。
// 用真的 App（TapApp、Workspace、事件連線、會話串流）。會在測試後端開三個會話（庚、辛、壬），都不回答，做完結束掉；
// 「从终端读」那一個開之前暫時關掉 Claude Code 的「提问前的说明」hook，開好就打開。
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
import 'package:tap_code/pages/session/approval.dart' show WaitingCard;
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/plugins/host.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/sign_in.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/ui/markdown.dart' show MarkdownView;

const _backend = String.fromEnvironment('TAP_BACKEND', defaultValue: 'http://127.0.0.1:18729');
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

var _failures = 0;

/// 一直推畫面直到條件成立（最多 [seconds] 秒）；等不到時存下那時的畫面。
Future<void> _until(WidgetTester tester, bool Function() ready, {int seconds = 10, required String what}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ready()) {
    if (DateTime.now().isAfter(end)) {
      await _shot(tester, 'b29-fail-${_failures++}');
      fail('等不到：$what');
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Finder _inSidebar(Pattern label) => find.descendant(of: find.byType(Sidebar), matching: find.bySemanticsLabel(label));
bool _shown(Finder finder) => finder.evaluate().isNotEmpty;

/// 卡片裡畫好的 Markdown。
Finder get _cardMarkdown => find.descendant(of: find.byType(WaitingCard), matching: find.byType(MarkdownView));

/// 卡片裡每一段字（RichText）接起來。
String _cardText(WidgetTester tester) => [
  for (final rich in tester.widgetList<RichText>(
    find.descendant(of: find.byType(WaitingCard), matching: find.byType(RichText)),
  ))
    rich.text.toPlainText(includePlaceholders: false),
].join('\n');

/// 等你的那一筆（會話清單裡的，後端每秒推送）。
Future<Map?> _approval(String id) async {
  final list = (await _api('GET', '/sessions'))! as List;
  final session = list.cast<Map>().where((item) => item['id'] == id).firstOrNull;
  return session?['approval'] as Map?;
}

/// 開一個 Claude Code 會話、取名字，等它做完開頭那一輪；排一句話，等它停在卡片上（[ready] 照那一筆請求判斷）。
Future<String> _waiting(String name, String text, bool Function(Map approval) ready) async {
  final sessions = (await _api('GET', '/sessions'))! as List;
  final project = sessions.cast<Map>().firstWhere((s) => s['agent'] == 'claude')['projectId'];
  final created =
      (await _api('POST', '/sessions', {'projectId': project, 'agent': 'claude', 'args': <String>[]}))! as Map;
  final id = created['id']! as String;
  await _api('PATCH', '/sessions/$id', {'name': name});
  for (var i = 0; i < 100; i++) {
    final list = (await _api('GET', '/sessions'))! as List;
    if ((list.cast<Map>().firstWhere((s) => s['id'] == id)['cli'] as Map?)?['state'] == 'idle') break;
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  await _api('POST', '/sessions/$id/queue', {'text': text});
  for (var i = 0; i < 100; i++) {
    final approval = await _approval(id);
    if (approval != null && ready(approval)) return id;
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  throw StateError('$name 沒停在卡片上');
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  late Servers servers;
  late Workspace workspace;
  late Prefs prefs;
  final made = <String>[];
  late String lead, plain, plan;

  setUpAll(() async {
    expect(_token, isNotEmpty, reason: '要給 --dart-define=TAP_TOKEN');
    if (_shots.existsSync()) {
      for (final file in _shots.listSync()) {
        if (file.path.contains('/b29-')) file.deleteSync();
      }
    }
    lead = await _waiting('庚：提问前的说明', 'ask with lead', (a) => ((a['lead'] as String?) ?? '').isNotEmpty);
    made.add(lead);
    // 從終端讀的那一個：開之前關掉交出說明的 hook，開好就打開（不影響之後開的會話）。
    await _api('PUT', '/agents/claude/hooks/display', {'enabled': false});
    try {
      plain = await _waiting('辛：读自终端', 'ask with lead', (a) => a['lead'] == null);
    } finally {
      await _api('PUT', '/agents/claude/hooks/display', {'enabled': true});
    }
    made.add(plain);
    plan = await _waiting('壬：计划审批', 'plan approval', (a) => a['tool'] == 'ExitPlanMode');
    made.add(plan);
    final server = await signIn(_backend, _token, register: false, phone: false);
    servers = Servers(MemoryStore([server]));
    await servers.load();
    workspace = Workspace(servers);
    prefs = Prefs.memory({'themeVariant': 'light', 'lastSession': lead});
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
    await _until(tester, () => _shown(find.byType(WaitingCard)), seconds: 20, what: '等你的卡片');
    await tester.pump(const Duration(milliseconds: 600));
  }

  /// 換到會話欄裡的那一個，等卡片換成它的。
  Future<void> show(WidgetTester tester, String name, bool Function() ready, String what) async {
    await _until(tester, () => _shown(_inSidebar(name)), seconds: 20, what: '會話欄的$name');
    // 會話欄裡同名的不只一處（清單那一列與等你的那一組）：點第一個。
    await _clickOn(tester, _inSidebar(name).first);
    await _until(tester, ready, seconds: 15, what: what);
    await tester.pump(const Duration(milliseconds: 800));
    // 卡片貼著對話底部，比視窗高時說明在上面看不到：把卡片的頂端捲進畫面再截圖（對話清單是倒排的，alignment 1 是上緣；
    // tester.ensureVisible 照 0 對齊，只露出卡片的下緣）。
    await Scrollable.ensureVisible(tester.element(find.byType(WaitingCard)), alignment: 1);
    await tester.pump(const Duration(milliseconds: 600));
  }

  testWidgets('CLI 交來的提問前說明照回覆的樣子畫，從終端讀的照舊是純文字，計畫照正文畫（淺色、深色）', (tester) async {
    await open(tester);
    for (final variant in ['light', 'dark']) {
      prefs.themeVariant = variant;
      await _frames(tester, 10);
      // 庚：CLI 交來的原文（MessageDisplay hook）。
      await show(
        tester,
        '庚：提问前的说明',
        () => _shown(find.text('回答后会出现在对话里')) && _shown(_cardMarkdown),
        '庚的提問前說明（Markdown）',
      );
      expect(tester.widget<MarkdownView>(_cardMarkdown).text, startsWith('先比较两种做法'));
      final text = _cardText(tester);
      for (final mark in ['**', '```', '- **', '| ---']) {
        expect(text.contains(mark), isFalse, reason: '不該露出「$mark」');
      }
      expect(text, contains('cargo test -p server'));
      await _shot(tester, 'b29-lead-$variant');
      // 辛：從終端讀的，純文字（記號原樣留著）。
      await show(tester, '辛：读自终端', () => _shown(find.text('读自终端，回答后会出现在对话里')), '辛的提問前說明（從終端讀）');
      expect(_cardMarkdown, findsNothing);
      expect(_cardText(tester), contains('**SQLite**'));
      await _shot(tester, 'b29-lead-term-$variant');
      // 壬：計畫的審批卡片。
      await show(tester, '壬：计划审批', () => _shown(_cardMarkdown) && _shown(find.bySemanticsLabel('允许')), '壬的計畫');
      expect(tester.widget<MarkdownView>(_cardMarkdown).text, startsWith('## 修好登录'));
      expect(_cardText(tester).contains('**'), isFalse);
      await _shot(tester, 'b29-plan-$variant');
    }
    prefs.themeVariant = 'light';
  });
}
