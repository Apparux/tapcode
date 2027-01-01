// 主題自帶字體與 --sans、--mono（lib/theme/theme_fonts.dart、lib/state/theme_font_loader.dart，接在 lib/theme/fonts.dart
// 的 TapFontScope）：
// - 解析：theme.json 的 fonts 照網頁端 checkTheme 的 T-30 過濾，CSS 的字體清單照順序接成 App 的字型（主題的字體、系統字、中文字體、
//   通用字體）。
// - 優先順序：設定選「系统」「系统等宽」時照主題的，選了別的照選的；終端與阅读版一律照設定的等寬字體。
// - 載入：向本機讀檔、登記；後端回錯誤的檔照 CSS 跳過、連不上的等重新連上再試、這個平台載不了的跳過；字還沒載好時照原本的字，
//   載好了整棵樹換一次。
// - 截圖：構成主題加上 --sans、--mono（kinetic-fonts；倉庫裡的構成只在 theme.css 用這些字體），手機的首頁、Markdown 的回覆與電腦的
//   會話畫面，淺色、深色。跟網頁端用 app/tool/spec/measure.mjs 量的同一個主題比字寬、行高。
// - 對話的 Markdown 照主題的第一個字體固定行高（網頁端的行框只照它算）：格式示例每一塊的位置與整則的高跟網頁端量的比；官方的字型、
//   有圖片的段落照舊不固定。
// 測試資料：test/fixtures/theme_fonts/ 是構成的三個 woff2 用 fontTools 解開的 TTF（只換格式，授權見
// themes/default/kinetic-constructivism/README.md，OFL-1.1）：Linux 的 flutter_tester 載不了 woff2。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/inspector.dart' show clearInspectorViews;
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/theme_font_loader.dart';
import 'package:tap_code/state/themes.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/theme/theme_fonts.dart';
import 'package:tap_code/ui/float_portal.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/pet.dart';
import 'package:tap_code/ui/theme_surface.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'login_test.dart' show phone, wrap;
import 'markdown_test.dart' show reply, sample, shot;
import 'new_draft_test.dart' as home show DraftApi, FakeWorkspace, draft, loader;
import 'reconnect_test.dart' show FakeApi;

final _fixture = jsonDecode(File('test/fixtures/theme_tokens.json').readAsStringSync()) as Map<String, dynamic>;

Map<String, dynamic> _manifest(String id) =>
    ((_fixture['themes'] as Map)[id] as Map)['manifest'] as Map<String, dynamic>;

ThemePack _pack(String id, [Map<String, dynamic>? manifest]) =>
    ThemePack(id: id, hash: 'test', build: checkTheme(id, manifest ?? _manifest(id)));

const _sans = "'Archivo', 'PingFang SC', 'Noto Sans CJK SC', sans-serif";
const _mono = "'Space Mono', ui-monospace, 'SF Mono', Menlo, monospace";

/// 構成主題加上 --sans、--mono（兩套深淺都寫），拿掉 theme.css（只看設計變數的效果）。量網頁端時測試後端另放一份同樣的主題
/// （themes 資料夾裡的 kinetic-fonts）。
Map<String, dynamic> fontsManifest() {
  final manifest = jsonDecode(jsonEncode(_manifest('kinetic-constructivism'))) as Map<String, dynamic>;
  manifest
    ..['id'] = 'kinetic-fonts'
    ..['name'] = '构成（字体）'
    ..remove('css');
  for (final scheme in ['light', 'dark']) {
    (((manifest['variants'] as Map)[scheme] as Map)['tokens'] as Map)
      ..['--sans'] = _sans
      ..['--mono'] = _mono;
  }
  return manifest;
}

final _fontsPack = _pack('kinetic-fonts', fontsManifest());

/// kinetic-fonts 要的字體（[hash] 分開各個測試登記的字族：同一個名字的 FontLoader 登記了拿不掉）。
ThemeFontRequest _request({String hash = 'test', String variant = 'light', ThemeFontStore? store}) => themeFontRequest(
  ThemePack(id: 'kinetic-fonts', hash: hash, build: _fontsPack.build),
  manifest: fontsManifest(),
  variant: variant,
  harness: 'claude',
  store: store ?? ThemeFontLoader.shared,
)!;

/// 字體檔：woff2 換成解開的 TTF（Linux 的 flutter_tester 載不了 woff2）。
Future<Uint8List> _ttf(String theme, String hash, String path) async =>
    File('test/fixtures/theme_fonts/${path.split('/').last.replaceAll('.woff2', '.ttf')}').readAsBytesSync();

/// 等 [request] 宣告的字族都載好或載不成（[until] 另給等到什麼時候；最多兩秒）。
Future<ThemeFontSet> _settle(ThemeFontRequest request, {bool Function(ThemeFontSet fonts)? until}) async {
  final done = until ?? (fonts) => fonts.pending.isEmpty;
  var fonts = ThemeFontLoader.shared.fontsOf(request);
  for (var tries = 0; tries < 200 && !done(fonts); tries++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    fonts = ThemeFontLoader.shared.fontsOf(request);
  }
  return fonts;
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

/// 不經伺服器的字體狀態（直接給載好的字族）。
class _Store extends ChangeNotifier implements ThemeFontStore {
  ThemeFontSet fonts = ThemeFontSet.none;

  @override
  ThemeFontSet fontsOf(ThemeFontRequest request) => fonts;

  void set(ThemeFontSet next) {
    fonts = next;
    notifyListeners();
  }
}

/// 建的時候讀 TapText 的元件：自己不知道字體換了，要靠 TapFontScope 讓它重建。
class _Reads extends StatelessWidget {
  const _Reads(this.seen);

  final List<(String, String)> seen;

  @override
  Widget build(BuildContext context) {
    seen.add((TapText.ui.family, TapText.code.family));
    return const SizedBox();
  }
}

final _session = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': 'Archivo 与 Space Mono',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  FakeApi get api => fake;
}

final _shot = GlobalKey();

/// 跟 lib/main.dart 一樣的外層：TapFontScope 包在 MaterialApp 外面（設定是「系统」「系统等宽」，照主題的 --sans、--mono），裡面是
/// 介面縮放、偏好、主題（kinetic-fonts 的 [brightness] 那一套）、最底層的 ThemeCanvas 與浮出層。
Widget _app(Widget home, Brightness brightness, {bool touch = true}) => TapFontScope(
  ui: 'system',
  mono: 'system-mono',
  chat: 'ui',
  system: false,
  theme: _request(variant: brightness.name),
  builder: (_) => MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(brightness: brightness, fontFamily: TapText.sansFamily, fontFamilyFallback: TapText.sansFallback),
    builder: (context, child) => UiScale(
      touch: touch,
      child: ViewPrefs(
        data: ViewPrefsData.defaults(touch: touch),
        child: TapThemeScope(
          brightness: brightness,
          pack: _fontsPack,
          harness: 'claude',
          child: RepaintBoundary(
            key: _shot,
            child: ThemeCanvas(child: FloatHost(child: child!)),
          ),
        ),
      ),
    ),
    home: home,
  ),
);

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  setUp(() {
    Pet.debugRandom = () => math.Random(1);
    clearDraftCaches();
    clearInspectorViews();
    ThemeHost.shared.reset();
  });
  tearDown(() {
    Pet.debugRandom = null;
    ThemeHost.shared.reset();
  });

  group('解析', () {
    test('theme.json 的 fonts：照網頁端 T-30 過濾（名稱、fonts/ 裡的 woff2、字重、授權）', () {
      expect(themeFontFaces(_manifest('kinetic-constructivism')), const [
        ThemeFontFace(family: 'Archivo', src: 'fonts/archivo-latin-wght-normal.woff2', weight: '100 900'),
        ThemeFontFace(family: 'Space Mono', src: 'fonts/space-mono-latin-400-normal.woff2'),
        ThemeFontFace(family: 'Space Mono', src: 'fonts/space-mono-latin-700-normal.woff2', weight: '700'),
      ]);
      Map<String, Object?> font(Map<String, Object?> more) => {
        'family': 'Paper Serif',
        'src': 'fonts/paper.woff2',
        'license': 'OFL-1.1',
        ...more,
      };
      expect(
        themeFontFaces({
          'fonts': [
            font({}),
            font({'family': 'Bad;Name'}),
            font({'src': 'assets/paper.woff2'}),
            font({'src': 'fonts/paper.ttf'}),
            font({'weight': '450'}),
            font({'weight': '400 700', 'style': 'italic'}),
            font({'license': ''}),
            'paper',
          ],
        }),
        const [
          ThemeFontFace(family: 'Paper Serif', src: 'fonts/paper.woff2'),
          ThemeFontFace(family: 'Paper Serif', src: 'fonts/paper.woff2', weight: '400 700', italic: true),
        ],
      );
      // 超過 8 個、不是陣列：整份不收（網頁端報 T-30，不產生 @font-face）。
      expect(
        themeFontFaces({
          'fonts': [for (var i = 0; i < 9; i++) font({})],
        }),
        isEmpty,
      );
      expect(themeFontFaces({'fonts': font({})}), isEmpty);
      expect(themeFontFaces(null), isEmpty);
    });

    test('字體清單：去掉引號，沒加引號的照 CSS 用一個空白接起來', () {
      expect(cssFontNames("'Archivo', \"PingFang SC\", Times   New Roman, -apple-system, sans-serif"), [
        'Archivo',
        'PingFang SC',
        'Times New Roman',
        '-apple-system',
        'sans-serif',
      ]);
      expect(cssFontNames(''), isEmpty);
    });

    test('登記的名字照主題、雜湊與字族分開', () {
      expect(themeFamilyName('kinetic', '0123456789abcdef', 'Space Mono'), 'tap-theme:kinetic:0123456789ab:Space Mono');
      expect(themeFamilyName('kinetic', '', 'Archivo'), 'tap-theme:kinetic:-:Archivo');
    });
  });

  group('字體清單接成 App 的字型', () {
    const archivo = ThemeFamily('tap-theme:t:x:Archivo');
    const spaceMono = ThemeFamily('tap-theme:t:x:Space Mono');
    const ready = ThemeFontSet(
      ready: {'archivo': archivo, 'space mono': spaceMono},
      declared: {'archivo', 'space mono'},
    );

    test('主題的字體在前，中文接 App 的中文字型，通用字體接官方的那一套', () {
      expect(themeFaceOf(_sans, ready, system: false), TapFace(archivo.name, fallback: const ['NotoSansSC', 'Inter']));
      // 原生版：中文是系統的蘋方；sans-serif 交給系統（系統字體在引擎裡沒有名字，缺的字由系統照語系補）。
      expect(themeFaceOf(_sans, ready, system: true), TapFace(archivo.name, fallback: const ['PingFang SC']));
      expect(
        themeFaceOf(_mono, ready, system: false, mono: true),
        TapFace(spaceMono.name, fallback: const ['Inconsolata', 'NotoSansSC'], mono: true),
      );
      expect(
        themeFaceOf(_mono, ready, system: true, mono: true),
        TapFace(spaceMono.name, fallback: const ['SF Mono', 'Menlo', 'PingFang SC'], mono: true),
      );
      // 字族的名稱不分大小寫（CSS 也是）。
      expect(themeFaceOf("'space mono', monospace", ready, system: false, mono: true)!.family, spaceMono.name);
    });

    test('還在載入時是 null（先照原本的字）；載不了的照 CSS 跳過；系統字只有原生版找得到', () {
      expect(
        themeFaceOf(_sans, const ThemeFontSet(pending: {'archivo'}, declared: {'archivo'}), system: false),
        isNull,
      );
      expect(
        themeFaceOf(_sans, const ThemeFontSet(declared: {'archivo'}), system: false),
        const TapFace('NotoSansSC', fallback: ['Inter']),
      );
      expect(
        themeFaceOf("'Georgia', serif", ThemeFontSet.none, system: false),
        const TapFace('NotoSerifSC', fallback: ['NotoSansSC']),
      );
      expect(
        themeFaceOf("'Georgia', 'Songti SC', serif", ThemeFontSet.none, system: true),
        const TapFace('Georgia', fallback: ['NotoSerifSC', 'NotoSansSC'], italic: true),
      );
    });

    test('只寫通用字體：跟官方那一套一樣', () {
      expect(themeFaceOf('system-ui, sans-serif', ThemeFontSet.none, system: false), TapFaces.inter);
      expect(themeFaceOf('-apple-system, sans-serif', ThemeFontSet.none, system: true), TapFaces.appleSans);
      expect(
        themeFaceOf('ui-monospace, monospace', ThemeFontSet.none, system: false, mono: true),
        TapFaces.inconsolata,
      );
      expect(themeFaceOf('ui-monospace, monospace', ThemeFontSet.none, system: true, mono: true), TapFaces.appleMono);
    });
  });

  group('優先順序（網頁端 fonts.ts 的 applyRootFont）', () {
    const face = TapFace('tap-theme:t:x:Archivo', fallback: ['NotoSansSC', 'Inter']);
    const code = TapFace('tap-theme:t:x:Space Mono', fallback: ['Inconsolata', 'NotoSansSC'], mono: true);

    test('介面字體：「系统」（宋體與認不得的 id 讀偏好時換成它）照主題的 --sans，選了別的照選的；對話「跟随界面」跟著介面', () {
      FontChoices pick(String ui, {String chat = 'ui'}) =>
          FontChoices.of(ui: ui, mono: 'inconsolata', chat: chat, system: false, themeSans: face, themeMono: code);
      expect([pick('system').ui, pick('system').chat, pick('serif').ui, pick('不认识').ui], [face, face, face, face]);
      expect(pick('geist').ui.family, 'Geist');
      expect(pick('geist').chat.family, 'Geist');
      expect(pick('system', chat: 'maple').chat.family, 'MapleMono');
    });

    test('等寬字體：「系统等宽」照主題的 --mono（手機預設的 Inconsolata 照它）；終端一律照設定的等寬字體', () {
      final desk = FontChoices.of(ui: 'system', mono: 'system-mono', chat: 'ui', system: false, themeMono: code);
      expect((desk.mono, desk.terminal), (code, TapFaces.inconsolata));
      final touch = FontChoices.of(ui: 'system', mono: 'inconsolata', chat: 'ui', system: false, themeMono: code);
      expect((touch.mono, touch.terminal), (TapFaces.inconsolata, TapFaces.inconsolata));
      final native = FontChoices.of(ui: 'system', mono: 'system-mono', chat: 'ui', system: true, themeMono: code);
      expect((native.mono, native.terminal), (code, TapFaces.appleMono));
    });

    test('沒有主題時跟以前一樣：終端就是等寬字體', () {
      final choices = FontChoices.of(ui: 'system', mono: 'jetbrains', chat: 'ui', system: false);
      expect(choices.terminal, choices.mono);
      expect(FontChoices.of(ui: 'system', mono: 'inconsolata', chat: 'ui', system: false), FontChoices.defaults);
      expect(FontChoices.defaults.terminal, TapFaces.inconsolata);
    });
  });

  group('主題包要的字體', () {
    final store = _Store();

    test('構成：宣告了三個字體、沒改 --sans、--mono（只在 theme.css 用；第五步也要先載好）', () {
      final request = themeFontRequest(
        _pack('kinetic-constructivism'),
        manifest: _manifest('kinetic-constructivism'),
        variant: 'system',
        store: store,
      )!;
      expect(request.faces, hasLength(3));
      expect(request.sans, isEmpty);
      expect(request.mono, isEmpty);
      expect(request.followsSystem, isFalse);
    });

    test('kinetic-fonts：兩套都寫了；跟官方一樣的寫法（引號、大小寫不同也算）不算主題改的', () {
      // 值是代換完的寫法（逗號前後不留空白）：照名稱比。
      final request = _request(store: store);
      expect(request.sans.keys, ['light', 'dark']);
      expect(
        [for (final value in request.sans.values) cssFontNames(value)],
        [cssFontNames(_sans), cssFontNames(_sans)],
      );
      expect(
        [for (final value in request.mono.values) cssFontNames(value)],
        [cssFontNames(_mono), cssFontNames(_mono)],
      );
      final official = _pack('probe', {
        'id': 'probe',
        'name': '量测',
        'version': '1.0.0',
        'apiVersion': 1,
        'license': 'MIT',
        'variants': {
          'light': {
            'tokens': {
              '--sans':
                  '-apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", "PingFang SC", "Hiragino Sans GB", '
                  '"Microsoft YaHei", "Noto Sans SC", "Noto Sans CJK SC", system-ui, sans-serif',
              '--bg': '#ffffff',
            },
          },
        },
      });
      expect(themeFontRequest(official, manifest: const {}, variant: 'light', store: store), isNull);
    });

    test('沒宣告字體也沒改字體的主題（claude）：不要', () {
      expect(themeFontRequest(_pack('claude'), manifest: _manifest('claude'), variant: 'light', store: store), isNull);
    });

    test('只有一套深淺：一律用那一套；兩套寫的不一樣、用的是 system 時跟著系統換', () {
      final darkOnly = _pack('probe', {
        'id': 'probe',
        'name': '量测',
        'version': '1.0.0',
        'apiVersion': 1,
        'license': 'MIT',
        'variants': {
          'dark': {
            'tokens': {'--mono': _mono},
          },
        },
      });
      final only = themeFontRequest(darkOnly, manifest: const {}, variant: 'light', store: store)!;
      expect(only.variant, 'dark');
      expect(only.mono.keys, ['dark']);
      expect(cssFontNames(only.mono['dark']!), ['Space Mono', 'ui-monospace', 'SF Mono', 'Menlo', 'monospace']);
      expect(only.scheme(systemDark: false), 'dark');
      final both = _pack('probe', {
        'id': 'probe',
        'name': '量测',
        'version': '1.0.0',
        'apiVersion': 1,
        'license': 'MIT',
        'variants': {
          'light': {
            'tokens': {'--sans': _sans},
          },
          'dark': {
            'tokens': {'--bg': '#000000'},
          },
        },
      });
      final system = themeFontRequest(both, manifest: const {}, variant: 'system', store: store)!;
      expect((system.followsSystem, system.scheme(systemDark: true), system.sans['dark']), (true, 'dark', null));
      expect(themeFontRequest(both, manifest: const {}, variant: 'light', store: store)!.followsSystem, isFalse);
    });
  });

  group('載入', () {
    tearDown(ThemeFontLoader.shared.debugReset);

    test('向本機讀宣告的字體、照字族一起登記成這個主題自己的字型；讀到之前算還在載入', () async {
      final reads = <String>[];
      ThemeFontLoader.debugRead = (theme, hash, path) {
        reads.add('$theme $hash $path');
        return _ttf(theme, hash, path);
      };
      final request = _request(hash: 'load1');
      expect(ThemeFontLoader.shared.fontsOf(request).pending, {'archivo', 'space mono'});
      final fonts = await _settle(request);
      expect(fonts.ready, {
        'archivo': const ThemeFamily('tap-theme:kinetic-fonts:load1:Archivo'),
        'space mono': const ThemeFamily('tap-theme:kinetic-fonts:load1:Space Mono'),
      });
      expect(reads, [
        'kinetic-fonts load1 fonts/archivo-latin-wght-normal.woff2',
        'kinetic-fonts load1 fonts/space-mono-latin-400-normal.woff2',
        'kinetic-fonts load1 fonts/space-mono-latin-700-normal.woff2',
      ]);
      // 登記的字型畫得出來：Space Mono 一字 0.612 em；可變的 Archivo 照 fontWeight 換 wght 軸（字重越重越寬），不必另給
      // FontVariation。
      expect(_width('tap-theme:kinetic-fonts:load1:Space Mono', 'Hello'), moreOrLessEquals(306, epsilon: 0.1));
      expect(
        _width('tap-theme:kinetic-fonts:load1:Archivo', 'Hamburgefonstiv 0123'),
        moreOrLessEquals(1009.3, epsilon: 0.1),
      );
      expect(
        _width('tap-theme:kinetic-fonts:load1:Archivo', 'Hamburgefonstiv 0123', weight: FontWeight.w700),
        moreOrLessEquals(1083.1, epsilon: 0.1),
      );
      // 同一份雜湊只讀一次。
      await _settle(request);
      expect(reads, hasLength(3));
    });

    test('後端回錯誤的檔照瀏覽器跳過；連不上的算還在載入，本機重新連上（主題清單更新）時再試', () async {
      var online = false;
      ThemeFontLoader.debugRead = (theme, hash, path) async {
        if (path.contains('700')) throw const ApiError('后端请求失败（404）', 404);
        if (!online && path.contains('archivo')) throw const ApiError.unreachable();
        return _ttf(theme, hash, path);
      };
      final request = _request(hash: 'load2');
      // Space Mono 少了 700 的檔照樣登記（照 400 畫）；Archivo 連不上，一直算還在載入（照原本的字）。
      var fonts = await _settle(request, until: (fonts) => fonts.ready.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      fonts = ThemeFontLoader.shared.fontsOf(request);
      expect(fonts.ready.keys, ['space mono']);
      expect(fonts.pending, {'archivo'});
      online = true;
      ThemeHost.shared.debugSet(null);
      fonts = await _settle(request);
      expect(fonts.ready.keys.toSet(), {'archivo', 'space mono'});
    });

    test('這個平台載不了的資料（壞掉的檔）：跳過那個字族，不再試', () async {
      var reads = 0;
      ThemeFontLoader.debugRead = (theme, hash, path) async {
        reads++;
        return Uint8List.fromList(List.filled(256, 7));
      };
      final request = _request(hash: 'load3');
      final fonts = await _settle(request);
      expect(fonts.ready, isEmpty);
      expect(fonts.pending, isEmpty);
      expect(fonts.declared, {'archivo', 'space mono'});
      // 整份接不上主題的字：--sans 照清單後面的（網頁版是思源黑體與 Inter）。
      expect(themeFaceOf(_sans, fonts, system: false), const TapFace('NotoSansSC', fallback: ['Inter']));
      ThemeHost.shared.debugSet(null);
      await _settle(request);
      expect(reads, 3);
    });

    test('沒登記的名字量起來跟引擎預設的字一樣寬：算「載不了」（Linux 的 flutter_tester 登記 woff2 就是這樣）', () {
      expect(registeredFont('tap-theme:none-registered'), isFalse);
    });
  });

  group('TapFontScope', () {
    tearDown(ThemeFontLoader.shared.debugReset);

    testWidgets('字還沒載好時照原本的字，載好了換成主題的、整棵樹重建一次；終端照設定的等寬字體', (tester) async {
      // 讀檔等著放行：先在真的時間裡開始載入（元件測試的假時間裡等不到 FontLoader；放行的 Completer 也要建在真的時間裡，
      // 不然 await 已完成的 future 時接續排在假時間的佇列），畫第一格時還沒載好。
      late Completer<void> gate;
      ThemeFontLoader.debugRead = (theme, hash, path) async {
        await gate.future;
        return _ttf(theme, hash, path);
      };
      final seen = <(String, String)>[];
      final reads = _Reads(seen);
      final request = _request(hash: 'scope1');
      await tester.runAsync(() async {
        gate = Completer<void>();
        ThemeFontLoader.shared.fontsOf(request);
      });
      Widget app() => TapFontScope(
        ui: 'system',
        mono: 'system-mono',
        chat: 'ui',
        system: false,
        theme: request,
        builder: (_) => Directionality(textDirection: TextDirection.ltr, child: reads),
      );
      await tester.pumpWidget(app());
      expect(seen.last, ('Inter', 'Inconsolata'));
      await tester.runAsync(() async {
        gate.complete();
        await _settle(request);
      });
      await tester.pump();
      expect(seen.last, ('tap-theme:kinetic-fonts:scope1:Archivo', 'tap-theme:kinetic-fonts:scope1:Space Mono'));
      expect(TapFontScope.current.terminal, TapFaces.inconsolata);
      expect(TapFontScope.current.themeFonts.ready.keys.toSet(), {'archivo', 'space mono'});
      // 第五步的 theme.css 照現在的主題字體找字。
      expect(
        TapText.themeFace("'Space Mono', monospace", mono: true)!.family,
        'tap-theme:kinetic-fonts:scope1:Space Mono',
      );
      // 沒有換字體的重建不會再整棵重建。
      final count = seen.length;
      await tester.pumpWidget(app());
      expect(seen.length, count);
      // 拿掉主題：換回原本的字。
      await tester.pumpWidget(
        TapFontScope(
          ui: 'system',
          mono: 'system-mono',
          chat: 'ui',
          system: false,
          builder: (_) => Directionality(textDirection: TextDirection.ltr, child: reads),
        ),
      );
      expect(seen.last, ('Inter', 'Inconsolata'));
      await tester.pumpWidget(const SizedBox());
      expect((TapText.ui, TapText.code), (TapFaces.inter, TapFaces.inconsolata));
    });

    testWidgets('設定選了別的字體：照選的，主題的字體不用', (tester) async {
      final store = _Store()
        ..fonts = const ThemeFontSet(
          ready: {
            'archivo': ThemeFamily('tap-theme:t:x:Archivo'),
            'space mono': ThemeFamily('tap-theme:t:x:Space Mono'),
          },
          declared: {'archivo', 'space mono'},
        );
      final seen = <(String, String)>[];
      await tester.pumpWidget(
        TapFontScope(
          ui: 'geist',
          mono: 'jetbrains',
          chat: 'ui',
          system: false,
          theme: _request(store: store),
          builder: (_) => Directionality(textDirection: TextDirection.ltr, child: _Reads(seen)),
        ),
      );
      await tester.pump();
      expect(seen.last, ('Geist', 'JetBrainsMono'));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('兩套深淺寫了不同的字體、用的是 system：跟著系統的深淺換', (tester) async {
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      final store = _Store()
        ..fonts = const ThemeFontSet(ready: {'archivo': ThemeFamily('tap-theme:t:x:Archivo')}, declared: {'archivo'});
      final request = ThemeFontRequest(
        id: 't',
        hash: 'x',
        store: store,
        sans: const {'light': _sans},
        variant: 'system',
      );
      final seen = <(String, String)>[];
      await tester.pumpWidget(
        TapFontScope(
          ui: 'system',
          mono: 'inconsolata',
          chat: 'ui',
          system: false,
          theme: request,
          builder: (_) => Directionality(textDirection: TextDirection.ltr, child: _Reads(seen)),
        ),
      );
      expect(seen.last.$1, 'tap-theme:t:x:Archivo');
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      await tester.pump();
      expect(seen.last.$1, 'Inter');
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      await tester.pump();
      expect(seen.last.$1, 'tap-theme:t:x:Archivo');
      // 字體狀態變了也再對一次：沒有 Archivo 時照清單後面的（網頁版是思源黑體）。
      store.set(ThemeFontSet.none);
      await tester.pump();
      expect(seen.last.$1, 'NotoSansSC');
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('kinetic-fonts（構成加上 --sans、--mono）：截圖與對話的行高', () {
    setUpAll(() async {
      home.loader = ZhTwLoader(read: () => File('assets/zhtw/zhtw.json').readAsString());
      await home.loader.load();
      ThemeFontLoader.debugRead = _ttf;
      final fonts = await _settle(_request());
      expect(fonts.ready.keys.toSet(), {'archivo', 'space mono'});
    });
    tearDownAll(ThemeFontLoader.shared.debugReset);

    for (final brightness in Brightness.values) {
      final name = brightness.name;
      testWidgets('手機：首頁（$name）', (tester) async {
        await phone(tester);
        await tester.pumpWidget(
          _app(home.draft(home.FakeWorkspace(api: home.DraftApi()), TextEditingController()), brightness),
        );
        await tester.pumpAndSettle();
        expect(TapText.ui.family, 'tap-theme:kinetic-fonts:test:Archivo');
        await expectLater(find.byKey(_shot), matchesGoldenFile('goldens/theme4_fonts_${name}_home.png'));
      });

      testWidgets('手機：Markdown 的回覆（$name）', (tester) async {
        await phone(tester);
        await tester.pumpWidget(_app(reply(sample, onFile: (_) {}, onLink: (_) {}), brightness));
        await tester.pumpAndSettle();
        expect(find.byType(MarkdownView), findsOneWidget);
        await expectLater(find.byKey(shot), matchesGoldenFile('goldens/theme4_fonts_${name}_markdown.png'));
      });

      testWidgets('電腦：會話畫面（$name）', (tester) async {
        await _desktop(tester);
        await tester.pumpWidget(
          _app(
            SessionScreen(
              session: _session,
              space: _Space(FakeApi()),
              now: 10,
              waiting: 0,
              visible: false,
              prefs: Prefs.memory(),
              onMenu: null,
              onMissing: (_) {},
            ),
            brightness,
            touch: false,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        await expectLater(find.byKey(_shot), matchesGoldenFile('goldens/theme4_fonts_${name}_desk.png'));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 11));
      });
    }

    /// Markdown 裡的每一段字（RichText），照畫的順序。
    List<RichText> paragraphs(WidgetTester tester) => tester
        .widgetList<RichText>(find.descendant(of: find.byType(MarkdownView), matching: find.byType(RichText)))
        .toList();

    /// 段落的字：拿掉行內程式碼、圖片的佔位與 WORD JOINER。
    String plain(RichText text) => text.text.toPlainText().replaceAll(RegExp('[\uFFFC\u2060]'), '').trimLeft();

    // 對話的 Markdown 照主題的第一個字體固定行高（lib/ui/markdown.dart 的 _Style.fixedLines）：網頁端的行框只照字體清單的第一個字型
    // （Archivo）算，後備的中文字型不會把行撐高。以前中英混排、只有中文的行 App 是 24（14px、行高 1.6），網頁端 22.4，整則 1207 對
    // 1153.3。網頁端的數字是 measure.mjs 的 markdown 情境量的（PREFS 選 kinetic-fonts，手機淺色）：每一塊的
    // 上緣離回覆的上緣多遠、整則多高。
    testWidgets('Markdown 的回覆：每一行照 Archivo 固定行高，各段的位置與整則的高跟網頁端一樣', (tester) async {
      await phone(tester);
      await tester.pumpWidget(_app(reply(sample, onFile: (_) {}, onLink: (_) {}), Brightness.light));
      await tester.pumpAndSettle();
      final view = tester.getRect(find.byType(MarkdownView));
      final all = paragraphs(tester);
      // 實測整則 1153.82（以前 1207.04）；每一塊的上緣跟網頁端差不到 0.6（越往下差得多一點）。
      double top(String start) =>
          tester.getTopLeft(find.byWidget(all.firstWhere((text) => plain(text).startsWith(start)))).dy - view.top;
      const web = {
        '格式示例': 0.0,
        '这是一段正文': 31.5,
        '文件与链接': 93.6,
        '入口在': 122.0,
        'process.env': 170.9,
        '文档见': 197.5,
        '计划写在': 224.1,
        '第二层的圆点': 246.5,
        '第三层的圆点': 268.9,
        '发布步骤': 306.6,
        '拉取最新代码': 331.8,
        '安装依赖': 358.4,
        '先清除缓存': 380.8,
        '再执行': 407.4,
        '运行测试': 439.6,
        '归档': 678.8,
        '引用': 716.6,
        // 引用塊增加上下 6px 暖底內距、表格採圓角橫線卡片並禁止短表頭折行，此處起位移相應調整。
        '引用的文字': 748.2,
        '代码': 792.0,
        '最后一段': 1132.8,
      };
      for (final MapEntry(key: start, value: expected) in web.entries) {
        expect(top(start), moreOrLessEquals(expected, epsilon: 1), reason: start);
      }
      expect(view.height, moreOrLessEquals(1155.2, epsilon: 1));
      // 段落都固定行高（沒有圖片、公式）。
      expect(all.where((text) => text.strutStyle?.forceStrutHeight != true).map(plain), isEmpty);
    });

    testWidgets('行內圖片佔位（檔案預覽或表格格內）與官方的字型照舊不固定行高；對話段落圖片拆成獨立行後文字維持固定行高', (tester) async {
      await phone(tester);
      // 檔案預覽保留行內圖片佔位：固定行高時不會把那一行撐高、會蓋到上下行，那一段維持 looseStrut（forceStrutHeight == null）；
      // 對話模式下圖片已拆為獨立行，前後文字段落不含行內圖片佔位，照主題字體固定行高。
      await tester.pumpWidget(_app(reply('中文 Archivo 混排的一段\n\n对话拆图 ![图](missing.png) 的一段'), Brightness.light));
      await tester.pumpAndSettle();
      bool? forced(String start) =>
          paragraphs(tester).firstWhere((text) => plain(text).startsWith(start)).strutStyle?.forceStrutHeight;
      expect(forced('中文'), isTrue);
      expect(forced('对话拆图'), isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        _app(
          const SingleChildScrollView(child: MarkdownView('预览行内 ![图](missing.png) 的一段', richPreview: true)),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(forced('预览行内'), isNull);
      // 官方的字型（Inter 建置時照思源黑體調過上下高度，混排不會撐高）：strut 跟以前一模一樣。
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(wrap(reply('中文 Inter 混排的一段'), Brightness.light));
      await tester.pumpAndSettle();
      expect(forced('中文'), isNull);
    });
  });
}
