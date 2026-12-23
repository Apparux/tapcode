// 配對時網路一直不穩、憑據已領到（lib/pages/login.dart 的 PairPhone、lib/state/servers.dart 的 Servers.pairing）在 macOS 版上的
// 驗收：真的 App（TapApp 的登入頁、記住的伺服器的存放）連另開的測試後端，中間隔著 app/tool/preview/flaky.mjs（打開「确认失败」
// 時，領到憑據之後確認它能用的請求一律斷線）。臨時簽名的 debug 版用不了鑰匙圈（-34018），進度跟記住的伺服器一樣改存在 App 的
// 資料夾：這裡的存放換成暫存資料夾裡的 tap-pairing-check/（鑰匙圈也換一個帳號名稱），不碰使用者真的記住的伺服器。
// 分兩次跑，第二次是新的程序，等於重新打開 App：
// 1. 這台：測試後端（backend.mjs，PREVIEW_DIR、PREVIEW_PORT 另開）、`node app/tool/preview/flaky.mjs <轉發的埠> <後端的埠>`、
//    `tunnel.sh <Mac 的埠> <轉發的埠>`；app/ 打包傳過去，憑據寫成檔案傳過去（不印出來）。
// 2. Mac 上：flutter test integration_test/pairing_resume_test.dart -d macos \
//      --dart-define=TAP_BACKEND=http://127.0.0.1:<Mac 的埠> --dart-define=TAP_TOKEN=$(cat <憑據檔>) --dart-define=TAP_PHASE=1
//    跑完再用 TAP_PHASE=2 跑一次。
// 3. 截圖在暫存資料夾的 tap-shots/pair-*.png 拿回來看：App 不用沙盒，`Directory.systemTemp`
//    是 Mac 上的 $TMPDIR（/var/folders/…/T/），不是 ~/Library/Containers 底下。看完刪掉 tap-pairing-check/（裡面有測試後端的憑據）。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/main.dart';
import 'package:tap_code/pages/login.dart';
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/platform/platform.dart' show LocalFile;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';

const _backend = String.fromEnvironment('TAP_BACKEND', defaultValue: 'http://127.0.0.1:18663');
const _token = String.fromEnvironment('TAP_TOKEN');
const _phase = int.fromEnvironment('TAP_PHASE', defaultValue: 1);

const _debug = MethodChannel('tap-code/debug');

const _keptNote = '网络一直不稳，凭据已领取；网络恢复后点击「重试」或重新打开此应用，将继续登录。';

/// 測試後端的接口（開配對、允許、看裝置）。
Future<Object?> _api(String method, String path, [Object? body]) async {
  final request = http.Request(method, Uri.parse('$_backend/api/v1$path'))
    ..headers['Authorization'] = 'Bearer $_token'
    ..headers['Content-Type'] = 'application/json';
  if (body != null) request.body = jsonEncode(body);
  final response = await http.Response.fromStream(await request.send());
  if (response.statusCode >= 400) throw StateError('$method $path：${response.statusCode} ${response.body}');
  return response.body.isEmpty ? null : jsonDecode(response.body);
}

/// 切換轉發：確認憑據的請求一律斷線（true）或照常（false）。
Future<void> _infoDown(bool down) async {
  final response = await http.post(Uri.parse('$_backend/__flaky/${down ? 'info-down' : 'up'}'));
  expect(response.statusCode, 200, reason: '要經 app/tool/preview/flaky.mjs 連到測試後端');
}

/// 暫存資料夾裡的一個檔（代替 App 資料夾裡記住的伺服器與配對進度）。
class _File implements LocalFile {
  _File(this.file);

  final File file;

  @override
  String? read() => file.existsSync() ? file.readAsStringSync() : null;

  @override
  void write(String text) {
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(text);
  }
}

final _folder = Directory('${Directory.systemTemp.path}/tap-pairing-check');

/// 這次驗收用的存放：鑰匙圈換一個帳號名稱，用不了時（臨時簽名）存在 [_folder]。
KeychainStore _store() => KeychainStore(
  storage: const FlutterSecureStorage(mOptions: MacOsOptions(accountName: 'tap-code-pairing-check')),
  open: (name) async => _File(File('${_folder.path}/$name')),
);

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

/// 等到條件成立（推畫面、讓真的網路請求走）；等不到就失敗。
Future<void> _until(WidgetTester tester, bool Function() ready, {required int seconds, required String what}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ready()) {
    if (DateTime.now().isAfter(end)) fail('等不到：$what');
    await tester.pump(const Duration(milliseconds: 200));
  }
}

bool _shown(Finder finder) => finder.evaluate().isNotEmpty;

Future<void> _click(WidgetTester tester, Finder finder) async {
  await tester.tap(finder.first, kind: PointerDeviceKind.mouse);
  await tester.pump(const Duration(milliseconds: 300));
}

/// 開一個配對（像已登入的電腦按「扫码登录新设备」）：傳回 ID 與短碼。
Future<(String, String)> _openPairing() async {
  final opened = (await _api('POST', '/pairings', {'by': '整合测试'}))! as Map;
  return (opened['id']! as String, opened['short']! as String);
}

/// 已登入的那一台允許：照 App 認領時報的名稱。
Future<void> _approve(String id) async {
  final status = (await _api('GET', '/pairings/$id'))! as Map;
  final name = ((status['claim'] as Map?)?['name'] as String?) ?? '整合测试';
  await _api('POST', '/pairings/$id/approve', {'name': name});
}

Future<int> _devices() async => ((await _api('GET', '/devices'))! as List).length;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Servers servers;
  late Workspace workspace;

  /// 「打開 App」：讀 [_store]，畫真的 TapApp（沒有記住的伺服器時是登入頁），再推 [settle] 的畫面。
  Future<void> open(WidgetTester tester, {Duration settle = const Duration(milliseconds: 500)}) async {
    await _debug.invokeMethod<void>('resize', {'width': 1280, 'height': 860});
    servers = Servers(_store());
    await servers.load();
    workspace = Workspace(servers);
    await tester.pumpWidget(
      RepaintBoundary(
        key: _shotKey,
        child: TapApp(servers: servers, workspace: workspace, prefs: Prefs.memory({'themeVariant': 'light'})),
      ),
    );
    await tester.pump(settle);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 300));
    workspace.dispose();
  }

  /// 在登入頁用配對碼登錄：填網址與短碼、按「配对」，等到核對數字。
  Future<void> pair(WidgetTester tester, String short) async {
    await _until(tester, () => _shown(find.text('用配对码登录')), seconds: 10, what: '登入頁');
    await _click(tester, find.text('用配对码登录'));
    await tester.enterText(find.byType(EditableText).at(0), _backend);
    await tester.pump();
    await _click(tester, find.byType(EditableText).at(1));
    await tester.enterText(find.byType(EditableText).at(1), short);
    await tester.pump();
    await _click(tester, find.bySemanticsLabel('配对'));
    await _until(tester, () => _shown(find.text('等待确认…')), seconds: 20, what: '核對數字');
  }

  /// 允許之後確認一直斷線：先「网络不稳，正在重试…」，兩分鐘後寫明領到了、可以「重试」或重新打開。
  Future<void> failConfirm(WidgetTester tester, String id, String prefix) async {
    await _infoDown(true);
    await _approve(id);
    await _until(tester, () => _shown(find.text('网络不稳，正在重试…')), seconds: 20, what: '正在重試');
    await _shot(tester, '$prefix-shaky');
    await _until(tester, () => _shown(find.text(_keptNote)), seconds: 170, what: '領到了、確認不了的說明');
    expect(find.bySemanticsLabel('重试'), findsOneWidget);
    await _shot(tester, '$prefix-kept');
  }

  setUpAll(() async {
    expect(_token, isNotEmpty, reason: '要給 --dart-define=TAP_TOKEN');
    if (_phase == 1) {
      if (_shots.existsSync()) _shots.deleteSync(recursive: true);
      if (_folder.existsSync()) _folder.deleteSync(recursive: true);
    }
  });

  if (_phase == 1) {
    testWidgets('確認時網路一直不穩：寫明憑據已領取、可以「重试」或重新打開；進度（含憑據）存在 App 的資料夾', (tester) async {
      await _infoDown(false);
      final (id, short) = await _openPairing();
      await open(tester);
      await _shot(tester, 'pair-1-login');
      await pair(tester, short);
      await _shot(tester, 'pair-2-check');
      await failConfirm(tester, id, 'pair-3');
      // 存在 App 的資料夾（臨時簽名用不了鑰匙圈），憑據在裡面，配對碼與網址照填的。
      final store = _store();
      final saved = await store.loadPairing();
      expect(store.inFile, isTrue);
      expect((saved?.address, saved?.code, saved?.credential?.token.isNotEmpty), (_backend, short, true));
      expect(File('${_folder.path}/pairing').readAsStringSync(), contains('"credential"'));
      // 不按「改用访问凭据登录」：留著給第二次（重新打開）接著登入。
      await close(tester);
    }, timeout: const Timeout(Duration(minutes: 8)));
  }

  if (_phase == 2) {
    testWidgets('重新打開 App：登入頁照存著的進度接著那一次，確認憑據、登入，不多一台裝置；進度清掉、記住了那一台', (tester) async {
      await _infoDown(false);
      final before = await _devices();
      final saved = await _store().loadPairing();
      expect(saved?.credential, isNotNull, reason: '先跑 TAP_PHASE=1');
      // 打開時讀到的就是這一份：登入頁照它接著那一次，做完就清掉，要在畫之前看（網路正常時不到半秒就做完）。
      final reading = Servers(_store());
      await reading.load();
      expect(reading.pairing?.code, saved!.code);
      reading.dispose();
      await open(tester, settle: Duration.zero);
      await _shot(tester, 'pair-4-resuming');
      await _until(tester, () => _shown(find.byType(WorkspacePage)), seconds: 30, what: '登入之後的工作區');
      // 用接著的那一份憑據連上事件連線（WebSocket 也經 flaky.mjs 轉過去）。會話畫面在視窗不在最前面時不連會話串流
      // （flutter test 開的視窗常常到不了最前面），截圖裡的會話照樣寫「正在连接会话…」，不算在這裡。
      await _until(tester, () => workspace.spaces.firstOrNull?.link == Link.online, seconds: 30, what: '事件連線連上');
      await tester.pump(const Duration(seconds: 1));
      await _shot(tester, 'pair-4-resumed');
      expect([for (final server in servers.list) server.token], [saved.credential!.token]);
      expect(await _devices(), before);
      expect(await _store().loadPairing(), isNull);
      expect([for (final server in await _store().load()) server.address], [_backend]);
      await close(tester);
    });

    testWidgets('「重试」：網路好了按「重试」用領到的那一份憑據登入', (tester) async {
      if (_folder.existsSync()) _folder.deleteSync(recursive: true);
      await _infoDown(false);
      final (id, short) = await _openPairing();
      await open(tester);
      await pair(tester, short);
      final before = await _devices();
      await failConfirm(tester, id, 'pair-5');
      await _infoDown(false);
      await _click(tester, find.bySemanticsLabel('重试'));
      await _until(tester, () => _shown(find.byType(WorkspacePage)), seconds: 30, what: '按「重试」之後的工作區');
      await _until(tester, () => workspace.spaces.firstOrNull?.link == Link.online, seconds: 30, what: '事件連線連上');
      await tester.pump(const Duration(seconds: 1));
      await _shot(tester, 'pair-6-retried');
      // 允許時多了一台（就是這一台），按「重试」沒有再多。
      expect(await _devices(), before + 1);
      expect(await _store().loadPairing(), isNull);
      await close(tester);
    }, timeout: const Timeout(Duration(minutes: 8)));

    testWidgets('網路正常的配對照舊：允許後直接登入，不留進度', (tester) async {
      if (_folder.existsSync()) _folder.deleteSync(recursive: true);
      await _infoDown(false);
      final (id, short) = await _openPairing();
      await open(tester);
      await pair(tester, short);
      await _approve(id);
      await _until(tester, () => _shown(find.byType(WorkspacePage)), seconds: 30, what: '允許之後的工作區');
      await _until(tester, () => workspace.spaces.firstOrNull?.link == Link.online, seconds: 30, what: '事件連線連上');
      await tester.pump(const Duration(seconds: 1));
      await _shot(tester, 'pair-7-normal');
      expect(await _store().loadPairing(), isNull);
      expect(find.byType(LoginPage), findsNothing);
      await close(tester);
    });
  }
}
