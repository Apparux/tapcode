// 主題自帶的字體與 `--sans`、`--mono`。網頁端：themeCheck.ts 照 theme.json 的 `fonts` 產生 @font-face
// （woff2、`font-display: swap`，從主題資料夾讀），設計變數 `--sans`、`--mono`（T-16：只能用系統字體或 `fonts` 宣告的字體，最後
// 接通用字體）交給瀏覽器照字體清單一個字一個字往後找。App 照同一份清單接成 TapFace（主要的字型加後備）：
// - 宣告的字體由 state/theme_font_loader.dart 向本機讀檔、用 FontLoader 登記：每個主題、雜湊、字族一個名字（[themeFamilyName]），
//   不會跟打包的字型、別的主題撞名。Flutter 3.47 在 iOS、macOS（CoreText）與網頁版（Skwasm、CanvasKit）都能直接載入 woff2，跟
//   解開的 TTF 一樣寬；Linux 的 flutter_tester（FreeType 沒有 brotli）載不了，測試用解開的 TTF。可變字型在這幾個
//   平台都照 fontWeight 自己換 wght 軸，不必另給 FontVariation。
// - 字體名稱照 [themeFaceOf] 一個一個接：主題宣告而且載好的照登記的名字；系統字（iOS、macOS 的原生版）照名字交給系統找，沒裝的由
//   引擎跳過，跟瀏覽器一樣；網頁版與其他平台用不到系統字，跳過。中文字體的名稱（"PingFang SC"、"Noto Sans CJK SC" 這類）接 App
//   現有的中文字型：原生版是系統的蘋方（官方「系统」那一套的中文也是它），其他平台是打包的思源黑體；宋體類的名稱接打包的思源宋體。
//   通用字體（sans-serif、system-ui、-apple-system、monospace、serif…）接官方那一套的字型（fonts.dart 的 faceFor）就停：系統字體
//   自己有完整的後備，CSS 裡寫在它後面的幾乎用不到。
// - 優先順序（照網頁端 fonts.ts 的 applyRootFont：選了字體寫在根元素的 style 上，蓋過主題的樣式）：「外观」的界面字体是「系统」時
//   照主題的 --sans，選了別的照選的；等宽字体是「系统等宽」時照主題的 --mono（手機預設是 Inconsolata，照它）。終端與阅读版一律照
//   選的等寬字體（網頁端的 xterm 直接用設定的字體，不看 --mono），見 fonts.dart 的 FontChoices.terminal。
// - 字還沒載好時照原本的字畫（font-display: swap），載好了 TapFontScope 換過去、整棵樹重建一次；讀不到、這個平台載不了的跳過那個
//   字族（跟瀏覽器載不到 @font-face 一樣），整份接不上時照原本的字。
import 'package:flutter/foundation.dart';

import 'css_value.dart';
import 'fonts.dart';
import 'theme_look.dart';
import 'token_specs.dart';

/// theme.json 的 `fonts` 裡的一個字體（網頁端 checkTheme 為它產生一個 @font-face）。
@immutable
class ThemeFontFace {
  const ThemeFontFace({required this.family, required this.src, this.weight = '400', this.italic = false});

  /// 字族名稱（CSS 的 font-family 照它找，不分大小寫）。
  final String family;

  /// 主題資料夾裡的檔（`fonts/…woff2`）。
  final String src;

  /// `font-weight`：一個（`400`）或可變字型的範圍（`100 900`）。字重怎麼挑交給引擎照字型自己的資料（宣告的跟字型一致時跟瀏覽器
  /// 一樣），這裡只照網頁端驗證。
  final String weight;

  /// `font-style: italic`。
  final bool italic;

  @override
  bool operator ==(Object other) =>
      other is ThemeFontFace &&
      other.family == family &&
      other.src == src &&
      other.weight == weight &&
      other.italic == italic;

  @override
  int get hashCode => Object.hash(family, src, weight, italic);
}

final _familyName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9 _-]{0,59}$');
final _fontSrc = RegExp(r'^fonts/[A-Za-z0-9][A-Za-z0-9._-]*\.woff2$');
final _fontWeight = RegExp(r'^[1-9]00( [1-9]00)?$');

/// theme.json 的 `fonts` 照網頁端 checkTheme 的 T-30 過濾（不合格的那一個不產生 @font-face；不是陣列、超過 8 個時整份不收）。
/// 檔案在不在由讀檔時判斷（網頁端套用時也不給檔案清單）。
List<ThemeFontFace> themeFontFaces(Object? manifest) {
  final fonts = manifest is Map ? manifest['fonts'] : null;
  if (fonts is! List || fonts.length > 8) return const [];
  final faces = <ThemeFontFace>[];
  for (final font in fonts) {
    if (font is! Map) continue;
    final family = font['family'] is String ? font['family'] as String : '';
    final src = font['src'] is String ? font['src'] as String : '';
    final weight = font['weight'] is String ? font['weight'] as String : '400';
    final license = font['license'];
    if (!_familyName.hasMatch(family) || !_fontSrc.hasMatch(src) || !_fontWeight.hasMatch(weight)) continue;
    if (license is! String || license.isEmpty) continue;
    faces.add(ThemeFontFace(family: family, src: src, weight: weight, italic: font['style'] == 'italic'));
  }
  return faces;
}

/// 主題字族登記的名字的開頭（[themeFamilyName]）。
const _themeFamilyPrefix = 'tap-theme:';

/// 主題字族在 App 裡登記的名字：照主題、雜湊（主題改了字體檔就是另一份；FontLoader 登記了就拿不掉）與字族分開。
String themeFamilyName(String theme, String hash, String family) {
  final version = hash.isEmpty ? '-' : (hash.length > 12 ? hash.substring(0, 12) : hash);
  return '$_themeFamilyPrefix$theme:$version:$family';
}

/// 這個字族是主題自帶的字體（[themeFamilyName] 登記的），不是打包的或系統的。
bool isThemeFamily(String family) => family.startsWith(_themeFamilyPrefix);

/// CSS 的字體清單拆成一個一個名稱：去掉引號；沒加引號的照 CSS 用一個空白接起來（`Times New Roman`）。認不得的那一段跳過。
List<String> cssFontNames(String value) {
  final names = <String>[];
  for (final part in splitCss(meaningful(parseCss(value)), ',')) {
    if (part.length == 1 && part.single is CssString) {
      final name = (part.single as CssString).value.trim();
      if (name.isNotEmpty) names.add(name);
      continue;
    }
    final words = <String>[];
    for (final node in part) {
      if (node is! CssWord) {
        words.clear();
        break;
      }
      words.add(node.value);
    }
    if (words.isNotEmpty) names.add(words.join(' '));
  }
  return names;
}

/// 通用字體（與瀏覽器當成系統字體的關鍵字）接官方的哪一套：fonts.dart 的 faceFor 的 id。
const _generics = {
  'sans-serif': 'system',
  'system-ui': 'system',
  'ui-sans-serif': 'system',
  '-apple-system': 'system',
  'blinkmacsystemfont': 'system',
  'cursive': 'system',
  'fantasy': 'system',
  'monospace': 'system-mono',
  'ui-monospace': 'system-mono',
  'serif': 'serif',
  'ui-serif': 'serif',
};

/// 中文黑體的名稱（小寫）：接 App 現有的中文字型。
const _cjkSans = {
  'pingfang sc',
  'pingfang tc',
  'pingfang hk',
  'hiragino sans gb',
  'hiragino sans',
  'heiti sc',
  'stheiti',
  'microsoft yahei',
  'microsoft jhenghei',
  'noto sans sc',
  'noto sans tc',
  'noto sans hk',
  'noto sans cjk sc',
  'noto sans cjk tc',
  'noto sans mono cjk sc',
  'source han sans sc',
  'source han sans cn',
  'source han sans',
  'wenquanyi micro hei',
  'simhei',
};

/// 中文宋體的名稱（小寫）：接打包的思源宋體。
const _cjkSerif = {
  'songti sc',
  'stsong',
  'simsun',
  'noto serif sc',
  'noto serif cjk sc',
  'source han serif sc',
  'source han serif cn',
  'source han serif',
};

/// 一個載好的主題字族：登記的名字，與有沒有真的斜體（宣告了 `style: italic` 的檔）。
@immutable
class ThemeFamily {
  const ThemeFamily(this.name, {this.italic = false});

  final String name;
  final bool italic;

  @override
  bool operator ==(Object other) => other is ThemeFamily && other.name == name && other.italic == italic;

  @override
  int get hashCode => Object.hash(name, italic);
}

/// 一個主題宣告的字體現在載到哪裡（state/theme_font_loader.dart 給）。相等只照載好的那幾個比：開始載入、載不成不算變了。
@immutable
class ThemeFontSet {
  const ThemeFontSet({this.ready = const {}, this.pending = const {}, this.declared = const {}});

  /// 載好的字族：CSS 名稱的小寫 → 登記的字族。
  final Map<String, ThemeFamily> ready;

  /// 還在載入的字族（小寫）。
  final Set<String> pending;

  /// 宣告了的字族（小寫；載不了的照 CSS 跳過）。
  final Set<String> declared;

  static const none = ThemeFontSet();

  @override
  bool operator ==(Object other) => other is ThemeFontSet && mapEquals(other.ready, ready);

  @override
  int get hashCode =>
      Object.hashAllUnordered([for (final MapEntry(:key, :value) in ready.entries) Object.hash(key, value)]);
}

/// 主題字體載到哪裡（state/theme_font_loader.dart 的 ThemeFontLoader；測試可以換一份）：有字族載好、載不成時通知。
abstract interface class ThemeFontStore implements Listenable {
  /// [request] 宣告的字體現在的樣子；還沒開始的這時開始載入。
  ThemeFontSet fontsOf(ThemeFontRequest request);
}

/// 套用的主題包要的字體（TapFontScope 照它換字）：宣告的字體與 `--sans`、`--mono` 在各套深淺代換完的值。
@immutable
class ThemeFontRequest {
  const ThemeFontRequest({
    required this.id,
    required this.hash,
    required this.store,
    this.faces = const [],
    this.sans = const {},
    this.mono = const {},
    this.variant = 'system',
  });

  /// 主題的 id 與檔案內容的雜湊（字體檔的網址帶著它）。
  final String id;
  final String hash;
  final ThemeFontStore store;

  /// 宣告的字體（[themeFontFaces] 過濾過的）。
  final List<ThemeFontFace> faces;

  /// `--sans`、`--mono` 在 light、dark 兩套代換完的值；跟官方一樣（主題沒改）的那一套不在裡面。
  final Map<String, String> sans;
  final Map<String, String> mono;

  /// 用的那一套深淺：light、dark，或 system（照系統）；只有一套的主題是那一套。
  final String variant;

  /// 要跟著系統的深淺換：用的是 system，而且兩套寫的不一樣。
  bool get followsSystem =>
      variant != 'light' && variant != 'dark' && (sans['light'] != sans['dark'] || mono['light'] != mono['dark']);

  /// 現在用的那一套（[systemDark] 是系統的深淺色）。
  String scheme({required bool systemDark}) => switch (variant) {
    'light' => 'light',
    'dark' => 'dark',
    _ => systemDark ? 'dark' : 'light',
  };
}

/// 主題包 [pack] 要的字體（[manifest] 是它的 theme.json，宣告的字體照它）：`--sans`、`--mono` 在它有的每一套深淺、現在的
/// [harness] 那一組裡代換完的值（跟官方一樣的不算，harness 那一組寫的照整個畫面那一層，跟第二步的長度一樣）。宣告了字體就要
/// （第五步 theme.css 的 font-family 用得到），都沒有時是 null。[variant] 是用的那一套深淺（只有一套的主題一律用那一套）。
ThemeFontRequest? themeFontRequest(
  ThemePack pack, {
  Object? manifest,
  required String variant,
  String? harness,
  required ThemeFontStore store,
}) {
  final faces = themeFontFaces(manifest);
  final sans = <String, String>{};
  final mono = <String, String>{};
  final schemes = pack.build.schemes;
  for (final scheme in schemes) {
    final look = pack.look(dark: scheme == 'dark', harness: harness);
    for (final (token, out) in [('--sans', sans), ('--mono', mono)]) {
      final value = look.valueOf(token);
      if (value != null && !_sameFonts(value, tokenSpecs[token]?.declared(dark: scheme == 'dark'))) out[scheme] = value;
    }
  }
  if (faces.isEmpty && sans.isEmpty && mono.isEmpty) return null;
  return ThemeFontRequest(
    id: pack.id,
    hash: pack.hash,
    store: store,
    faces: faces,
    sans: sans,
    mono: mono,
    variant: schemes.length == 1 ? schemes.single : variant,
  );
}

/// 兩份字體清單一樣（名稱照 CSS 不分大小寫，引號與空白不算）。
bool _sameFonts(String value, String? official) {
  if (official == null) return false;
  final names = [for (final name in cssFontNames(value)) name.toLowerCase()];
  final base = [for (final name in cssFontNames(official)) name.toLowerCase()];
  return listEquals(names, base);
}

/// 主題的一份字體清單（`--sans`、`--mono`；第五步 theme.css 的 font-family 也照它）在 App 裡怎麼畫：照 CSS 的順序接成主要的
/// 字型與後備（規則見檔案開頭）。[system] 是用得到系統字（iOS、macOS 的原生版）；[mono] 是等寬的位置（`--mono`：不加主題的字距，
/// 跟網頁端 `pre`、`code` 歸零一樣），跟字型本身是不是等寬無關。用到的主題字族還在載入時是 null（先照原本的字畫）。
TapFace? themeFaceOf(String fontFamily, ThemeFontSet fonts, {required bool system, bool mono = false}) {
  final families = <String>[];
  void add(String family) {
    if (!families.contains(family)) families.add(family);
  }

  // 主要的那一個有沒有真的斜體（沒有的話用的地方照直的畫，跟網頁端的 font-synthesis: none 一樣）。
  bool? italic;
  for (final name in cssFontNames(fontFamily)) {
    final key = name.toLowerCase();
    final own = fonts.ready[key];
    if (own != null) {
      italic ??= own.italic;
      add(own.name);
      continue;
    }
    if (fonts.pending.contains(key)) return null;
    // 宣告了、載不了：照瀏覽器跳過那個 @font-face（不去找同名的系統字）。
    if (fonts.declared.contains(key)) continue;
    final generic = _generics[key];
    if (generic != null) {
      final face = faceFor(generic, system: system, mono: generic == 'system-mono');
      if (families.isEmpty) {
        return TapFace(
          face.family,
          fallback: face.fallback,
          mono: mono,
          variable: face.variable,
          lineHeight: face.lineHeight,
          italic: face.italic,
        );
      }
      // 系統的「系统」字體在引擎裡沒有名字（TapFaces.appleSans）：後面不接，缺的字交給系統照語系補（跟 -apple-system 一樣）。
      if (face != TapFaces.appleSans) {
        add(face.family);
        face.fallback.forEach(add);
      }
      break;
    }
    if (_cjkSerif.contains(key)) {
      italic ??= false;
      add('NotoSerifSC');
    } else if (_cjkSans.contains(key)) {
      italic ??= false;
      add(
        system
            ? (defaultTargetPlatform == TargetPlatform.windows ? 'Microsoft YaHei UI' : 'PingFang SC')
            : 'NotoSansSC',
      );
    } else if (system) {
      // 系統字：照名字交給系統找（沒裝的引擎跳過）；系統的西文字體多半有斜體。
      italic ??= true;
      add(name);
    }
  }
  if (families.isEmpty) return null;
  return TapFace(families.first, fallback: families.sublist(1), mono: mono, italic: italic ?? false);
}
