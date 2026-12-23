// 掛勾樣式的層疊（主題第五步）：照元件現在的狀態，從過濾好的 theme.css（theme_css.dart 的 ThemeSheet）找出選得到它的規則，
// 照 CSS 的權重與先後算出每個屬性最後的值。網頁端交給瀏覽器（選擇器改寫成核心的 class，見 scripts/theme-check/themeCheck.ts），
// App 沒有 DOM：每個對應掛勾的元件自己報上名稱、狀態與變化（[PartNode]），外層的掛勾由 ui/theme_part.dart 往下傳（子孫、
// 子元素組合子照它比）。
// - 主題的規則一律排在核心樣式之後、權重至少比核心的同一個元素多三級（:root[data-theme]、受保護畫面的排除），網頁端幾乎都
//   蓋得過核心：這裡算出來的值直接蓋掉元件原本的樣子。
// - 值裡的 var(--…) 照這個元素的自訂屬性代換：根元素的設計變數（theme_look.dart 代換好的），加上 theme.css 寫在外層掛勾與
//   這個元素上的自訂屬性（CSS 的自訂屬性往下繼承）。代換不了（引用了沒有的變數又沒有後備）的宣告不算。
// - 簡寫拆成各個分項（border、border-radius、background、outline、text-decoration），後寫的分項蓋過先寫的簡寫，跟 CSS 一樣。
// - `@media` 照 [MediaEnv]（滑鼠或觸控、系統要求減少動態效果、系統的深淺、視窗寬）；`@supports` 照 App 認得的屬性算。
// 算好的值是代換完的原文（[PartStyle]），要用的元件照自己的需要解成顏色、長度、陰影（解法在這裡，畫法在 ui/theme_part.dart）。
import 'package:flutter/animation.dart' show Cubic, Curve;
import 'package:flutter/foundation.dart' show immutable, listEquals, setEquals;
import 'package:flutter/painting.dart';

import 'css_value.dart';
import 'theme_css.dart';
import 'theme_sizes.dart' show TextCase, cssDuration, cssEasing, cssFontWeight, cssTextCase;

/// 畫面上的一個掛勾元素（網頁端寫了那個 class 的元素），或 Markdown、氣泡裡的一個標籤。
@immutable
class PartNode {
  const PartNode(
    this.part, {
    this.tag,
    this.states = const {},
    this.variants = const {},
    this.hover = false,
    this.active = false,
    this.focusVisible = false,
    this.disabled = false,
  });

  /// Markdown（`markdown`）或氣泡（`bubble-user`）裡的一個標籤（`a`、`code`、`pre`、`blockquote`…）。
  const PartNode.tag(String this.tag, {this.hover = false, this.active = false, this.focusVisible = false})
    : part = null,
      states = const {},
      variants = const {},
      disabled = false;

  /// 掛勾的名稱；Markdown、氣泡裡的標籤是 null（`.md pre` 這種既是掛勾 `code-block`、也是標籤 `pre` 的兩個都有）。
  final String? part;
  final String? tag;

  /// 狀態（`[data-state~="…"]`：`active`、`selected`、`focused`…）。
  final Set<String> states;

  /// 變化（`[data-variant="…"]`：按鈕的 `primary`、`small`…；一個按鈕可以同時是好幾種，網頁端是好幾個 class）。
  final Set<String> variants;
  final bool hover;
  final bool active;
  final bool focusVisible;
  final bool disabled;

  bool _pseudo(String name) => switch (name) {
    ':hover' => hover,
    ':active' => active,
    ':focus-visible' => focusVisible,
    ':disabled' => disabled,
    _ => false,
  };

  /// 比對選擇器的一段。
  bool matches(ThemeCompound compound) {
    if (compound.tag != null) {
      if (tag != compound.tag) return false;
    } else if (part == null || part != compound.part) {
      return false;
    }
    if (compound.state != null && !states.contains(compound.state)) return false;
    if (compound.variant != null && !variants.contains(compound.variant)) return false;
    for (final pseudo in compound.pseudos) {
      if (!_pseudo(pseudo)) return false;
    }
    for (final group in compound.negations) {
      for (final option in group) {
        final hit =
            (option.state == null || states.contains(option.state)) &&
            (option.variant == null || variants.contains(option.variant)) &&
            option.pseudos.every(_pseudo);
        if (hit) return false;
      }
    }
    return true;
  }

  PartNode copyWith({bool? hover, bool? active, bool? focusVisible, bool? disabled}) => PartNode(
    part,
    tag: tag,
    states: states,
    variants: variants,
    hover: hover ?? this.hover,
    active: active ?? this.active,
    focusVisible: focusVisible ?? this.focusVisible,
    disabled: disabled ?? this.disabled,
  );

  /// 索引的鍵（ThemeParts 照它找規則）：掛勾是名稱；標籤是「所屬的掛勾 標籤」。
  static List<String> _keys(List<PartNode> chain) {
    final last = chain.last;
    return [?last.part, if (last.tag != null) '${ThemeParts._partOf(chain.sublist(0, chain.length - 1))} ${last.tag}'];
  }

  @override
  bool operator ==(Object other) =>
      other is PartNode &&
      other.part == part &&
      other.tag == tag &&
      setEquals(other.states, states) &&
      setEquals(other.variants, variants) &&
      other.hover == hover &&
      other.active == active &&
      other.focusVisible == focusVisible &&
      other.disabled == disabled;

  @override
  int get hashCode => Object.hash(
    part,
    tag,
    Object.hashAllUnordered(states),
    Object.hashAllUnordered(variants),
    hover,
    active,
    focusVisible,
    disabled,
  );

  @override
  String toString() => [?part, ?tag].join('/');
}

/// 一份掛勾樣式在某一套深淺裡的樣子：算過的元素記著（同樣的元素、同樣的環境拿到同一份）。
class ThemeParts {
  ThemeParts(this.sheet, {required this.dark, required this.root}) {
    final scheme = dark ? 'dark' : 'light';
    for (final rule in sheet.rules) {
      if (rule.supports != null && !cssSupports(rule.supports!)) continue;
      for (final selector in rule.selectors) {
        if (selector.scheme != null && selector.scheme != scheme) continue;
        final subject = selector.subject;
        final key = subject.tag == null ? subject.part! : '${selector.subjectPart} ${subject.tag}';
        (_index[key] ??= []).add((rule, selector));
        if (selector.compounds.length > 1) _nested.add(key);
        if (rule.media != null) _media.add(key);
        if (subject.pseudos.isNotEmpty || subject.negations.any((group) => group.any((o) => o.pseudos.isNotEmpty))) {
          _pointer.add(key);
        }
      }
      if (rule.declarations.any((declaration) => declaration.property.startsWith('--'))) _custom = true;
    }
  }

  final ThemeSheet sheet;
  final bool dark;

  /// 根元素上代換好的設計變數（theme_look.dart 的 ThemeLook.valueOf）。
  final String? Function(String token) root;

  final _index = <String, List<(ThemeCssRule, ThemeSelector)>>{};
  final _nested = <String>{};
  final _media = <String>{};
  final _pointer = <String>{};
  var _custom = false;
  final _cache = <_Key, PartStyle>{};

  /// 有規則選得到這個掛勾（[tag] 是 Markdown、氣泡裡的標籤）；沒有的元件照原本的樣子，不必算。
  bool touches(String part, [String? tag]) => _index.containsKey(tag == null ? part : '$part $tag');

  /// 有規則選得到 [chain] 的最後一個元素（掛勾或標籤，`.md pre` 兩個都看）。
  bool touchesChain(List<PartNode> chain) => chain.isNotEmpty && PartNode._keys(chain).any(_index.containsKey);

  /// [chain] 最後一個元素的規則在 `@media` 裡。
  bool usesMediaChain(List<PartNode> chain) => chain.isNotEmpty && PartNode._keys(chain).any(_media.contains);

  /// 這個掛勾的規則看指標的狀態（:hover、:active、:focus-visible、:disabled）：元件要跟著滑過、按下重算。
  bool watchesPointer(String part, [String? tag]) => _pointer.contains(tag == null ? part : '$part $tag');

  /// 這個掛勾的規則要看外層的掛勾（選擇器不只一段）。
  bool nested(String part, [String? tag]) => _nested.contains(tag == null ? part : '$part $tag');

  /// 這個掛勾的規則在 `@media` 裡。
  bool usesMedia(String part, [String? tag]) => _media.contains(tag == null ? part : '$part $tag');

  /// 算 [chain] 最後那個元素的樣子（[chain] 由外往內：外層的掛勾、Markdown 裡的標籤，最後是這個元素）。
  /// [pseudoElement] 是 `::selection`、`::placeholder`（只套那種偽元素的規則）。
  PartStyle resolve(List<PartNode> chain, {MediaEnv env = const MediaEnv(), String? pseudoElement}) {
    if (chain.isEmpty) return PartStyle.none;
    final last = chain.last;
    final keys = PartNode._keys(chain);
    final candidates = [for (final key in keys) ...?_index[key]];
    if (candidates.isEmpty && !_custom) return PartStyle.none;
    final cacheKey = _Key(
      keys.any(_nested.contains) || _custom ? chain : [last],
      keys.any(_media.contains) ? env : null,
      pseudoElement,
    );
    final found = _cache[cacheKey];
    if (found != null) return found;
    if (_cache.length > 1024) _cache.clear();
    return _cache[cacheKey] = _resolve(chain, candidates, env, pseudoElement);
  }

  /// 標籤所屬的掛勾：往外找最近的掛勾（[chain] 不含標籤自己）。
  static String _partOf(List<PartNode> chain) =>
      chain.reversed.map((node) => node.part).whereType<String>().firstOrNull ?? '';

  PartStyle _resolve(
    List<PartNode> chain,
    List<(ThemeCssRule, ThemeSelector)> candidates,
    MediaEnv env,
    String? pseudoElement,
  ) {
    final matched = _matched(chain, candidates, env, pseudoElement);
    // 自訂屬性：外層的元素往下繼承，這個元素上寫的蓋過去（在這個元素上代換）。
    final inherited = _custom && chain.length > 1
        ? _customOf(chain.sublist(0, chain.length - 1), env)
        : const <String, String?>{};
    final custom = <String, String?>{...inherited};
    String? lookup(String token) => custom.containsKey(token) ? custom[token] : root(token);
    final own = <String, String>{};
    for (final rule in matched) {
      for (final declaration in rule.declarations) {
        if (declaration.property.startsWith('--')) own[declaration.property] = declaration.value;
      }
    }
    for (final MapEntry(:key, :value) in own.entries) {
      custom[key] = substituteVars(value, lookup);
    }
    final values = <String, String>{};
    for (final rule in matched) {
      for (final declaration in rule.declarations) {
        if (declaration.property.startsWith('--')) continue;
        final value = substituteVars(declaration.value, lookup);
        if (value == null) continue;
        expandShorthand(declaration.property, value, values);
      }
    }
    return PartStyle._(values, {for (final key in own.keys) key: ?custom[key]}, dark: dark, lookup: lookup);
  }

  /// 選得到最後那個元素的規則，照權重與先後排好（一條規則好幾個選擇器都選得到時照最大的權重）。
  List<ThemeCssRule> _matched(
    List<PartNode> chain,
    List<(ThemeCssRule, ThemeSelector)> candidates,
    MediaEnv env,
    String? pseudoElement,
  ) {
    final best = <ThemeCssRule, int>{};
    for (final (rule, selector) in candidates) {
      if (selector.pseudoElement != pseudoElement) continue;
      if (rule.media != null && !rule.media!.matches(env)) continue;
      if (!_selects(selector, chain)) continue;
      final previous = best[rule];
      if (previous == null || selector.specificity > previous) best[rule] = selector.specificity;
    }
    final rules = best.keys.toList()
      ..sort((a, b) {
        final bySpecificity = best[a]!.compareTo(best[b]!);
        return bySpecificity != 0 ? bySpecificity : a.order.compareTo(b.order);
      });
    return rules;
  }

  /// 外層元素的自訂屬性（只看 theme.css 寫的；根元素的設計變數由 [root] 給）。
  Map<String, String?> _customOf(List<PartNode> chain, MediaEnv env) {
    final out = <String, String?>{};
    for (var end = 1; end <= chain.length; end++) {
      final prefix = chain.sublist(0, end);
      final candidates = [for (final key in PartNode._keys(prefix)) ...?_index[key]];
      if (candidates.isEmpty) continue;
      String? lookup(String token) => out.containsKey(token) ? out[token] : root(token);
      final own = <String, String>{};
      for (final rule in _matched(prefix, candidates, env, null)) {
        for (final declaration in rule.declarations) {
          if (declaration.property.startsWith('--')) own[declaration.property] = declaration.value;
        }
      }
      final substituted = {for (final MapEntry(:key, :value) in own.entries) key: substituteVars(value, lookup)};
      out.addAll(substituted);
    }
    return out;
  }

  /// [selector] 選不選得到 [chain] 的最後一個元素：最後一段比這個元素，前面的段照組合子往外找。
  static bool _selects(ThemeSelector selector, List<PartNode> chain) {
    final compounds = selector.compounds;
    if (!chain.last.matches(compounds.last)) return false;
    return _ancestors(selector, compounds.length - 2, chain, chain.length - 2);
  }

  /// 第 [index] 段（含）之前的每一段都在 [at]（含）之前找得到（子孫組合子往外找，子元素組合子只看外面那一層）。
  static bool _ancestors(ThemeSelector selector, int index, List<PartNode> chain, int at) {
    if (index < 0) return true;
    final child = selector.childOf[index + 1];
    final compound = selector.compounds[index];
    if (child) {
      if (at < 0 || !chain[at].matches(compound)) return false;
      return _ancestors(selector, index - 1, chain, at - 1);
    }
    for (var position = at; position >= 0; position--) {
      if (chain[position].matches(compound) && _ancestors(selector, index - 1, chain, position - 1)) return true;
    }
    return false;
  }
}

class _Key {
  _Key(this.chain, this.env, this.pseudoElement);

  final List<PartNode> chain;
  final MediaEnv? env;
  final String? pseudoElement;

  @override
  bool operator ==(Object other) =>
      other is _Key && listEquals(other.chain, chain) && other.env == env && other.pseudoElement == pseudoElement;

  @override
  int get hashCode => Object.hash(Object.hashAll(chain), env, pseudoElement);
}

/// `@supports` 的條件：認得的屬性（theme.css 能寫的、常見的版面屬性）都算支援；`not`、`and`、`or` 照寫的算。App 不認得的
/// 寫法（`selector(…)` 這類）算不支援。
bool cssSupports(String condition) {
  final text = condition.trim();
  bool test(String inner) {
    final colon = inner.indexOf(':');
    if (colon < 0) return false;
    final property = inner.substring(0, colon).trim().toLowerCase();
    return themeCssProperty(property) || _knownProperties.contains(property);
  }

  final match = RegExp(r'^not\s*\((.*)\)$', caseSensitive: false).firstMatch(text);
  if (match != null) return !cssSupports('(${match[1]})');
  final parts = <String>[];
  final joins = <String>[];
  var depth = 0;
  var start = -1;
  for (var index = 0; index < text.length; index++) {
    final char = text[index];
    if (char == '(') {
      if (depth == 0) start = index + 1;
      depth++;
    } else if (char == ')') {
      depth--;
      if (depth == 0 && start >= 0) parts.add(text.substring(start, index));
    } else if (depth == 0) {
      final rest = text.substring(index).toLowerCase();
      if (rest.startsWith('and ')) joins.add('and');
      if (rest.startsWith('or ')) joins.add('or');
    }
  }
  if (parts.isEmpty) return false;
  final results = [
    for (final part in parts)
      part.trim().startsWith('(') || part.toLowerCase().contains(' and ') || part.toLowerCase().contains(' or ')
          ? cssSupports(part)
          : test(part),
  ];
  return joins.contains('or') ? results.any((value) => value) : results.every((value) => value);
}

const _knownProperties = {
  'display',
  'position',
  'width',
  'height',
  'margin',
  'padding',
  'gap',
  'grid',
  'flex',
  'mask',
  '-webkit-mask',
  'filter',
  'color-scheme',
  'text-wrap',
};

// ---------------------------------------------------------------------------------------------------------------
// var() 的代換

/// 換掉 [value] 裡的 `var(--x)`（`var(--x, 後備)` 沒有 --x 時用後備）；有引用不到又沒有後備的是 null（CSS 的
/// invalid at computed-value time，這裡當成這一條沒寫）。
String? substituteVars(String value, String? Function(String token) lookup) {
  if (!value.contains('var(')) return value;
  String? substitute(List<CssNode> nodes, int depth) {
    if (depth > 16) return null;
    final out = StringBuffer();
    for (final node in nodes) {
      if (node is CssFunction && node.lower == 'var') {
        final parts = splitCss(node.nodes, ',');
        final name = meaningful(parts.first).whereType<CssWord>().firstOrNull?.value;
        final replaced = name == null ? null : lookup(name);
        if (replaced != null) {
          final inner = replaced.contains('var(') ? substitute(parseCss(replaced), depth + 1) : replaced;
          if (inner == null) return null;
          out.write(inner);
          continue;
        }
        if (parts.length < 2) return null;
        final fallbackNodes = node.nodes.sublist(
          node.nodes.indexWhere((item) => item is CssDiv && item.value == ',') + 1,
        );
        final fallback = substitute(fallbackNodes, depth + 1);
        if (fallback == null) return null;
        out.write(fallback.trim());
        continue;
      }
      if (node is CssFunction) {
        final inner = substitute(node.nodes, depth + 1);
        if (inner == null) return null;
        out.write('${node.name}($inner)');
        continue;
      }
      out.write(node.toString());
    }
    return out.toString().trim();
  }

  return substitute(parseCss(value), 0);
}

// ---------------------------------------------------------------------------------------------------------------
// 簡寫拆成分項

const _sides = ['top', 'right', 'bottom', 'left'];
const _corners = ['top-left', 'top-right', 'bottom-right', 'bottom-left'];
const _borderStyles = {'none', 'hidden', 'dotted', 'dashed', 'solid', 'double', 'groove', 'ridge', 'inset', 'outset'};
const _wide = {'inherit', 'initial', 'unset', 'revert', 'revert-layer'};
const _decorationLines = {'none', 'underline', 'overline', 'line-through', 'blink'};
const _decorationStyles = {'solid', 'double', 'dotted', 'dashed', 'wavy'};

/// 1 到 4 個值照 CSS 分給上、右、下、左（或左上、右上、右下、左下）。
List<String>? _fourValues(List<String> values) => switch (values.length) {
  1 => [values[0], values[0], values[0], values[0]],
  2 => [values[0], values[1], values[0], values[1]],
  3 => [values[0], values[1], values[2], values[1]],
  4 => values,
  _ => null,
};

List<String> _words(String value) => [for (final node in meaningful(parseCss(value))) node.toString()];

bool _isLengthWord(String word) =>
    word == '0' ||
    RegExp(r'^[+-]?(\d+\.?\d*|\.\d+)(px|em|rem|%|vw|vh)$').hasMatch(word.toLowerCase()) ||
    RegExp(r'^(calc|min|max|clamp)\(', caseSensitive: false).hasMatch(word);

/// 把一條宣告（var() 已經代換好）拆成分項寫進 [into]（後寫的蓋過先寫的）。
void expandShorthand(String property, String value, Map<String, String> into) {
  final lower = value.trim().toLowerCase();
  void all(List<String> longhands, String text) {
    for (final longhand in longhands) {
      into[longhand] = text;
    }
  }

  // 邊框的三個分項：寬、樣式、顏色；沒寫的照初始值（medium、none、currentcolor）。
  void borderSides(List<String> sides, String text) {
    if (_wide.contains(lower)) {
      for (final side in sides) {
        all(['border-$side-width', 'border-$side-style', 'border-$side-color'], lower);
      }
      return;
    }
    String width = 'medium';
    String style = 'none';
    String color = 'currentcolor';
    for (final word in _words(text)) {
      final low = word.toLowerCase();
      if (_isLengthWord(word) || low == 'thin' || low == 'medium' || low == 'thick') {
        width = word;
      } else if (_borderStyles.contains(low)) {
        style = low;
      } else {
        color = word;
      }
    }
    for (final side in sides) {
      into['border-$side-width'] = width;
      into['border-$side-style'] = style;
      into['border-$side-color'] = color;
    }
  }

  List<String> logical(String axis) => switch (axis) {
    'block' => const ['top', 'bottom'],
    'inline' => const ['left', 'right'],
    'block-start' => const ['top'],
    'block-end' => const ['bottom'],
    'inline-start' => const ['left'],
    'inline-end' => const ['right'],
    _ => [axis],
  };

  if (property == '-webkit-backdrop-filter') {
    into['backdrop-filter'] = value;
    return;
  }
  if (property == 'border') {
    borderSides(_sides, value);
    return;
  }
  final borderMatch = RegExp(
    r'^border-(top|right|bottom|left|block|inline|block-start|block-end|inline-start|inline-end)(?:-(width|style|color))?$',
  ).firstMatch(property);
  if (borderMatch != null) {
    final sides = logical(borderMatch[1]!);
    final which = borderMatch[2];
    if (which == null) {
      borderSides(sides, value);
    } else {
      // border-block-color 這類邏輯屬性可以寫兩個值（開頭、結尾）。
      final words = _words(value);
      for (final (index, side) in sides.indexed) {
        into['border-$side-$which'] = words.length == 2 && sides.length == 2 ? words[index] : value.trim();
      }
    }
    return;
  }
  if (property == 'border-width' || property == 'border-style' || property == 'border-color') {
    final which = property.substring('border-'.length);
    if (_wide.contains(lower)) {
      for (final side in _sides) {
        into['border-$side-$which'] = lower;
      }
      return;
    }
    final values = _fourValues(_words(value));
    if (values == null) return;
    for (final (index, side) in _sides.indexed) {
      into['border-$side-$which'] = values[index];
    }
    return;
  }
  if (property == 'border-radius') {
    if (_wide.contains(lower)) {
      for (final corner in _corners) {
        into['border-$corner-radius'] = lower;
      }
      return;
    }
    // 橢圓的寫法（`a / b`）只取橫的那一組。
    final words = _words(value.split('/').first);
    final values = _fourValues(words);
    if (values == null) return;
    for (final (index, corner) in _corners.indexed) {
      into['border-$corner-radius'] = values[index];
    }
    return;
  }
  if (property == 'outline') {
    String width = 'medium';
    String style = 'none';
    String color = 'currentcolor';
    if (_wide.contains(lower)) {
      width = style = color = lower;
    } else {
      for (final word in _words(value)) {
        final low = word.toLowerCase();
        if (_isLengthWord(word) || low == 'thin' || low == 'medium' || low == 'thick') {
          width = word;
        } else if (_borderStyles.contains(low) || low == 'auto') {
          style = low;
        } else {
          color = word;
        }
      }
    }
    into['outline-width'] = width;
    into['outline-style'] = style;
    into['outline-color'] = color;
    return;
  }
  if (property == 'text-decoration') {
    final lines = <String>[];
    String style = 'solid';
    String color = 'currentcolor';
    String thickness = 'auto';
    if (_wide.contains(lower)) {
      into['text-decoration-line'] = into['text-decoration-style'] = lower;
      into['text-decoration-color'] = into['text-decoration-thickness'] = lower;
      return;
    }
    for (final word in _words(value)) {
      final low = word.toLowerCase();
      if (_decorationLines.contains(low)) {
        lines.add(low);
      } else if (_decorationStyles.contains(low)) {
        style = low;
      } else if (_isLengthWord(word) || low == 'auto' || low == 'from-font') {
        thickness = word;
      } else {
        color = word;
      }
    }
    into['text-decoration-line'] = lines.isEmpty ? 'none' : lines.join(' ');
    into['text-decoration-style'] = style;
    into['text-decoration-color'] = color;
    into['text-decoration-thickness'] = thickness;
    return;
  }
  if (property == 'background') {
    // 背景的簡寫：最後一層的顏色是 background-color（沒寫是透明），其餘（含每一層的位置與大小）是 background-image。
    if (_wide.contains(lower)) {
      into['background-color'] = into['background-image'] = lower;
      return;
    }
    final nodes = meaningful(parseCss(value));
    final layers = splitCss(nodes, ',');
    var color = 'transparent';
    final last = layers.last;
    final kept = <CssNode>[];
    for (final node in last) {
      if (colorNode(node) != null &&
          !(node is CssWord &&
              const {'none', 'center', 'top', 'left', 'right', 'bottom'}.contains(node.value.toLowerCase()))) {
        color = node.toString();
      } else {
        kept.add(node);
      }
    }
    final images = [
      for (final layer in layers.sublist(0, layers.length - 1)) layer.join(' '),
      if (kept.isNotEmpty) kept.join(' '),
    ];
    into['background-color'] = color;
    into['background-image'] = images.isEmpty ? 'none' : images.join(', ');
    return;
  }
  into[property] = value.trim();
}

// ---------------------------------------------------------------------------------------------------------------
// 算好的樣子

/// 一個元素最後的樣子：每個分項代換完的原文（只有主題寫到的）；元件照自己的需要用下面的 getter 解。
@immutable
class PartStyle {
  const PartStyle._(this.values, this.custom, {this.dark = false, this.lookup});

  /// 主題沒寫到這個元素（官方的「默认」、沒有 theme.css 的主題都是這一份）。
  static const none = PartStyle._({}, {});

  /// 分項（小寫）→ 代換完的值。
  final Map<String, String> values;

  /// theme.css 寫在這個元素上的自訂屬性（代換完的；`--selection-bg` 這類）。
  final Map<String, String> custom;
  final bool dark;

  /// 這個元素上的變數（解 currentcolor 以外的關鍵字用不到；留給元件代換自己的寫法，例如核心寫的 var(--brand)）。
  final String? Function(String token)? lookup;

  bool get isEmpty => values.isEmpty && custom.isEmpty;

  String? operator [](String property) => values[property];

  bool has(String property) => values.containsKey(property);

  /// 一個顏色屬性：currentcolor 照 [current]（這個元素的字色），inherit 照 [inherited]（外層的值）；寫的值認不得、或是
  /// initial、unset 這類時是 null（照元件原本的）。
  Color? colorOf(String property, {Color? current, Color? inherited}) {
    final value = values[property]?.trim();
    if (value == null) return null;
    final lower = value.toLowerCase();
    if (lower == 'currentcolor') return current;
    if (lower == 'inherit') return inherited;
    if (_wide.contains(lower)) return null;
    return parseCssColor(value, dark: dark)?.toColor();
  }

  /// 字色（`color`）：inherit、currentcolor 都是外層的字色 [inherited]。
  Color? textColor({Color? inherited}) => colorOf('color', current: inherited, inherited: inherited);

  /// 一個長度（px）：px、em（照 [em]）、rem（16）、%（照 [percent]，沒給是 null）、0；thin、medium、thick 是 1、3、5。
  double? lengthOf(String property, {double em = 16, double? percent}) {
    final value = values[property];
    return value == null ? null : cssLength(value, em: em, percent: percent);
  }

  /// 邊框的一邊（`top`、`right`、`bottom`、`left`）寫了什麼：都沒寫是 null。
  ({double? width, String? style, Color? color})? side(String side, {Color? current}) {
    final width = values['border-$side-width'];
    final style = values['border-$side-style'];
    final color = values['border-$side-color'];
    if (width == null && style == null && color == null) return null;
    return (
      width: width == null ? null : cssLength(width),
      style: style?.toLowerCase(),
      color: color == null ? null : colorOf('border-$side-color', current: current),
    );
  }

  /// 有沒有寫到邊框（任一邊的任一個分項）。
  bool get hasBorder => values.keys.any((key) => key.startsWith('border-') && !key.endsWith('-radius'));

  /// 一個角（`top-left`…）的圓角：寫了的是 px（% 照 [box] 的寬高算，沒給 [box] 是 null）。
  Radius? corner(String corner, {Size? box, double em = 16}) {
    final value = values['border-$corner-radius'];
    if (value == null) return null;
    final text = value.trim();
    if (text.endsWith('%') && box != null) {
      final percent = double.tryParse(text.substring(0, text.length - 1));
      if (percent == null) return null;
      return Radius.elliptical(box.width * percent / 100, box.height * percent / 100);
    }
    final px = cssLength(text, em: em);
    return px == null || px < 0 ? null : Radius.circular(px);
  }

  /// 有沒有寫到圓角。
  bool get hasRadius => values.keys.any((key) => key.endsWith('-radius'));

  /// 照主題換掉 [base] 寫到的那幾個角。
  BorderRadius radiusOver(BorderRadius base, {Size? box, double em = 16, double scale = 1}) {
    Radius pick(String name, Radius original) {
      final radius = corner(name, box: box, em: em);
      return radius == null ? original : Radius.elliptical(radius.x * scale, radius.y * scale);
    }

    return BorderRadius.only(
      topLeft: pick('top-left', base.topLeft),
      topRight: pick('top-right', base.topRight),
      bottomRight: pick('bottom-right', base.bottomRight),
      bottomLeft: pick('bottom-left', base.bottomLeft),
    );
  }

  /// box-shadow：框外的那幾層與 inset 的那幾層；none 是兩個空的；沒寫、認不得是 null。
  ({List<BoxShadow> outer, List<BoxShadow> inset})? get shadows {
    final value = values['box-shadow'];
    if (value == null) return null;
    final layers = parseCssShadow(value, dark: dark);
    if (layers == null) return null;
    return (
      outer: [for (final layer in layers.where((layer) => !layer.inset)) layer.toBoxShadow()],
      inset: [for (final layer in layers.where((layer) => layer.inset)) layer.toBoxShadow()],
    );
  }

  /// 不透明度（0.6 到 1；驗證時已擋下更低的）。
  double? get opacity {
    final value = values['opacity'];
    if (value == null) return null;
    final text = value.trim();
    final number = text.endsWith('%') ? double.tryParse(text.substring(0, text.length - 1)) : double.tryParse(text);
    if (number == null) return null;
    return (text.endsWith('%') ? number / 100 : number).clamp(0.0, 1.0);
  }

  /// transform（只有 translate 與 scale）：位移與縮放；none 是不動。認不得是 null。
  ({Offset translate, double scaleX, double scaleY})? get transform {
    final value = values['transform'];
    if (value == null) return null;
    var dx = 0.0;
    var dy = 0.0;
    var sx = 1.0;
    var sy = 1.0;
    final nodes = meaningful(parseCss(value));
    if (nodes.length == 1 && nodes.single is CssWord && (nodes.single as CssWord).value.toLowerCase() == 'none') {
      return (translate: Offset.zero, scaleX: 1, scaleY: 1);
    }
    for (final node in nodes) {
      if (node is! CssFunction) return null;
      final args = [
        for (final part in splitCss(meaningful(node.nodes), ',')) part.map((item) => item.toString()).join(),
      ];
      double? px(String text) => cssLength(text);
      double? number(String text) => double.tryParse(text.trim());
      switch (node.lower) {
        case 'translate':
          final x = args.isEmpty ? 0.0 : px(args[0]);
          final y = args.length > 1 ? px(args[1]) : 0.0;
          if (x == null || y == null) return null;
          dx += x;
          dy += y;
        case 'translatex':
          final x = args.isEmpty ? null : px(args[0]);
          if (x == null) return null;
          dx += x;
        case 'translatey':
          final y = args.isEmpty ? null : px(args[0]);
          if (y == null) return null;
          dy += y;
        case 'scale':
          final x = args.isEmpty ? null : number(args[0]);
          final y = args.length > 1 ? number(args[1]) : x;
          if (x == null || y == null) return null;
          sx *= x;
          sy *= y;
        case 'scalex':
          final x = args.isEmpty ? null : number(args[0]);
          if (x == null) return null;
          sx *= x;
        case 'scaley':
          final y = args.isEmpty ? null : number(args[0]);
          if (y == null) return null;
          sy *= y;
        default:
          return null;
      }
    }
    return (translate: Offset(dx, dy), scaleX: sx, scaleY: sy);
  }

  /// transition：每個屬性的時間、延遲與緩動（`all` 對每一個屬性）。
  List<({String property, Duration duration, Duration delay, Curve curve})> get transitions {
    final value = values['transition'];
    if (value == null) return const [];
    final out = <({String property, Duration duration, Duration delay, Curve curve})>[];
    for (final item in value.split(RegExp(r',(?![^(]*\))'))) {
      String property = 'all';
      Duration? duration;
      Duration? delay;
      Curve curve = const Cubic(0.25, 0.1, 0.25, 1);
      for (final node in meaningful(parseCss(item))) {
        final word = node.toString();
        final time = cssDuration(word);
        if (time != null) {
          if (duration == null) {
            duration = time;
          } else {
            delay ??= time;
          }
          continue;
        }
        final easing = cssEasing(word);
        if (easing != null) {
          curve = easing;
          continue;
        }
        if (RegExp(r'^[a-z-]+$').hasMatch(word)) property = word;
      }
      if (duration == null || duration == Duration.zero) continue;
      out.add((property: property, duration: duration, delay: delay ?? Duration.zero, curve: curve));
    }
    return out;
  }

  /// [property] 的過場（transition 寫到它或 all）；沒有是 null。
  ({Duration duration, Duration delay, Curve curve})? transitionOf(String property) {
    for (final item in transitions.reversed) {
      if (item.property == property || item.property == 'all') {
        return (duration: item.duration, delay: item.delay, curve: item.curve);
      }
    }
    return null;
  }

  /// 字重。
  FontWeight? get fontWeight {
    final value = values['font-weight'];
    return value == null ? null : cssFontWeight(value);
  }

  /// 斜體（`font-style: italic`、`oblique`）；寫了 normal 是 false；沒寫是 null。
  bool? get italic {
    final value = values['font-style']?.trim().toLowerCase();
    if (value == null) return null;
    if (value == 'italic' || value.startsWith('oblique')) return true;
    if (value == 'normal') return false;
    return null;
  }

  /// 字距（px）：em 照這段字的字級 [fontSize]；normal 是 0。
  double? letterSpacing(double fontSize) {
    final value = values['letter-spacing']?.trim().toLowerCase();
    if (value == null) return null;
    if (value == 'normal') return 0;
    return cssLength(value, em: fontSize);
  }

  /// 大小寫。
  TextCase? get textCase {
    final value = values['text-transform'];
    return value == null ? null : cssTextCase(value);
  }

  /// 字體清單的原文（`font-family`）。
  String? get fontFamily => values['font-family'];

  /// 數字的寫法（`font-variant-numeric`）：等寬數字這類 OpenType 特性。
  List<FontFeature>? get numeric {
    final value = values['font-variant-numeric']?.trim().toLowerCase();
    if (value == null) return null;
    final features = <FontFeature>[];
    for (final word in value.split(RegExp(r'\s+'))) {
      switch (word) {
        case 'tabular-nums':
          features.add(const FontFeature.tabularFigures());
        case 'proportional-nums':
          features.add(const FontFeature.proportionalFigures());
        case 'lining-nums':
          features.add(const FontFeature.liningFigures());
        case 'oldstyle-nums':
          features.add(const FontFeature.oldstyleFigures());
        case 'slashed-zero':
          features.add(const FontFeature.slashedZero());
        case 'diagonal-fractions':
          features.add(const FontFeature.fractions());
        case 'ordinal':
          features.add(const FontFeature.ordinalForms());
      }
    }
    return features;
  }

  /// 文字的裝飾線：線（underline、line-through、overline 的組合；none 是空的）、樣式、顏色、粗細（px；auto、from-font 是 null）、
  /// 底線的位移（px；auto 是 null）。都沒寫是 null。
  ({List<String>? lines, String? style, Color? color, double? thickness, double? offset, bool hasColor})? decoration({
    required double fontSize,
    Color? current,
  }) {
    final line = values['text-decoration-line'];
    final style = values['text-decoration-style'];
    final color = values['text-decoration-color'];
    final thickness = values['text-decoration-thickness'];
    final offset = values['text-underline-offset'];
    if (line == null && style == null && color == null && thickness == null && offset == null) return null;
    final lines = line == null
        ? null
        : [
            for (final word in line.toLowerCase().split(RegExp(r'\s+')))
              if (word != 'none' && word.isNotEmpty) word,
          ];
    double? length(String? text) {
      if (text == null) return null;
      final low = text.trim().toLowerCase();
      if (low == 'auto' || low == 'from-font') return null;
      if (low.endsWith('%')) {
        final percent = double.tryParse(low.substring(0, low.length - 1));
        return percent == null ? null : fontSize * percent / 100;
      }
      return cssLength(low, em: fontSize);
    }

    return (
      lines: lines,
      style: style?.trim().toLowerCase(),
      color: color == null ? null : colorOf('text-decoration-color', current: current),
      thickness: length(thickness),
      offset: length(offset),
      hasColor: color != null,
    );
  }

  /// outline（焦點框）：寬、樣式、顏色與位移；沒寫是 null。
  ({double? width, String? style, Color? color, double? offset})? outline({Color? current}) {
    final width = values['outline-width'];
    final style = values['outline-style'];
    final color = values['outline-color'];
    final offset = values['outline-offset'];
    if (width == null && style == null && color == null && offset == null) return null;
    return (
      width: width == null ? null : cssLength(width),
      style: style?.trim().toLowerCase(),
      color: color == null ? null : colorOf('outline-color', current: current),
      offset: offset == null ? null : cssLength(offset),
    );
  }
}

/// CSS 的長度換成 px：`0`、px、em（照 [em]）、rem（16）、%（照 [percent]）、thin／medium／thick；`calc()` 這類認不得是 null。
double? cssLength(String text, {double em = 16, double? percent}) {
  final value = text.trim().toLowerCase();
  switch (value) {
    case 'thin':
      return 1;
    case 'medium':
      return 3;
    case 'thick':
      return 5;
  }
  final match = RegExp(r'^([+-]?(?:\d+\.?\d*|\.\d+))(px|em|rem|%)?$').firstMatch(value);
  if (match == null) return null;
  final number = double.parse(match[1]!);
  return switch (match[2]) {
    null => number == 0 ? 0.0 : null,
    'px' => number,
    'em' => number * em,
    'rem' => number * 16,
    _ => percent == null ? null : percent * number / 100,
  };
}
