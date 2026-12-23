// 主題能改的長度、字與動畫（設計變數裡型別是 length、font-weight、text-transform、duration、easing 的那幾個）：照主題包在根元素
// 上代換完的值（theme_look.dart 的 ThemeLook.valueOf）解成 App 用的數字；官方的「默认」照 tokens.dart 量的與 tokens.json 寫的。
// 對應網頁端 styles.css 的 :root（主題的值由 :root[data-theme] 蓋過去）與各元件 `border-radius: var(--radius-sm)`、
// `font-weight: var(--button-weight)`、`transition: … var(--ease)` 這類寫法。
//
// - 這幾個到處都在用（圓角約 400 處、緩動近 100 處），跟字體一樣不一處一處傳 context：[ThemeMetricsScope]（TapThemeScope 包在
//   最外層）換主題時換掉 [ThemeMetrics.current] 與 TapLengths.current，再讓底下每一個元件重建一次（fonts.dart 的 TapFontScope
//   也這樣做）。各處照舊寫 `TapSizes.radiusSm`、`tapEase`；字重、大小寫、字距用 [TapType]，動畫的時間用 [TapMotion]。
//   不要把讀到的值存在 static 或 const 裡（換主題時不會跟著換）。
// - 長度照 CSS 的 px；em、rem 照 16px 算（跟 themeCheck.ts 的 LENGTH_LIMITS 算法一樣：根元素與 body 的字級都是 16px，
//   `letter-spacing: 0.02em` 在 body 上算成 0.32px 再繼承下去）。有範圍的長度（焦點框、問候字級、引用內距、字距）與動畫時間的
//   上限（T-15）照 theme_check.dart 的範圍夾住：直接寫的值驗證時已經擋下，經 var() 引用來的照這裡夾。
// - 寫了自己 harness 的元素（會話欄的一列、分頁）只換顏色與陰影（ui/harness_theme.dart）：harness 那一組寫的長度、字重與動畫
//   照整個畫面那一層（現在的 harness），不分到一列一列。
import 'package:flutter/widgets.dart';

import '../logic/theme_check.dart' show tokenDurationLimits, tokenLengthLimits;
import 'theme_look.dart';
import 'token_specs.dart';
import 'tokens.dart';

/// `text-transform` 的四種寫法（`--button-transform`）。
enum TextCase {
  none,
  uppercase,
  lowercase,
  capitalize;

  /// 照 CSS 換掉 [text] 的大小寫：capitalize 是每個詞的第一個字母換成大寫（詞照空白分，中文不受影響）。
  String apply(String text) => switch (this) {
    TextCase.none => text,
    TextCase.uppercase => text.toUpperCase(),
    TextCase.lowercase => text.toLowerCase(),
    TextCase.capitalize => text.replaceAllMapped(
      RegExp(r'(^|\s)(\p{Ll})', unicode: true),
      (match) => '${match[1]}${match[2]!.toUpperCase()}',
    ),
  };
}

/// 主題能改的長度、字與動畫解出來的樣子（一個主題包的一套深淺一份）。
@immutable
class ThemeMetrics {
  const ThemeMetrics({
    required this.lengths,
    required this.buttonWeight,
    required this.headingWeight,
    required this.buttonCase,
    required this.ease,
    required this.fast,
    required this.normal,
    required this.panel,
  });

  /// 圓角、焦點框、問候字級、引用內距、字距（tokens.dart 的 TapLengths）。
  final TapLengths lengths;

  /// `--button-weight`：一般按鈕（`.button`）的字重。
  final FontWeight buttonWeight;

  /// `--heading-weight`：Markdown 的標題（`.md h1`–`h5`）的字重。
  final FontWeight headingWeight;

  /// `--button-transform`：一般按鈕的字的大小寫。
  final TextCase buttonCase;

  /// `--ease`
  final Curve ease;

  /// `--dur-fast`（上限 200ms）。
  final Duration fast;

  /// `--dur`（上限 400ms）。
  final Duration normal;

  /// `--dur-panel`（上限 600ms）。
  final Duration panel;

  /// 官方的「默认」：長度照 tokens.dart 量的，其他照 tokens.json 的寫法。
  static final official = _resolve(const {});

  static ThemeMetrics _current = official;

  /// 現在用的主題的（[ThemeMetricsScope] 換）。
  static ThemeMetrics get current => _current;

  /// 換掉現在用的（連同 TapLengths.current）；換了之後要讓畫面重建（[ThemeMetricsScope] 做）。
  @visibleForTesting
  static void use(ThemeMetrics metrics) {
    _current = metrics;
    TapLengths.current = metrics.lengths;
  }

  @override
  bool operator ==(Object other) =>
      other is ThemeMetrics &&
      other.lengths == lengths &&
      other.buttonWeight == buttonWeight &&
      other.headingWeight == headingWeight &&
      other.buttonCase == buttonCase &&
      sameCurve(other.ease, ease) &&
      other.fast == fast &&
      other.normal == normal &&
      other.panel == panel;

  @override
  int get hashCode => Object.hash(lengths, buttonWeight, headingWeight, buttonCase, fast, normal, panel);
}

/// 兩個緩動是不是同一條：Cubic 沒有比內容的相等，照四個控制點比。
bool sameCurve(Curve a, Curve b) =>
    identical(a, b) || (a is Cubic && b is Cubic && a.a == b.a && a.b == b.b && a.c == b.c && a.d == b.d);

/// 膠囊形（`border-radius: var(--radius-pill)`）：官方 999 畫出來跟 StadiumBorder 一樣，主題改小了就是圓角方塊。
ShapeBorder get pillShape => RoundedRectangleBorder(borderRadius: BorderRadius.circular(TapSizes.radiusPill));

/// 框裡面的圓角（CSS 的 padding box：外框的圓角減掉框寬，最小 0）：主題把圓角改成 0 時不會變成負的（RRect 不收負的圓角）。
double innerRadius(double radius, double border) => radius > border ? radius - border : 0;

/// 主題能改的字（各處照這裡讀，換主題時跟著換）。
abstract final class TapType {
  /// 一般按鈕的字重（`--button-weight`，官方 500）。
  static FontWeight get button => ThemeMetrics.current.buttonWeight;

  /// Markdown 標題的字重（`--heading-weight`，官方 600）。
  static FontWeight get heading => ThemeMetrics.current.headingWeight;

  /// 一般按鈕的字的大小寫（`--button-transform`，官方 none）。
  static TextCase get buttonCase => ThemeMetrics.current.buttonCase;

  /// 介面文字的字距（`--ui-letter-spacing`，官方 0）。
  static double get letterSpacing => TapSizes.uiLetterSpacing;
}

/// 主題能改的動畫（網頁端寫成 `var(--dur-panel) var(--ease)` 的那幾處；寫死毫秒數的照舊）。系統要求減少動態效果時各處照舊
/// 關掉動畫（MediaQuery.disableAnimationsOf），主題改不了。
abstract final class TapMotion {
  /// `--ease`（官方 cubic-bezier(0.22, 1, 0.36, 1)；各處的 `tapEase` 就是它）。
  static Curve get ease => ThemeMetrics.current.ease;

  /// `--dur-fast`（官方 150ms）：滑過、按下這類小東西的狀態變化。
  static Duration get fast => ThemeMetrics.current.fast;

  /// `--dur`（官方 200ms）：一般的出現。
  static Duration get normal => ThemeMetrics.current.normal;

  /// `--dur-panel`（官方 280ms）：整塊面板、抽屜的進出。
  static Duration get panel => ThemeMetrics.current.panel;
}

/// 主題包這一套深淺解出來的長度、字與動畫；官方的「默认」（[look] 是 null）是 [ThemeMetrics.official]。同一份樣子拿到同一份。
ThemeMetrics metricsOf(ThemeLook? look) {
  if (look == null) return ThemeMetrics.official;
  return _cache[look] ??= _resolve({for (final token in _tokens) token: look.valueOf(token)});
}

final _cache = Expando<ThemeMetrics>('ThemeMetrics');

/// 這裡解的設計變數：tokens.json 裡主題能改的 length、font-weight、text-transform、duration、easing。
final _tokens = [
  for (final MapEntry(:key, :value) in tokenSpecs.entries)
    if (value.themeable && const {'length', 'font-weight', 'text-transform', 'duration', 'easing'}.contains(value.type))
      key,
];

/// 照根元素上代換完的值解（沒有、無效、解不出來的照官方的；跟官方寫法一樣的直接用官方的數字）。
ThemeMetrics _resolve(Map<String, String?> values) {
  String? themed(String token) {
    final value = values[token]?.trim();
    if (value == null || value == tokenSpecs[token]?.light) return null;
    return value;
  }

  T pick<T>(String token, T? Function(String text) parse, T official) {
    final text = themed(token);
    return text == null ? official : parse(text) ?? official;
  }

  T officialOf<T>(String token, T? Function(String text) parse) => parse(tokenSpecs[token]!.light!) as T;

  double length(String token, double official) {
    final px = pick<double?>(token, cssLengthPx, null);
    if (px == null) return official;
    final limit = tokenLengthLimits[token];
    return limit == null ? px : px.clamp(limit.$1, limit.$2).toDouble();
  }

  Duration duration(String token) {
    final official = officialOf<Duration>(token, cssDuration);
    final value = pick<Duration>(token, cssDuration, official);
    final limit = tokenDurationLimits[token];
    return limit != null && value.inMicroseconds > limit * 1000 ? Duration(milliseconds: limit) : value;
  }

  const base = TapLengths.official;
  return ThemeMetrics(
    lengths: TapLengths(
      radiusXs: length('--radius-xs', base.radiusXs),
      radiusSm: length('--radius-sm', base.radiusSm),
      radiusMd: length('--radius-md', base.radiusMd),
      radiusLg: length('--radius-lg', base.radiusLg),
      radiusXl: length('--radius-xl', base.radiusXl),
      radiusPill: length('--radius-pill', base.radiusPill),
      focusRingWidth: length('--focus-ring-width', base.focusRingWidth),
      focusRingOffset: length('--focus-ring-offset', base.focusRingOffset),
      uiLetterSpacing: length('--ui-letter-spacing', base.uiLetterSpacing),
      greetingSize: length('--greeting-size', base.greetingSize),
      quotePad: length('--quote-pad', base.quotePad),
    ),
    buttonWeight: pick('--button-weight', cssFontWeight, officialOf('--button-weight', cssFontWeight)),
    headingWeight: pick('--heading-weight', cssFontWeight, officialOf('--heading-weight', cssFontWeight)),
    buttonCase: pick('--button-transform', cssTextCase, officialOf('--button-transform', cssTextCase)),
    ease: pick('--ease', cssEasing, officialOf('--ease', cssEasing)),
    fast: duration('--dur-fast'),
    normal: duration('--dur'),
    panel: duration('--dur-panel'),
  );
}

/// CSS 的長度換成 px：`0`、`<數字>px`；`rem`、`em` 照 16px 算。認不得是 null。
double? cssLengthPx(String text) {
  final match = RegExp(r'^([+-]?(?:\d+\.?\d*|\.\d+))(px|rem|em)?$').firstMatch(text.trim().toLowerCase());
  if (match == null) return null;
  final number = double.parse(match[1]!);
  return switch (match[2]) {
    null => number == 0 ? 0.0 : null,
    'px' => number,
    _ => number * 16,
  };
}

/// CSS 的字重：100 到 900 的整百（normal 是 400、bold 是 700）。打包的字型沒有的粗細由引擎挑最接近的。
FontWeight? cssFontWeight(String text) {
  final value = text.trim().toLowerCase();
  if (value == 'normal') return FontWeight.w400;
  if (value == 'bold') return FontWeight.w700;
  final match = RegExp(r'^([1-9])00$').firstMatch(value);
  return match == null ? null : FontWeight.values[int.parse(match[1]!) - 1];
}

/// CSS 的 text-transform（只收主題能寫的四種）。
TextCase? cssTextCase(String text) => switch (text.trim().toLowerCase()) {
  'none' => TextCase.none,
  'uppercase' => TextCase.uppercase,
  'lowercase' => TextCase.lowercase,
  'capitalize' => TextCase.capitalize,
  _ => null,
};

/// CSS 的時間：`<數字>ms`、`<數字>s`。
Duration? cssDuration(String text) {
  final match = RegExp(r'^(\d+\.?\d*|\.\d+)(ms|s)$').firstMatch(text.trim().toLowerCase());
  if (match == null) return null;
  final ms = double.parse(match[1]!) * (match[2] == 's' ? 1000 : 1);
  return Duration(microseconds: (ms * 1000).round());
}

/// CSS 的緩動：五個關鍵字與 `cubic-bezier(x1, y1, x2, y2)`（x 要在 0 到 1 之間，不然照 CSS 是無效的）。
Curve? cssEasing(String text) {
  final value = text.trim().toLowerCase();
  switch (value) {
    case 'linear':
      return Curves.linear;
    case 'ease':
      return const Cubic(0.25, 0.1, 0.25, 1);
    case 'ease-in':
      return const Cubic(0.42, 0, 1, 1);
    case 'ease-out':
      return const Cubic(0, 0, 0.58, 1);
    case 'ease-in-out':
      return const Cubic(0.42, 0, 0.58, 1);
  }
  final match = RegExp(r'^cubic-bezier\(([^)]*)\)$').firstMatch(value);
  if (match == null) return null;
  final numbers = [for (final part in match[1]!.split(',')) double.tryParse(part.trim())];
  if (numbers.length != 4 || numbers.contains(null)) return null;
  final [x1, y1, x2, y2] = [for (final number in numbers) number!];
  if (x1 < 0 || x1 > 1 || x2 < 0 || x2 > 1) return null;
  return Cubic(x1, y1, x2, y2);
}

/// 照主題換掉長度、字與動畫（TapThemeScope 包在最外層）：跟現在的不一樣時換掉 [ThemeMetrics.current]，讓底下已經建好的元件
/// 都重建一次（TapSizes.radiusSm、tapEase 這類到處都在讀，各處自己不會知道換了；這一次建置裡接著建，不會先畫出一格舊的）。
class ThemeMetricsScope extends StatefulWidget {
  const ThemeMetricsScope({super.key, required this.metrics, required this.child});

  final ThemeMetrics metrics;
  final Widget child;

  @override
  State<ThemeMetricsScope> createState() => _ThemeMetricsScopeState();
}

class _ThemeMetricsScopeState extends State<ThemeMetricsScope> {
  /// 最後一個建置的那一份（拆掉時只有它換回官方的：換掉整棵樹時新的先建、舊的後拆）。
  static _ThemeMetricsScopeState? _owner;
  bool _built = false;

  static void _dirty(Element element) {
    element.markNeedsBuild();
    element.visitChildren(_dirty);
  }

  @override
  void dispose() {
    // 元件測試一個接一個：拆掉時換回官方的，下一個測試不帶著上一個主題的圓角。
    if (identical(_owner, this)) {
      _owner = null;
      ThemeMetrics.use(ThemeMetrics.official);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _owner = this;
    if (ThemeMetrics.current != widget.metrics) {
      ThemeMetrics.use(widget.metrics);
      if (_built) (context as Element).visitChildren(_dirty);
    }
    _built = true;
    return widget.child;
  }
}
