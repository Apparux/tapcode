// 主題自帶的字體在原生版（macOS、iOS 模擬器）載得到（lib/state/theme_font_loader.dart；Linux 的 flutter_tester 載不了 woff2，
// test/theme_fonts_test.dart 用解開的 TTF）：用真的 App（TapApp、Workspace、本機的主題清單）選主題，woff2 經
// GET /themes/<id>/files/… 讀到、FontLoader 登記，量起來跟字型本身的寬度一樣，快取資料夾存下了檔，畫面存成截圖。
// 1. 這台另開測試後端（PREVIEW_DIR、PREVIEW_PORT 換掉，見 app/tool/preview/backend.mjs）；預設的主題資料夾裡就有構成
//    （kinetic-constructivism，宣告了三個字體、只在 theme.css 用）。要看介面與等寬字體換上：`TAP_CODE_THEMES_DIR` 指到另一份主題
//    資料夾（`default/` 裡放 themes/default 的主題，另放 kinetic-fonts：構成加上 --sans、--mono、拿掉 css，跟
//    test/theme_fonts_test.dart 的 fontsManifest 一樣）。`POST /api/v1/themes/<id>/install`，`tunnel.sh <Mac 的埠> <後端的埠>` 接到 Mac。
// 2. Mac 上另開一個資料夾放 app/，把 macos/Runner/Configs/AppInfo.xcconfig 的 PRODUCT_BUNDLE_IDENTIFIER 換成自己的（不碰使用者的
//    Tap-Code 客户端的沙盒資料夾）；iOS 用另建的模擬器（`xcrun simctl create`，驗完 `delete`）。
//      flutter test integration_test/theme_fonts_test.dart -d macos|<模擬器> --dart-define=TAP_BACKEND=http://127.0.0.1:<Mac 的埠> \
//        --dart-define=TAP_TOKEN=$(cat <憑據檔>) [--dart-define=TAP_THEME=kinetic-fonts]
// 3. 驗完刪掉資料夾、沙盒資料夾（~/Library/Containers/<自己的 ID> 這類）並用 lsregister -u 取消登記。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/main.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/sign_in.dart';
import 'package:tap_code/state/theme_files.dart';
import 'package:tap_code/state/theme_font_loader.dart';
import 'package:tap_code/state/themes.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/theme/theme_fonts.dart';

const _backend = String.fromEnvironment('TAP_BACKEND', defaultValue: 'http://127.0.0.1:18095');
const _token = String.fromEnvironment('TAP_TOKEN');
const _theme = String.fromEnvironment('TAP_THEME', defaultValue: 'kinetic-constructivism');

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
  debugPrint('截圖 $name：${_shots.path}/$name.png');
}

/// 一行字在某個字族裡的寬度（字級 100）。
double _width(String family, String text, {FontWeight weight = FontWeight.w400}) {
  final builder = ui.ParagraphBuilder(ui.ParagraphStyle())
    ..pushStyle(ui.TextStyle(fontFamily: family, fontSize: 100, fontWeight: weight))
    ..addText(text);
  final paragraph = builder.build()..layout(const ui.ParagraphConstraints(width: double.infinity));
  final width = paragraph.maxIntrinsicWidth;
  paragraph.dispose();
  return width;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('主題自帶的 woff2：讀到、登記、照字型本身的寬度畫，快取資料夾存下了檔', (tester) async {
    expect(_token, isNotEmpty, reason: '要給 --dart-define=TAP_TOKEN');
    final server = await signIn(_backend, _token, register: false, phone: false);
    final servers = Servers(MemoryStore([server]));
    await servers.load();
    final workspace = Workspace(servers);
    // 等寬字體選「系统等宽」：主題的 --mono 才用得上（手機預設的 Inconsolata 照它）。
    final prefs = Prefs.memory({
      'theme': _theme,
      'themeVariants': {_theme: 'light'},
      'monoFont': 'system-mono',
    });
    ThemeHost.shared.watch(workspace);
    await tester.pumpWidget(
      RepaintBoundary(
        key: _shotKey,
        child: TapApp(servers: servers, workspace: workspace, prefs: prefs),
      ),
    );
    final watch = Stopwatch()..start();
    var fonts = ThemeFontSet.none;
    for (var i = 0; i < 300; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      fonts = TapFontScope.current.themeFonts;
      if (fonts.ready.length == 2) break;
    }
    debugPrint('平台 ${Platform.operatingSystem} ${Platform.operatingSystemVersion}；${watch.elapsedMilliseconds} ms 載好');
    expect(fonts.ready.keys.toSet(), {'archivo', 'space mono'});
    final archivo = fonts.ready['archivo']!.name;
    final spaceMono = fonts.ready['space mono']!.name;
    expect((registeredFont(archivo), registeredFont(spaceMono)), (true, true));
    // 字型本身的寬度（fontTools 解開的 TTF 在 Linux 量的 1009.30、1083.10、1224.00；CoreText 差不到 0.1）。可變的 Archivo 照
    // fontWeight 換 wght 軸。
    expect(_width(archivo, 'Hamburgefonstiv 0123'), moreOrLessEquals(1009.3, epsilon: 0.5));
    expect(_width(archivo, 'Hamburgefonstiv 0123', weight: FontWeight.w700), moreOrLessEquals(1083.1, epsilon: 0.5));
    expect(_width(spaceMono, 'Hamburgefonstiv 0123'), moreOrLessEquals(1224, epsilon: 0.5));
    // kinetic-fonts 寫了 --sans、--mono：介面與等寬字體換成主題的；終端照設定的等寬字體。
    final request = themeFontsFor(prefs, ThemeHost.shared.list)!;
    if (request.sans.isNotEmpty) {
      expect(TapText.ui.family, archivo);
      expect(TapText.code.family, spaceMono);
      expect(TapFontScope.current.terminal.family, isNot(startsWith('tap-theme:')));
    }
    debugPrint('ui=${TapText.ui} ${TapText.ui.fallback} code=${TapText.code} ${TapText.code.fallback}');
    // 原生版另存一份在快取資料夾（下次打開 App 時 main.dart 的 preload 照它登記，第一格就是主題的字）。
    for (final face in request.faces) {
      final cached = await cachedThemeFile(request.id, request.hash, face.src);
      expect(cached?.length ?? 0, greaterThan(1000), reason: '快取裡要有 ${face.src}');
    }
    await tester.pump(const Duration(seconds: 1));
    await _shot(tester, 'theme-fonts-$_theme');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 300));
    workspace.dispose();
  });
}
