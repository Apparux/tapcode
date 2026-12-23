// 文件預覽「下载」在實機 App 上的驗收（pages/session/files_panel.dart 與 platform/file_download_native.dart）：
// 預覽面板連另開的測試後端，按「下载」。
// - macOS：存進「下载」資料夾，檔名重複時照 Finder 加編號（第二次是「page 2.html」這類），內容跟專案裡的原檔一樣，提示
//   「已保存至 下载」；最後按一次「在访达中显示」（Finder 打開並選中那個檔）。測試結束時刪掉這兩個檔。
// - iOS 模擬器：下載到暫存後打開系統的分享面板（面板是原生的，Flutter 看不到）：測試等按鈕從「正在下载…」變回「下载」，期間
//   在 Mac 上截模擬器的圖、收起面板；收起後暫存已刪掉。
// 步驟：
// 1. 這台：測試後端（backend.mjs，PREVIEW_DIR、PREVIEW_PORT 另開，專案裡有 page.html），`tunnel.sh <Mac 的埠> <後端的埠>`；
//    憑據寫成檔案傳過去（不印出來）。
// 2. Mac 上（工作目錄一律置於 `/private/var/tmp/tap-mac-<任務>/`，不得放在家目錄，驗完即刪除；副本的 bundle ID 先換掉：
//    macOS 是 macos/Runner/Configs/AppInfo.xcconfig，iOS 是 ios/Runner.xcodeproj）：
//    flutter test integration_test/file_download_test.dart -d macos|<模擬器 UDID> \
//      --dart-define=TAP_BACKEND=http://127.0.0.1:<Mac 的埠> --dart-define=TAP_TOKEN=$(cat <憑據檔>)
// 3. 截圖在暫存資料夾的 tap-shots/b53-*.png（macOS 是 $TMPDIR；iOS 在模擬器裡 App 的暫存資料夾）。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:tap_code/pages/session/files_panel.dart' show FilePreview;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show TapTextButton;

const _backend = String.fromEnvironment('TAP_BACKEND', defaultValue: 'http://127.0.0.1:18653');
const _token = String.fromEnvironment('TAP_TOKEN');

/// 測試後端的接口。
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
  debugPrint('截圖 ${_shots.path}/$name.png');
}

/// 一直推畫面，直到 [found] 找得到（最多 [seconds] 秒）。
Future<void> _until(WidgetTester tester, Finder found, {int seconds = 30}) async {
  for (var i = 0; i < seconds * 10; i++) {
    if (found.evaluate().isNotEmpty) return;
    await tester.pump(const Duration(milliseconds: 100));
  }
  fail('等不到 $found');
}

/// 一直推畫面，直到 [done]（最多 [seconds] 秒）。
Future<void> _wait(WidgetTester tester, bool Function() done, String what, {int seconds = 30}) async {
  for (var i = 0; i < seconds * 10; i++) {
    if (done()) return;
    final failure = find.textContaining('下载失败');
    if (failure.evaluate().isNotEmpty) fail('等「$what」時：${(failure.evaluate().first.widget as Text).data}');
    await tester.pump(const Duration(milliseconds: 100));
  }
  fail('等不到：$what');
}

Finder get _download => find.widgetWithText(TapTextButton, '下载');

Set<String> _names(Directory folder) => {for (final entry in folder.listSync()) entry.path.split('/').last};

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('文件預覽的「下载」', (tester) async {
    expect(_token, isNotEmpty, reason: '要給 --dart-define=TAP_TOKEN');
    final sessions = (await _api('GET', '/sessions'))! as List;
    final session =
        (sessions.cast<Map<String, dynamic>>().firstWhere((item) => item['agent'] == 'claude'))['id'] as String;
    // 專案裡原本的 page.html（照一般的預覽讀）。
    final link = (await _api('POST', '/sessions/$session/preview', {'path': 'page.html'}))! as Map;
    final original = (await http.get(Uri.parse('$_backend${link['url']}'))).bodyBytes;
    expect(original, isNotEmpty);

    final space = ServerSpace(Server(id: 'b53', name: '测试', address: _backend, token: _token));
    await tester.pumpWidget(
      RepaintBoundary(
        key: _shotKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          builder: (context, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: Builder(
            builder: (context) => ColoredBox(
              color: TapTheme.colorsOf(context).bg,
              child: SafeArea(
                child: FilePreview(space: space, session: session, path: 'page.html'),
              ),
            ),
          ),
        ),
      ),
    );
    await _until(tester, _download);
    await _shot(tester, 'b53-preview');

    if (defaultTargetPlatform == TargetPlatform.macOS) {
      final downloads = (await getDownloadsDirectory())!;
      final before = _names(downloads);
      final added = <String>[];
      addTearDown(() {
        for (final name in added) {
          final file = File('${downloads.path}/$name');
          if (file.existsSync()) file.deleteSync();
        }
      });
      final saved = find.text('已保存至 下载');
      Set<String> fresh() => _names(downloads).difference({...before, ...added});
      for (var round = 0; round < 3; round++) {
        await tester.tap(_download);
        // 新的檔出現、按鈕變回「下载」、提示「已保存至 下载」。
        await _wait(
          tester,
          () => fresh().isNotEmpty && _download.evaluate().isNotEmpty && saved.evaluate().isNotEmpty,
          '存好',
        );
        final now = fresh();
        expect(now, hasLength(1), reason: '$now');
        added.add(now.single);
        // 沒有留下點開頭的暫存。
        expect(_names(downloads).where((name) => name.endsWith('.download')), isEmpty);
        await _shot(tester, 'b53-saved-$round');
        if (round == 2) break;
        // 等這一則提示收起，下一次才看得出是新的那一則。
        await _wait(tester, () => saved.evaluate().isEmpty, '提示收起', seconds: 15);
      }
      debugPrint('存出來的檔：$added');
      expect(added.first, matches(RegExp(r'^page( \d+)?\.html$')));
      for (final name in added.skip(1)) {
        expect(name, matches(RegExp(r'^page \d+\.html$')));
      }
      expect(added.toSet(), hasLength(3));
      for (final name in added) {
        expect(File('${downloads.path}/$name').readAsBytesSync(), original, reason: name);
      }
      // 「在访达中显示」：按最後那一則提示裡的那一顆（Finder 打開「下载」、選中那個檔）。
      await tester.tap(find.text('在访达中显示'));
      await _wait(tester, () => saved.evaluate().isEmpty, '按了之後提示收起', seconds: 15);
    } else {
      final temporary = await getTemporaryDirectory();
      final shares = Directory('${temporary.path}/tap-code-downloads');
      await tester.tap(_download);
      await tester.pump(const Duration(milliseconds: 200));
      debugPrint('分享面板應已打開，等候收起');
      // 面板收起之前按鈕是「正在下载…」。
      for (var i = 0; i < 1800; i++) {
        if (_download.evaluate().isNotEmpty) break;
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(_download, findsOneWidget, reason: '分享面板 3 分鐘內沒有收起');
      expect(find.textContaining('下载失败'), findsNothing);
      await _shot(tester, 'b53-after-share');
      expect(shares.existsSync() ? shares.listSync() : const <FileSystemEntity>[], isEmpty);
      debugPrint('分享面板已收起，暫存已刪除');
    }
    await tester.pumpWidget(const SizedBox());
    space.dispose();
  });
}
