// 字體：設定「外观」選的介面、等寬與對話字體在 App 裡用哪幾套字型畫（網頁端 web/src/fonts.ts 的 FONTS 與 family）、
// 用到時才載入的字型（FontAssets，網頁端的 loadFont）、照設定換掉整個 App 的字（TapFontScope，網頁端的 applyRootFont）。
//
// - 打包的字型由 tool/fonts/build.py 產生：Inter、思源黑體與 Inconsolata 列在 pubspec.yaml 的 fonts（一開就能用），
//   其他的放 assets/fonts/extra/，選了才載入（Flutter 網頁版一開就下載 fonts 段的每一個檔）。西文字型沒有的字（中文）
//   接思源黑體的子集；宋體是思源宋體的子集，自己帶西文。
// - 「系统」「系统等宽」：iOS、macOS 的原生版用系統字（SF Pro 加蘋方；等寬是 SF Mono，沒裝時 Menlo，中文是蘋方）。
//   網頁版（畫在 canvas 上）與其他平台用不到系統字，照 Inter 與 Inconsolata 畫（說明照實寫，見 lib/logic/view_prefs.dart
//   的 fontNote）。
// - TapText.sans、TapText.mono 到處都在用：不一處一處傳 context，換字體時改掉 TapText 記的那一套，再讓整棵元件樹重建
//   一次（TapFontScope）。字型還沒載好時照舊用原來的那一套（網頁端也是載好才換），載好才換過去。
// - 主題包的 `--sans`、`--mono` 與它自帶的字體（theme_fonts.dart）：設定選的是「系统」「系统等宽」時照主題的，選了別的照選的
//   （網頁端選的字體寫在根元素的 style 上，蓋過主題）；終端照選的等寬字體（FontChoices.terminal）。
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'font_data.dart';
import 'theme_fonts.dart';
import 'tokens.dart' show TapSizes;

export 'font_data.dart' show MonoMetrics;

/// 一種字體在 App 裡怎麼畫：[family] 是主要的字型（西文），[fallback] 補它沒有的字（中文）。
@immutable
class TapFace {
  const TapFace(
    this.family, {
    this.fallback = const ['NotoSansSC'],
    this.mono = false,
    this.variable = false,
    this.lineHeight = 1,
    this.italic = false,
  });

  final String family;
  final List<String> fallback;

  /// 等寬字型（fonts.ts 的 kind 是 mono）。
  final bool mono;

  /// 可變字型（Inconsolata）：粗細另外給 FontVariation('wght', …)。其他的都打包成各個粗細的靜態檔。
  final bool variable;

  /// 終端的行高（fonts.ts 的 lineHeight：字身比較矮的 Inconsolata 是 1.1，其他是 1）。
  final double lineHeight;

  /// 有真的斜體：網頁端整頁 `font-synthesis: none`，字型沒有斜體時照直的畫，不合成斜的（命令的註解這類 `font-style: italic`）；
  /// Flutter 會自己合成，要斜體的地方先看這個。打包的字型只有直的，系統字（SF Pro、SF Mono、Menlo）有斜體。
  final bool italic;

  /// 等寬字型一格的量法（em）；系統的等寬字型是 null，用到時量（見 terminal_view.dart）。
  MonoMetrics? get metrics => monoMetrics[family];

  /// 有預設開著的連字（Fira Code、JetBrains Mono、Maple Mono）：終端裡關掉，一格一個字（網頁端的 xterm 一格一格畫）。
  bool get ligatures => ligatureFonts.contains(family);

  /// 主要的字型是主題自帶的字體（theme.json 的 `fonts`，theme_fonts.dart 的 themeFamilyName 登記的）：上下高度跟後備的
  /// 中文字型不一樣（打包的 Inter 建置時照思源黑體調過，見 tool/fonts/build.py 的 match_metrics），對話的 Markdown 照它固定
  /// 行高（ui/markdown.dart 的 `_Style.fixedLines`）。
  bool get fromTheme => isThemeFamily(family);

  /// 用這個字體寫字的樣式。網頁端的字級常有小數（12.5357px 這類），照量到的數字傳進來；[height] 是行高的像素。
  ///
  /// [letterSpacing] 沒給時照主題的字距（網頁端 body 的 `letter-spacing: var(--ui-letter-spacing)`，官方 0，往下繼承）：
  /// 等寬字不加（`pre`、`code`、`kbd`、`.xterm` 歸零）；按鈕、輸入框照瀏覽器不繼承（`letter-spacing: normal`），那幾個
  /// 元件自己給 0（[noSpacing]）。
  TextStyle style(
    double size, {
    double? height,
    FontWeight weight = FontWeight.w400,
    Color? color,
    double? letterSpacing,
  }) {
    final drawn = mono ? weight : boosted(weight, boost);
    final effectiveFallback =
        _androidSystemFallback(null) && fallback.contains('NotoSansSC') && !fallback.contains('sans-serif')
        ? <String>[...fallback, 'sans-serif']
        : fallback;
    return TextStyle(
      fontFamily: family,
      fontFamilyFallback: effectiveFallback,
      fontSize: size,
      height: height == null ? null : height / size,
      fontWeight: drawn,
      fontVariations: variable ? [FontVariation('wght', drawn.value.toDouble())] : null,
      color: color,
      letterSpacing: letterSpacing ?? (mono ? null : _themeSpacing),
    );
  }

  /// 介面與對話的文字加粗幾級（「外观 → 界面」的字重：标准 0、中等 1、较粗 2，每級 100）；等寬字不加，終端一格的寬度不變。
  /// TapFontScope 照設定換。
  static int boost = 0;

  /// [weight] 加粗 [steps] 級（每級 100，最粗 900）。
  static FontWeight boosted(FontWeight weight, int steps) {
    if (steps <= 0) return weight;
    final value = math.min(900, weight.value + steps * 100);
    return FontWeight.values.firstWhere((item) => item.value == value, orElse: () => FontWeight.w900);
  }

  /// 主題的字距：官方的 0 照舊不寫（樣式跟以前一模一樣）。
  static double? get _themeSpacing {
    final spacing = TapSizes.uiLetterSpacing;
    return spacing == 0 ? null : spacing;
  }

  @override
  bool operator ==(Object other) =>
      other is TapFace &&
      other.family == family &&
      listEquals(other.fallback, fallback) &&
      other.mono == mono &&
      other.variable == variable &&
      other.lineHeight == lineHeight &&
      other.italic == italic;

  @override
  int get hashCode => Object.hash(family, Object.hashAll(fallback), mono, variable, lineHeight, italic);

  @override
  String toString() => 'TapFace($family)';
}

/// 打包的字體與系統字（fonts.ts 的 FONTS，照 id）。
abstract final class TapFaces {
  /// 網頁端沒設定過時的介面字體是「系统」：用不到系統字的地方照 Inter（加思源黑體）畫。
  static const inter = TapFace('Inter');

  /// 手機的等寬字體（網頁端觸控時的預設），用不到系統等寬字的地方也照它畫。
  static const inconsolata = TapFace('Inconsolata', mono: true, variable: true, lineHeight: 1.1);

  /// iOS、macOS 的系統字：SF Pro 加蘋方。引擎只登記了 CupertinoSystemDisplay，CupertinoSystemText 這個名字找不到，
  /// 照順序找下去都找不到時才用系統預設的字（SF Pro，中文由系統照語系補成蘋方）；Flutter 自己的 iOS 字型設定
  /// （material/typography.dart）也是這樣寫。不能列後備字型：列了蘋方，它有英文字形，整段英文都會用蘋方畫
  /// （否則 iOS 上英文連字號會改用中文字體的寬度，與 Safari 的 SF Pro 不同）；列了打包的
  /// 思源黑體也一樣。
  static const appleSans = TapFace('CupertinoSystemText', fallback: [], italic: true);

  /// iOS、macOS 的系統等寬字：SF Mono 只有自己裝過才叫得到名字（系統內建的那一份 App 叫不到），沒有時是 Menlo。
  static const appleMono = TapFace('SF Mono', fallback: ['Menlo', 'PingFang SC'], mono: true, italic: true);

  /// Windows 的系統介面字：Segoe UI 為主，中文交給微軟雅黑 UI、表情符號交給 Segoe UI Emoji。
  static const windowsSans = TapFace('Segoe UI', fallback: ['Microsoft YaHei UI', 'Segoe UI Emoji'], italic: true);

  /// Windows 的系統等寬字：優先使用 Windows 11 內建的 Cascadia Mono，未安裝時退回 Consolas，中文交給微軟雅黑。
  static const windowsMono = TapFace(
    'Cascadia Mono',
    fallback: ['Consolas', 'Microsoft YaHei', 'Segoe UI Emoji'],
    mono: true,
    italic: true,
  );

  static const bundled = <String, TapFace>{
    'inter': inter,
    'geist': TapFace('Geist'),
    'plex-sans': TapFace('IBMPlexSans'),
    'serif': TapFace('NotoSerifSC'),
    'jetbrains': TapFace('JetBrainsMono', mono: true),
    'geist-mono': TapFace('GeistMono', mono: true),
    'fira': TapFace('FiraCode', mono: true),
    'plex-mono': TapFace('IBMPlexMono', mono: true),
    'maple': TapFace('MapleMono', mono: true),
    'inconsolata': inconsolata,
  };
}

/// 這個平台用得到系統字型嗎：iOS、macOS、Windows 的原生版（網頁版畫在 canvas 上，只用得到打包的字型）。
bool get systemFontsUsable =>
    systemFontsOverride ??
    (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows));

/// 測試用：不照平台決定用不用得到系統字型。測試環境裡沒有 SF Pro、蘋方（照 iOS 跑的元件測試會畫成測試字型、
/// 寬度全變），test/flutter_test_config.dart 設成 false，一律照打包的字型畫。
bool? systemFontsOverride;

/// Android 原生版在打包的思源黑體子集之外，補上系統通用後備字族 `sans-serif`（子集外的漢字與符號交由系統字型繪製）。
/// 測試環境（[systemFontsOverride] == false）維持純 `['NotoSansSC']`，避免基準截圖與字型快取雜湊變動。
bool _androidSystemFallback(TargetPlatform? platform) =>
    !kIsWeb && systemFontsOverride != false && (platform ?? defaultTargetPlatform) == TargetPlatform.android;

/// 字體 [id] 在 App 裡怎麼畫（[system]：用得到系統字型）。不認得的 id 照那一欄的預設：等寬的欄位（[mono]）是
/// Inconsolata，其他是 Inter（網頁端 loadPrefs 把不認得的換回預設）。
TapFace faceFor(String id, {required bool system, bool mono = false, TargetPlatform? platform}) {
  final target = platform ?? defaultTargetPlatform;
  final windows = target == TargetPlatform.windows;
  final base = switch (id) {
    'system' => system ? (windows ? TapFaces.windowsSans : TapFaces.appleSans) : TapFaces.inter,
    'system-mono' => system ? (windows ? TapFaces.windowsMono : TapFaces.appleMono) : TapFaces.inconsolata,
    _ => TapFaces.bundled[id] ?? (mono ? TapFaces.inconsolata : TapFaces.inter),
  };
  if (system &&
      !kIsWeb &&
      systemFontsOverride != false &&
      base.family != 'Inter' &&
      base.family != 'NotoSerifSC' &&
      base.fallback.contains('NotoSansSC')) {
    if (target == TargetPlatform.iOS || target == TargetPlatform.macOS) {
      return TapFace(
        base.family,
        fallback: [for (final item in base.fallback) item == 'NotoSansSC' ? 'PingFang SC' : item],
        mono: base.mono,
        variable: base.variable,
        lineHeight: base.lineHeight,
        italic: base.italic,
      );
    }
    if (windows) {
      final cjk = base.mono ? 'Microsoft YaHei' : 'Microsoft YaHei UI';
      return TapFace(
        base.family,
        fallback: [
          for (final item in base.fallback)
            if (item == 'NotoSansSC')
              ...[cjk, if (!base.fallback.contains('Segoe UI Emoji')) 'Segoe UI Emoji']
            else
              item,
        ],
        mono: base.mono,
        variable: base.variable,
        lineHeight: base.lineHeight,
        italic: base.italic,
      );
    }
  }
  if (_androidSystemFallback(platform) &&
      base.fallback.contains('NotoSansSC') &&
      !base.fallback.contains('sans-serif')) {
    return TapFace(
      base.family,
      fallback: [...base.fallback, 'sans-serif'],
      mono: base.mono,
      variable: base.variable,
      lineHeight: base.lineHeight,
      italic: base.italic,
    );
  }
  return base;
}

/// 等寬字型一格的量法（em）：打包的照 font_data.dart；系統的等寬字型（Apple 的 SF Mono／Menlo、Windows 的 Cascadia Mono／Consolas）沒有打包，照引擎排出來的量
/// 一次（字級 100 的 'W'：字寬與上下高度）。
MonoMetrics monoMetricsOf(TapFace face) =>
    face.metrics ??
    (_measured[face.family] ??= () {
      final builder = ui.ParagraphBuilder(ui.ParagraphStyle())
        ..pushStyle(ui.TextStyle(fontFamily: face.family, fontFamilyFallback: face.fallback, fontSize: 100))
        ..addText('W');
      final paragraph = builder.build()..layout(const ui.ParagraphConstraints(width: double.infinity));
      final line = paragraph.computeLineMetrics().first;
      final measured = (
        ascent: line.ascent / 100,
        descent: line.descent / 100,
        advance: paragraph.maxIntrinsicWidth / 100,
      );
      paragraph.dispose();
      return measured;
    }());

final _measured = <String, MonoMetrics>{};

/// 測試用：清掉量過的等寬字（理由同 ui/markdown.dart 的 clearMarkdownMetrics）。
@visibleForTesting
void clearMonoMetrics() => _measured.clear();

/// 設定選的字體各自怎麼畫：介面（[ui]，網頁端的 `--sans`）、等寬（[mono]，`--mono`：程式碼、命令、路徑）、對話（[chat]，
/// 「跟随界面」照介面）與終端（[terminal]：終端的格子與阅读版，網頁端 xterm 的 fontFamily）。
@immutable
class FontChoices {
  const FontChoices({
    required this.ui,
    required this.mono,
    required this.chat,
    TapFace? terminal,
    this.themeFonts = ThemeFontSet.none,
  }) : terminal = terminal ?? mono;

  /// 照設定存的 id（對話的「跟随界面」是 'ui'）。介面不能選宋體、等寬只能選等寬字體（網頁端 loadPrefs）。
  ///
  /// 用了主題包時（[themeSans]、[themeMono] 是它的 `--sans`、`--mono` 接成的字體，主題沒改的是 null）：網頁端 applyRootFont 只在
  /// 選了「系统」（宋體與認不得的 id 讀偏好時換成它）「系统等宽」時不在根元素寫 style，主題的值才用得上；選了別的照選的。終端一律照
  /// 設定的等寬字體。[themeFonts] 是主題宣告的字體載到哪裡（載好了整棵樹重建一次，第五步的 theme.css 也照它找字）。
  factory FontChoices.of({
    required String ui,
    required String mono,
    required String chat,
    required bool system,
    TapFace? themeSans,
    TapFace? themeMono,
    ThemeFontSet themeFonts = ThemeFontSet.none,
    bool web = kIsWeb,
    TargetPlatform? platform,
  }) {
    if (web) return FontChoices.defaults;
    var uiFace = faceFor(ui, system: system, platform: platform);
    if (ui == 'serif') uiFace = faceFor('system', system: system, platform: platform);
    var monoFace = faceFor(mono, system: system, mono: true, platform: platform);
    if (!monoFace.mono) monoFace = TapFaces.inconsolata;
    final terminal = monoFace;
    if (themeSans != null && (ui == 'serif' || !TapFaces.bundled.containsKey(ui))) uiFace = themeSans;
    if (themeMono != null && mono == 'system-mono') monoFace = themeMono;
    return FontChoices(
      ui: uiFace,
      mono: monoFace,
      chat: chat == 'ui' ? uiFace : faceFor(chat, system: system, platform: platform),
      terminal: terminal,
      themeFonts: themeFonts,
    );
  }

  static const defaults = FontChoices(ui: TapFaces.inter, mono: TapFaces.inconsolata, chat: TapFaces.inter);

  final TapFace ui;
  final TapFace mono;
  final TapFace chat;
  final TapFace terminal;

  /// 主題宣告的字體載到哪裡（官方的「默认」是 [ThemeFontSet.none]）。
  final ThemeFontSet themeFonts;

  /// 要載好的字型：主要的與後備（主題的清單可能接打包的思源宋體）；打包在 pubspec.yaml 裡的、系統的一開始就能用。
  Set<String> get families => {
    for (final face in [ui, mono, chat, terminal]) ...[face.family, ...face.fallback],
  };

  @override
  bool operator ==(Object other) =>
      other is FontChoices &&
      other.ui == ui &&
      other.mono == mono &&
      other.chat == chat &&
      other.terminal == terminal &&
      other.themeFonts == themeFonts;

  @override
  int get hashCode => Object.hash(ui, mono, chat, terminal, themeFonts);
}

/// 用到時才載入的字型（assets/fonts/extra/）：同一套只載一次；失敗也算載好（照後備的字畫，網頁端也是）。
abstract final class FontAssets {
  static final _loading = <String, Future<void>>{};
  static final _ready = <String>{};

  /// 這一套能用了嗎：pubspec.yaml 裡的、系統的一開始就能用。
  static bool ready(String family) => !lazyFonts.containsKey(family) || _ready.contains(family);

  static Future<void> load(String family) {
    if (kIsWeb) return SynchronousFuture(null);
    if (ready(family)) return SynchronousFuture(null);
    return _loading[family] ??= () async {
      final loader = FontLoader(family);
      for (final file in lazyFonts[family]!) {
        loader.addFont(rootBundle.load('assets/fonts/extra/$file'));
      }
      try {
        await loader.load();
      } catch (_) {
        // 載不到（網頁版斷線這類）：照後備的字畫。
      }
      _ready.add(family);
    }();
  }

  static Future<void> loadAll(Iterable<String> families) => Future.wait([for (final family in families) load(family)]);
}

/// 往下傳現在畫的字體（設定換了、字型載好之後才換）。沒有包的地方（元件測試）是 TapText 現在記的那一套。
class TapFonts extends InheritedWidget {
  const TapFonts({super.key, required this.choices, required super.child});

  final FontChoices choices;

  static FontChoices of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TapFonts>()?.choices ??
      FontChoices(
        ui: TapFontScope.current.ui,
        mono: TapFontScope.current.mono,
        chat: TapFontScope.current.ui,
        terminal: TapFontScope.current.terminal,
        themeFonts: TapFontScope.current.themeFonts,
      );

  /// 有沒有包著（ChatText 沒有包時照偏好的 id 自己挑）。
  static FontChoices? maybeOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<TapFonts>()?.choices;

  @override
  bool updateShouldNotify(TapFonts old) => old.choices != choices;
}

/// 照設定的字體換掉整個 App 的字（main.dart 包在 MaterialApp 外面，[builder] 每次換了字體都重新建）：要的字型先載好，
/// 再換掉 TapText 記的那一套、讓底下每一個元件重建一次（TapText.sans 這類到處都在用，各處自己不會知道換了）。用了主題包時
/// 照 [theme] 換介面與等寬字體（theme_fonts.dart）：主題的字體還沒載好時照原本的字，載好了才換（網頁端的 font-display: swap）。
class TapFontScope extends StatefulWidget {
  const TapFontScope({
    super.key,
    required this.ui,
    required this.mono,
    required this.chat,
    required this.builder,
    this.weight = 'regular',
    this.system,
    this.theme,
  });

  /// 設定存的字體 id（fonts.ts 的 FontId；對話的「跟随界面」是 'ui'）。
  final String ui;
  final String mono;
  final String chat;

  /// 介面與對話文字的字重（'regular'、'medium'、'bold'，見 [TapFace.boost]）。
  final String weight;

  /// 字重 → 加粗幾級。
  static int boostOf(String weight) => switch (weight) {
    'medium' => 1,
    'bold' => 2,
    _ => 0,
  };

  final WidgetBuilder builder;

  /// 測試用：指定用不用得到系統字型（沒給時照平台）。
  final bool? system;

  /// 套用的主題包要的字體（`--sans`、`--mono` 與它自帶的字體）；官方的「默认」、主題沒動到字體時是 null。
  final ThemeFontRequest? theme;

  /// TapText 現在畫的那一套（介面與等寬）。
  static FontChoices current = FontChoices.defaults;

  @override
  State<TapFontScope> createState() => _TapFontScopeState();
}

class _TapFontScopeState extends State<TapFontScope> with WidgetsBindingObserver {
  FontChoices _shown = TapFontScope.current;
  FontChoices? _applied;
  ThemeFontStore? _store;

  FontChoices get _wanted {
    if (kIsWeb) return FontChoices.defaults;
    final system = widget.system ?? systemFontsUsable;
    final theme = widget.theme;
    if (theme == null) return FontChoices.of(ui: widget.ui, mono: widget.mono, chat: widget.chat, system: system);
    final fonts = theme.store.fontsOf(theme);
    final dark = WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark;
    final scheme = theme.scheme(systemDark: dark);
    TapFace? face(String? css, {bool mono = false}) =>
        css == null ? null : themeFaceOf(css, fonts, system: system, mono: mono);
    return FontChoices.of(
      ui: widget.ui,
      mono: widget.mono,
      chat: widget.chat,
      system: system,
      themeSans: face(theme.sans[scheme]),
      themeMono: face(theme.mono[scheme], mono: true),
      themeFonts: fonts,
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listen();
    _sync();
  }

  @override
  void didUpdateWidget(TapFontScope old) {
    super.didUpdateWidget(old);
    _listen();
    _sync();
  }

  /// 主題的字體載好、載不成時再對一次。
  void _listen() {
    final store = kIsWeb ? null : widget.theme?.store;
    if (identical(store, _store)) return;
    _store?.removeListener(_changed);
    _store = store?..addListener(_changed);
  }

  void _changed() {
    if (mounted) _sync(rebuild: true);
  }

  /// 系統換了深淺色：主題的兩套寫了不一樣的字體時跟著換。
  @override
  void didChangePlatformBrightness() {
    if (widget.theme?.followsSystem ?? false) _changed();
  }

  /// 要的字型都能用了就直接換（這一次建置就換掉；不在建置裡的 [rebuild] 要重建）；還有沒載好的先照舊，載好了才換。
  void _sync({bool rebuild = false}) {
    final wanted = _wanted;
    if (wanted == _shown) return;
    if (wanted.families.every(FontAssets.ready)) {
      if (rebuild) {
        setState(() => _shown = wanted);
      } else {
        _shown = wanted;
      }
      return;
    }
    FontAssets.loadAll(wanted.families).then((_) {
      if (mounted && _wanted == wanted && _shown != wanted) setState(() => _shown = wanted);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _store?.removeListener(_changed);
    // 元件測試一個接一個：拆掉時換回預設，下一個測試不帶著上一個選的字體與字重。
    _use(FontChoices.defaults);
    TapFace.boost = 0;
    super.dispose();
  }

  static void _use(FontChoices choices) {
    TapFontScope.current = choices;
    TapText.use(ui: choices.ui, mono: choices.mono);
  }

  static void _dirty(Element element) {
    element.markNeedsBuild();
    element.visitChildren(_dirty);
  }

  /// 上一次套用的字重（null：還沒建置過）。
  int? _boost;

  @override
  Widget build(BuildContext context) {
    final boost = TapFontScope.boostOf(widget.weight);
    var dirty = false;
    if (_applied != _shown) {
      final first = _applied == null;
      _applied = _shown;
      if (TapFontScope.current != _shown) {
        _use(_shown);
        dirty = !first;
      }
    }
    if (_boost != boost) {
      dirty = dirty || (_boost != null && TapFace.boost != boost);
      _boost = boost;
      TapFace.boost = boost;
    }
    // 底下已經建好的元件都用著舊的字：每一個都重建一次（這一次建置裡接著建，不會先畫出一格舊的字）。
    if (dirty) (context as Element).visitChildren(_dirty);
    return TapFonts(
      choices: _shown,
      child: Builder(builder: widget.builder),
    );
  }
}

/// 不經 [TapFace.style]、自己寫 `fontWeight` 的字（`copyWith(fontWeight: …)`、行內的 TextSpan）照字重設定加粗，
/// 跟底下的字一起變粗，粗體與正文仍差得出來。
FontWeight tapWeight(FontWeight weight) => TapFace.boosted(weight, TapFace.boost);

/// 按鈕、輸入框裡的字（網頁端的 button、input、textarea 照瀏覽器是 `letter-spacing: normal`，不繼承主題的字距）：
/// 給 TapText.sans 的 letterSpacing。主題沒有字距時是 null（樣式跟以前一模一樣：SkParagraph 照 letterSpacing 有沒有寫
/// 排字，寫了 0 的字形位置會略有差異）。
double? get noSpacing => TapSizes.uiLetterSpacing == 0 ? null : 0;

/// 字的樣式。網頁端的字級常有小數（12.5357px 這類，介面縮放算出來的），照量到的數字傳進來。
abstract final class TapText {
  static TapFace _ui = TapFaces.inter;
  static TapFace _mono = TapFaces.inconsolata;

  /// 介面字體（設定「外观」的界面字体，網頁端的 `--sans`）與等寬字體（等宽字体，`--mono`）：TapFontScope 照設定換。
  static TapFace get ui => _ui;
  static TapFace get code => _mono;

  /// 換字體（TapFontScope 用；換了之後要讓畫面重建）。
  static void use({required TapFace ui, required TapFace mono}) {
    _ui = ui;
    _mono = mono;
  }

  /// 內文字的字型：預設是打包的 Inter（西文）與思源黑體的常用字子集（中文），由 tool/fonts/build.py 產生。子集外的字：
  /// 網頁版經後端代下載的後備字型，App 交給系統。
  static String get sansFamily => _ui.family;
  static List<String> get sansFallback => _ui.fallback;

  /// 內文字（網頁端的 `--sans`）。
  static TextStyle sans(
    double size, {
    double? height,
    FontWeight weight = FontWeight.w400,
    Color? color,
    double? letterSpacing,
  }) => _ui.style(size, height: height, weight: weight, color: color, letterSpacing: letterSpacing);

  /// 等寬字（網頁端的 `--mono`）。可變字型（Inconsolata）的粗細另外給 wght。
  static TextStyle mono(double size, {double? height, FontWeight weight = FontWeight.w400, Color? color}) =>
      _mono.style(size, height: height, weight: weight, color: color);

  /// 主題寫的一份字體清單（theme.css 的 `font-family` 這類）照現在套用的主題字體接成的字體（theme_fonts.dart 的 themeFaceOf；
  /// [mono] 是等寬的位置）。用到的主題字體還在載入、或一個都接不上時是 null，照原本的字畫；載好時 TapFontScope 讓整棵樹重建。
  static TapFace? themeFace(String fontFamily, {bool mono = false}) =>
      kIsWeb ? null : themeFaceOf(fontFamily, TapFontScope.current.themeFonts, system: systemFontsUsable, mono: mono);
}
