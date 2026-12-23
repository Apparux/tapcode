// 主題第二層的掛勾樣式（theme.css，主題第五步）：照網頁端 scripts/theme-check/themeCheck.ts 的 sanitizeCss、rewriteSelector、
// checkDeclaration 過濾，只留合規則的規則與宣告（docs/extensions/themes.md 的 T-20 到 T-25）。網頁端把掛勾換成核心實際的選擇器
// （:is(…)）交給瀏覽器；App 沒有 DOM，把每條規則記成結構（哪個掛勾、哪些狀態與變化、深淺、@media 的條件、權重與先後），由
// theme_parts.dart 照元件現在的狀態算出覆寫的值。
// - 權重照網頁端改寫之後的選擇器算（`:root[data-theme]` 開頭、`:is(核心的選擇器)`、受保護畫面的排除 `:not(…)`），跟瀏覽器
//   一樣；改寫的文字（[ThemeSheet.style]）跟網頁端一字不差，測試照網頁端的輸出比（test/fixtures/theme_css.json，由
//   tool/spec/theme-css.mjs 產生）。
// - 不合規則的規則與宣告照網頁端略過、記下問題（規則編號）；整份讀不懂（括號不成對、註解沒收尾）時整份不套。
// - 跟網頁端一樣只解析，不碰網路：樣式檔的內容由 state/theme_styles.dart 讀好再交進來。
import 'package:flutter/foundation.dart' show immutable;

import '../logic/theme_check.dart' show checkFontFamily, checkTokenValue;
import 'css_value.dart';
import 'token_specs.dart';

// ---------------------------------------------------------------------------------------------------------------
// 掛勾（網頁端 themeCheck.ts 的 PARTS）

/// 一個掛勾在網頁端對應的核心選擇器（只用來照網頁端改寫、算權重）。
@immutable
class PartSpec {
  const PartSpec(this.selector, {this.states = const {}, this.variants = const {}});

  /// 核心實際的選擇器（可以是選擇器清單）。
  final String selector;

  /// 狀態（`[data-state~="…"]`）：`&` 開頭的加在選擇器後面，否則是整個換掉的選擇器。
  final Map<String, String> states;

  /// 變化（`[data-variant="…"]`），寫法同上。
  final Map<String, String> variants;
}

/// 公開的掛勾（docs/extensions/themes.md 的「掛勾」）→ 核心實際的元件（逐字照網頁端 themeCheck.ts 的 PARTS；那邊改了這裡跟著改）。
const themeParts = <String, PartSpec>{
  'app': PartSpec('.app'),
  'main': PartSpec('.main'),
  'sidebar': PartSpec('.sidebar'),
  'sidebar-head': PartSpec('.sidebar-head'),
  'sidebar-row': PartSpec(
    '.nav-row',
    states: {'active': '&.is-active', 'selected': '&.is-selected', 'ended': '&.is-ended'},
  ),
  'topbar': PartSpec('.topbar'),
  'topbar-title': PartSpec('.topbar-title h1'),
  'tabbar': PartSpec('.tabbar'),
  'tab': PartSpec('.tab', states: {'active': '&.is-active'}),
  'tab-indicator': PartSpec('.tab-indicator'),
  'panel': PartSpec('.inspector > .insp'),
  'sheet': PartSpec('.sheet'),
  'menu': PartSpec('.context-menu, .option-menu'),
  'popover': PartSpec('.status-pop, .share-menu, .turn-list, .turn-detail, .turn-pick, .turn-pick-detail'),
  'toast': PartSpec('.toast'),
  'card': PartSpec('.settings-card, .agent-paths'),
  'button': PartSpec(
    '.button',
    variants: {
      'primary': '&.is-primary',
      'danger': '&.is-quiet-danger',
      'danger-fill': '&.is-danger',
      'small': '&.is-small',
      'large': '&.is-large',
    },
  ),
  'icon-button': PartSpec('.icon-button'),
  'chip': PartSpec('.option-chip', states: {'open': '&[aria-expanded="true"]'}),
  'pill-button': PartSpec('.chip, .git-branch-button'),
  'status-chip': PartSpec('.option-usage, .option-context, .option-limit, .ws-chip, .status-changes'),
  'switch': PartSpec("input[role='switch']", states: {'checked': '&:checked'}),
  'segment': PartSpec('.segment, .settings-seg label', states: {'selected': '&.is-selected'}),
  'float-button': PartSpec('.steer-button, .chat-find-open, .chat-older > button, .viewer-close, .viewer-zoom'),
  'notice': PartSpec('.link-pill, .reader-note, .shell-hint, .settings-saved, .pinch-badge, .git-notice'),
  'handoff-card': PartSpec('.handoff-card'),
  'chat': PartSpec('.chat'),
  'bubble-user': PartSpec('.chat-user .bubble', states: {'queued': '.chat-user.is-queued .bubble'}),
  'reply': PartSpec('.chat-assistant'),
  'markdown': PartSpec('.md'),
  'code-block': PartSpec('.md pre'),
  'work-fold': PartSpec('.chat-work'),
  'step': PartSpec('.step', states: {'error': '&.is-error'}),
  'turn-footer': PartSpec('.chat-turn'),
  'turn-meta': PartSpec('.turn-meta'),
  'label': PartSpec('.turn-row-meta, .turn-detail-head, .turn-pick-n, .turn-pick-meta, .work-model'),
  'time': PartSpec('.steps-time, .live-time, .nav-row time'),
  'live-capsule': PartSpec('.chat-live'),
  'jump-button': PartSpec('.jump-button'),
  'composer': PartSpec('.composer', states: {'focused': '&:focus-within', 'blocked': '&.is-blocked'}),
  'send-button': PartSpec(
    '.send-button',
    states: {'working': '&.is-stop', 'blocked': '.composer.is-blocked .send-button'},
  ),
  'work-dock': PartSpec('.chat-tasks'),
  'draft': PartSpec('.draft'),
  'greeting': PartSpec('.draft-hello'),
  'settings-title': PartSpec('.settings-title'),
  'nav-label': PartSpec('.nav-label'),
  'term-card': PartSpec('.term-card'),
  'badge': PartSpec(
    '.subagent-state, .plan-state, .plugin-status, .git-tag, .history-badge, .folder-count, .cred-badge, .git-ref',
  ),
};

/// `[data-part="markdown"]` 裡面可以再選的標籤。
const markdownTags = {
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'p',
  'a',
  'strong',
  'em',
  'ul',
  'ol',
  'li',
  'blockquote',
  'table',
  'th',
  'td',
  'hr',
  'code',
  'pre',
  'kbd',
};

const _protected = ':not([data-protected], [data-protected] *)';

/// App 已經接上的掛勾（對應的元件照 ui/theme_part.dart 讀樣式；哪些元件、哪些屬性見 appliedThemeParts 與各元件的 ThemePart 呼叫處）。主題頁照它
/// 列出還沒接上的（[unappliedSheetParts]）；接上新的掛勾時加進來。
const appliedThemeParts = <String>{
  'app',
  'sidebar',
  'sidebar-head',
  'sidebar-row',
  'topbar',
  'topbar-title',
  'tabbar',
  'tab-indicator',
  'panel',
  'sheet',
  'menu',
  'popover',
  'card',
  'button',
  'icon-button',
  'chip',
  'switch',
  'segment',
  'float-button',
  'notice',
  'handoff-card',
  'bubble-user',
  'markdown',
  'code-block',
  'turn-meta',
  'label',
  'time',
  'live-capsule',
  'jump-button',
  'composer',
  'send-button',
  'draft',
  'greeting',
  'settings-title',
  'nav-label',
  'badge',
};

/// 掛勾在主題頁上的名稱（介面的字，簡體中文）。
const themePartLabels = <String, String>{
  'app': '整个界面',
  'main': '主画面',
  'sidebar': '侧栏',
  'sidebar-head': '侧栏顶部',
  'sidebar-row': '侧栏中的会话',
  'topbar': '标题栏',
  'topbar-title': '标题栏中的会话名称',
  'tabbar': '标签栏',
  'tab': '标签',
  'tab-indicator': '选中标签的标记',
  'panel': '右侧栏',
  'sheet': '面板与对话框',
  'menu': '菜单',
  'popover': '浮出的小框',
  'toast': '提示',
  'card': '设置页的卡片',
  'button': '按钮',
  'icon-button': '图标按钮',
  'chip': '输入卡的选项',
  'pill-button': '可点击的胶囊',
  'status-chip': '状态胶囊',
  'switch': '开关',
  'segment': '分段选择',
  'float-button': '浮动的圆形按钮',
  'notice': '状态提示',
  'handoff-card': '输入权交接卡片',
  'chat': '对话区域',
  'bubble-user': '你的消息',
  'reply': '回复',
  'markdown': '正文',
  'code-block': '代码块',
  'work-fold': '工作过程',
  'step': '步骤',
  'turn-footer': '回复底部的一行',
  'turn-meta': '回复的时刻与用时',
  'label': '说明文字',
  'time': '时间',
  'live-capsule': '「工作中」胶囊',
  'jump-button': '「回到最新」按钮',
  'composer': '输入卡',
  'send-button': '发送按钮',
  'work-dock': '输入卡上方的小卡',
  'draft': '新会话页',
  'greeting': '问候语',
  'settings-title': '设置页的标题',
  'nav-label': '侧栏的分组标题',
  'term-card': '对话中的终端',
  'badge': '标记',
};

/// 主題的掛勾樣式裡 App 還沒套用的部分（主題頁照實寫出來）：還沒接上的掛勾（照 [themeParts] 的順序），與 App 做不到的寫法。
List<String> unappliedSheetParts(ThemeSheet sheet) {
  final used = sheet.parts;
  // 選取的字色：Flutter 的選取是畫在字底下的一塊底色，選到的字不能換顏色（`::selection { color }`）。
  final selectionColor = sheet.rules.any(
    (rule) =>
        rule.selectors.any((selector) => selector.pseudoElement == '::selection') &&
        rule.declarations.any((declaration) => declaration.property == 'color'),
  );
  return [
    for (final part in themeParts.keys)
      if (used.contains(part) && !appliedThemeParts.contains(part)) '${themePartLabels[part]}的样式',
    if (selectionColor) '选中文字的颜色',
  ];
}

// ---------------------------------------------------------------------------------------------------------------
// 規則的結構（App 照它比對元件）

/// 一個問題：規則編號（T-xx）、等級（error 或 warning）與說明（照網頁端的寫法，App 只拿來除錯）。
typedef ThemeCssProblem = ({String rule, String level, String message});

/// 選擇器裡 `:not(…)` 的一個選項：狀態、變化與指標的狀態（`:hover` 這類）都符合時才算「是」。
@immutable
class ThemeNegation {
  const ThemeNegation({this.state, this.variant, this.pseudos = const []});

  final String? state;
  final String? variant;
  final List<String> pseudos;
}

/// 選擇器的一段（組合子之間的那一段）：一個掛勾（或 Markdown、氣泡裡的標籤），加上狀態、變化與偽類。
@immutable
class ThemeCompound {
  const ThemeCompound({
    this.part,
    this.tag,
    this.state,
    this.variant,
    this.pseudos = const [],
    this.negations = const [],
  });

  /// 掛勾的名稱（`[data-part="…"]`）；標籤那一段是 null。
  final String? part;

  /// `[data-part="markdown"]` 裡的標籤（`a`、`code`…）、`[data-part="bubble-user"]` 裡的 `a`。
  final String? tag;
  final String? state;
  final String? variant;

  /// `:hover`、`:active`、`:focus-visible`、`:disabled`（小寫、帶冒號）。
  final List<String> pseudos;

  /// 每個 `:not(…)` 的選項（任一個選項符合，這一段就不符合）。
  final List<List<ThemeNegation>> negations;
}

/// 一個選擇器（規則的選擇器清單裡的一個）。
@immutable
class ThemeSelector {
  const ThemeSelector({
    required this.text,
    required this.scheme,
    required this.compounds,
    required this.childOf,
    required this.pseudoElement,
    required this.specificity,
    required this.interactive,
  });

  /// 照網頁端改寫好的選擇器（測試照網頁端的輸出比）。
  final String text;

  /// 只在這一套深淺用（`[data-scheme="light"]`、`"dark"`）；兩套都用是 null。
  final String? scheme;

  /// `:root[data-theme]` 之後的每一段。
  final List<ThemeCompound> compounds;

  /// 第 i 段（i ≥ 1）跟前一段是子元素（`>`）；不然是子孫（空白）。第 0 個沒有用。
  final List<bool> childOf;

  /// `::placeholder`、`::selection`；沒有是 null。
  final String? pseudoElement;

  /// 改寫之後的權重（a、b、c 合成一個數：a·10⁶ + b·10³ + c，同樣的權重照先後）。
  final int specificity;

  /// 主體有 `:hover`、`:active`、`:focus-visible`（transform 只能放在這種選擇器裡）。
  final bool interactive;

  /// 最後一段（選到的那個元素）。
  ThemeCompound get subject => compounds.last;

  /// 選到的元素屬於哪個掛勾：最後一段的掛勾；最後一段是標籤時是它前面最近的掛勾（`markdown`、`bubble-user`）。
  String get subjectPart => compounds.reversed.map((compound) => compound.part).whereType<String>().first;
}

/// 一條宣告（屬性是小寫的；值照原文，var() 還沒代換）。
typedef ThemeDeclaration = ({String property, String value});

/// 一條合規則的規則。
@immutable
class ThemeCssRule {
  const ThemeCssRule({
    required this.selectors,
    required this.declarations,
    required this.order,
    this.media,
    this.supports,
  });

  /// 合規則的選擇器（不合的已經拿掉）。
  final List<ThemeSelector> selectors;
  final List<ThemeDeclaration> declarations;

  /// 在整份樣式裡的先後（權重一樣時後面的贏）。
  final int order;

  /// 外面的 `@media`；不在裡面是 null。
  final CssMedia? media;

  /// 外面的 `@supports` 的條件原文；不在裡面是 null。
  final String? supports;
}

/// 一份過濾好的掛勾樣式。
class ThemeSheet {
  ThemeSheet._(this.id, this.rules, this.problems, this.style);

  /// 沒有規則（主題沒寫 theme.css，或整份都不合規則）。
  static final empty = ThemeSheet._('', const [], const [], '');

  final String id;
  final List<ThemeCssRule> rules;
  final List<ThemeCssProblem> problems;

  /// 照網頁端改寫好的樣式（`checkTheme` 的 style 裡 theme.css 的那一段；測試用）。
  final String style;

  /// 規則裡選到的掛勾（只算每個選擇器的最後一段：別的段只是祖先的條件）。
  late final Set<String> parts = {
    for (final rule in rules)
      for (final selector in rule.selectors) selector.subjectPart,
  };

  /// 沒有錯誤（警告不算）。
  bool get ok => !problems.any((problem) => problem.level == 'error');
}

// ---------------------------------------------------------------------------------------------------------------
// 過濾（sanitizeCss）

const _allowedProperties = {
  'color',
  'background',
  'background-color',
  'background-image',
  'border-radius',
  'border-top-left-radius',
  'border-top-right-radius',
  'border-bottom-left-radius',
  'border-bottom-right-radius',
  'box-shadow',
  'outline',
  'outline-color',
  'outline-style',
  'outline-width',
  'outline-offset',
  'font-family',
  'font-weight',
  'font-style',
  'letter-spacing',
  'text-transform',
  'text-decoration',
  'text-decoration-color',
  'text-decoration-line',
  'text-decoration-style',
  'text-decoration-thickness',
  'text-underline-offset',
  'font-variant-numeric',
  'accent-color',
  'caret-color',
  'backdrop-filter',
  '-webkit-backdrop-filter',
  'opacity',
  'transition',
  'transform',
};

final _border = RegExp(r'^border(-(top|right|bottom|left|block|inline)(-(start|end))?)?(-(color|style|width))?$');
final _allowedMedia = RegExp(r'^[\s()a-z0-9:.,-]*$', caseSensitive: false);
const _mediaFeatures = {'prefers-color-scheme', 'prefers-reduced-motion', 'hover', 'pointer', 'min-width', 'max-width'};
const _mediaWords = {'and', 'not', 'only', 'screen', 'all', 'or'};
const _allowedPseudo = {':hover', ':focus-visible', ':active', ':disabled'};
const _allowedElements = {'::placeholder', '::selection'};
const _ruleLimit = 400;
const _cssLimit = 64 * 1024;
final _forbidden = RegExp(r'expression\s*\(|javascript:|[@{};\\<>]|/\*|\*/|!', caseSensitive: false);

/// 這個屬性可以寫在 theme.css 裡（T-22）：照網頁端的清單與 border 的各種寫法。
bool themeCssProperty(String property) => _allowedProperties.contains(property) || _border.hasMatch(property);

/// 讀一份 theme.css（[css] 是內容；[id] 是主題的 id，選擇器要以 `:root[data-theme="<id>"]` 開頭）。[schemes] 是主題有的深淺
/// （分深淺的規則照它提醒），[assets] 是清單列出的圖檔（url() 只能指向它們）。
ThemeSheet parseThemeSheet(
  String css, {
  required String id,
  List<String>? schemes,
  Set<String> assets = const {},
  Map<String, TokenSpec> tokens = tokenSpecs,
}) {
  final problems = <ThemeCssProblem>[];
  void report(String rule, String message, [String level = 'error']) =>
      problems.add((rule: rule, level: level, message: message));
  if (css.length > _cssLimit) {
    report('T-04', '样式档超过 ${_cssLimit ~/ 1024} KB');
    return ThemeSheet._(id, const [], problems, '');
  }
  final List<_Node> root;
  try {
    root = _Reader(_stripComments(css)).block(top: true);
  } on FormatException catch (error) {
    report('T-21', '样式档读不懂：${error.message}');
    return ThemeSheet._(id, const [], problems, '');
  }
  final context = _Context(id: id, schemes: schemes, assets: assets, tokens: tokens, report: report);
  final rules = <ThemeCssRule>[];
  var count = 0;
  var order = 0;
  List<String> visit(List<_Node> nodes, {required bool inside, CssMedia? media, String? supports}) {
    final out = <String>[];
    for (final node in nodes) {
      if (node is _AtRule) {
        final name = node.name.toLowerCase();
        if ((name == 'media' || name == 'supports') && !inside) {
          final params = node.params;
          final ok = name == 'media'
              ? _allowedMedia.hasMatch(params) &&
                    RegExp(
                      r'\(\s*([a-z-]+)',
                      caseSensitive: false,
                    ).allMatches(params).every((match) => _mediaFeatures.contains(match[1]!.toLowerCase())) &&
                    params
                        .replaceAll(RegExp(r'\([^)]*\)'), ' ')
                        .split(RegExp(r'[\s,]+'))
                        .where((word) => word.isNotEmpty)
                        .every((word) => _mediaWords.contains(word.toLowerCase()))
              : !_forbidden.hasMatch(params) && !RegExp(r'url\(', caseSensitive: false).hasMatch(params);
          if (!ok) {
            report('T-24', '@$name 的条件不允许：$params');
            continue;
          }
          if (name == 'media' &&
              RegExp('prefers-color-scheme', caseSensitive: false).hasMatch(params) &&
              (schemes?.length ?? 0) > 1) {
            report(
              'T-24',
              '两套都有的主题由这台设备选用哪一套，不一定跟系统一样；分深浅请用 :root[data-theme="$id"][data-scheme="…"]：@media $params',
              'warning',
            );
          }
          final inner = visit(
            node.nodes ?? const [],
            inside: true,
            media: name == 'media' ? CssMedia.parse(params) : media,
            supports: name == 'supports' ? params : supports,
          );
          if (inner.isNotEmpty) out.add('@$name $params {\n${inner.join('\n')}\n}');
          continue;
        }
        report('T-24', '不能用 @$name');
        continue;
      }
      if (node is! _Rule) continue;
      count += 1;
      if (count > _ruleLimit) {
        if (count == _ruleLimit + 1) report('T-04', '样式最多 $_ruleLimit 条规则');
        continue;
      }
      if (node.nodes.any((child) => child is _Rule || child is _AtRule)) {
        report('T-21', '不能用嵌套的写法：${node.selector}');
        continue;
      }
      final selectors = [
        for (final selector in _commaList(node.selector))
          if (_rewriteSelector(selector, context) case final ThemeSelector rewritten) rewritten,
      ];
      if (selectors.isEmpty) continue;
      final interactive = selectors.every((selector) => selector.interactive);
      final declarations = <ThemeDeclaration>[];
      final lines = <String>[];
      for (final child in node.nodes) {
        if (child is! _Decl) continue;
        final value = _checkDeclaration(child, interactive, context);
        if (value == null) continue;
        declarations.add((property: child.prop.toLowerCase(), value: value));
        lines.add('  ${child.prop}: $value;');
      }
      if (lines.isEmpty) continue;
      out.add('${selectors.map((selector) => selector.text).join(',\n')} {\n${lines.join('\n')}\n}');
      rules.add(
        ThemeCssRule(
          selectors: selectors,
          declarations: declarations,
          order: order++,
          media: media,
          supports: supports,
        ),
      );
    }
    return out;
  }

  final style = visit(root, inside: false).join('\n');
  return ThemeSheet._(id, rules, problems, style);
}

class _Context {
  _Context({required this.id, required this.schemes, required this.assets, required this.tokens, required this.report});

  final String id;
  final List<String>? schemes;
  final Set<String> assets;
  final Map<String, TokenSpec> tokens;
  final void Function(String rule, String message, [String level]) report;
}

/// 一條宣告合不合規則（T-22、T-23、T-25）；合格時傳回要用的值。
String? _checkDeclaration(_Decl declaration, bool interactive, _Context context) {
  final property = declaration.prop.toLowerCase();
  final value = declaration.value;
  final where = '$property: $value';
  if (declaration.important) {
    context.report('T-23', '不能用 !important：$where');
    return null;
  }
  if (property.startsWith('--')) {
    final spec = context.tokens[property];
    if (spec == null || !spec.themeable) {
      context.report('T-10', '不能设定这个变量：$property');
      return null;
    }
    // 終端的配色只能寫在 theme.json：那一段這台裝置可以在主題頁整段關掉（「终端配色」）。
    if (property.startsWith('--term-')) {
      context.report('T-10', '终端的配色只能写在 theme.json 的 variants 里：$property');
      return null;
    }
    final problem = checkTokenValue(spec.type, value, context.assets, property);
    if (problem != null) {
      context.report('T-11', '$property：$problem');
      return null;
    }
    return value;
  }
  if (!themeCssProperty(property)) {
    context.report('T-23', '不能用这个属性：$property');
    return null;
  }
  if (_forbidden.hasMatch(value.replaceFirst(RegExp(r'!important$', caseSensitive: false), ''))) {
    context.report('T-11', '值里有不允许的字符：$where');
    return null;
  }
  String? urlProblem;
  walkCss(parseCss(value), (node) {
    if (node is! CssFunction || node.lower != 'url') return;
    final target = stringifyCss(node.nodes)
        .trim()
        .replaceAll(RegExp(r'''^['"]|['"]$'''), '')
        .replaceFirst(RegExp(r'^\./'), '');
    if (!context.assets.contains(target)) urlProblem = 'url() 只能指向 assets 里列出的图档：$target';
  });
  if (urlProblem != null) {
    context.report('T-25', urlProblem!);
    return null;
  }
  if (property == 'opacity' && !((_jsNumber(value) ?? double.nan) >= 0.6)) {
    context.report('T-22', 'opacity 不能低于 0.6：$where');
    return null;
  }
  if (property == 'font-family') {
    final problem = checkFontFamily(value);
    if (problem != null) {
      context.report('T-22', '$problem：$where');
      return null;
    }
  }
  if (property == 'backdrop-filter' || property == '-webkit-backdrop-filter') {
    final problem = checkTokenValue('backdrop', value, context.assets);
    if (problem != null) {
      context.report('T-22', '$problem：$where');
      return null;
    }
  }
  if (property == 'transition') {
    for (final item in value.split(RegExp(r',(?![^(]*\))'))) {
      final words = [for (final node in meaningful(parseCss(item))) node.toString()];
      final target = words
          .where(
            (word) =>
                RegExp(r'^[a-z-]+$').hasMatch(word) &&
                !RegExp(r'^(ease|linear|ease-in|ease-out|ease-in-out|step-start|step-end)$').hasMatch(word),
          )
          .firstOrNull;
      if (target != null && target != 'all' && !themeCssProperty(target)) {
        context.report('T-22', 'transition 只能是允许的外观属性：$where');
        return null;
      }
      for (final word in words) {
        final time = RegExp(r'^(\d+\.?\d*)(ms|s)$').firstMatch(word);
        if (time != null && double.parse(time[1]!) * (time[2] == 's' ? 1000 : 1) > 400) {
          context.report('T-22', 'transition 的时间不能超过 400ms：$where');
          return null;
        }
      }
    }
  }
  if (property == 'transform' && value.trim().toLowerCase() != 'none') {
    if (!interactive) {
      context.report('T-22', 'transform 只能放在 :hover、:active、:focus-visible 里：$where');
      return null;
    }
    for (final node in meaningful(parseCss(value))) {
      final name = node is CssFunction ? node.lower : '';
      final args = node is CssFunction
          ? [for (final child in node.nodes.whereType<CssWord>()) child.value]
          : const <String>[];
      final ok =
          (RegExp(r'^translate(x|y)?$').hasMatch(name) &&
              args.every(
                (arg) =>
                    RegExp(r'^(-?\d*\.?\d+px|0)$').hasMatch(arg) &&
                    (double.tryParse(arg.replaceAll('px', '')) ?? 99).abs() <= 4,
              )) ||
          (RegExp(r'^scale(x|y)?$').hasMatch(name) &&
              args.every((arg) {
                final number = _jsNumber(arg);
                return number != null && number >= 0.95 && number <= 1.05;
              }));
      if (!ok) {
        context.report('T-22', 'transform 只能是 ±4px 以内的 translate 与 0.95–1.05 的 scale：$where');
        return null;
      }
    }
  }
  return value;
}

/// JavaScript 的 `Number(text)`：前後的空白不算，空字串是 0，認不得是 null（NaN）。
double? _jsNumber(String text) {
  final value = text.trim();
  if (value.isEmpty) return 0;
  if (!RegExp(r'^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$').hasMatch(value)) return null;
  return double.parse(value);
}

// ---------------------------------------------------------------------------------------------------------------
// 選擇器的改寫（rewriteSelector）

/// 選擇器檢查並改寫成網頁端的寫法，記成 App 比對用的結構；不合規則傳回 null（並記下問題）。
ThemeSelector? _rewriteSelector(String selector, _Context context) {
  String? failure;
  void fail(String message) => failure ??= message;
  ThemeSelector? result;
  try {
    result = _rewrite(_SelectorReader(selector).list(), context, fail);
  } on FormatException catch (error) {
    fail('选择器读不懂：${error.message}');
  }
  if (failure != null) {
    context.report('T-21', '$failure：$selector');
    return null;
  }
  return result;
}

String _unquote(String? value) => (value ?? '').replaceAll(RegExp(r'''^['"]|['"]$'''), '');

ThemeSelector? _rewrite(List<List<_Sel>> selectors, _Context context, void Function(String) fail) {
  if (selectors.length != 1) {
    fail('一次只改写一个选择器');
    return null;
  }
  final nodes = selectors.single;
  // 照組合子切成一段一段的複合選擇器。
  final compounds = <List<_Sel>>[[]];
  final combinators = <String>[];
  for (final node in nodes) {
    if (node is _SelCombinator) {
      final value = node.value.trim().isEmpty ? ' ' : node.value.trim();
      if (value != ' ' && value != '>') {
        fail('只能用后代（空白）与子元素（>）组合，不能用「$value」');
        return null;
      }
      combinators.add(value);
      compounds.add([]);
    } else {
      compounds.last.add(node);
    }
  }
  final head = compounds.first;
  final rest = compounds.sublist(1);
  // 開頭：:root[data-theme="<id>"]，要分深淺時再接 [data-scheme="light|dark"]。
  final scheme =
      head.length == 3 &&
          head[2] is _SelAttribute &&
          (head[2] as _SelAttribute).attribute == 'data-scheme' &&
          (head[2] as _SelAttribute).operator == '='
      ? _unquote((head[2] as _SelAttribute).value)
      : null;
  final rootOk =
      (head.length == 2 || (head.length == 3 && (scheme == 'light' || scheme == 'dark'))) &&
      head[0] is _SelPseudo &&
      (head[0] as _SelPseudo).value == ':root' &&
      head[1] is _SelAttribute &&
      (head[1] as _SelAttribute).attribute == 'data-theme' &&
      (head[1] as _SelAttribute).operator == '=' &&
      _unquote((head[1] as _SelAttribute).value) == context.id;
  if (!rootOk) {
    fail('选择器要以 :root[data-theme="${context.id}"] 开头，分深浅时再接 [data-scheme="light"] 或 [data-scheme="dark"]（T-20）');
    return null;
  }
  if (scheme != null && context.schemes != null && !context.schemes!.contains(scheme)) {
    context.report('T-20', '这个主题没有 $scheme 这一套，这条规则用不到：${_SelectorReader.print(nodes)}', 'warning');
  }
  if (rest.isEmpty) {
    fail('选择器要选到挂勾（T-21）');
    return null;
  }
  var insideMarkdown = false;
  var insideBubble = false;
  var interactive = false;
  final output = <String>[];
  final built = <ThemeCompound>[];
  // 偽元素（::selection 這類）只能放在最後一段的最後；受保護畫面的排除要接在它前面才有效。
  var element = '';
  for (final (index, compound) in rest.indexed) {
    String? part;
    String? state;
    String? variant;
    String? tag;
    final classes = <String>[];
    final pseudos = <String>[];
    final negations = <_SelPseudo>[];
    for (final node in compound) {
      if (element.isNotEmpty) {
        fail('$element 要放在选择器的最后');
        return null;
      }
      switch (node) {
        case _SelAttribute(:final attribute, :final operator, :final value):
          final text = _unquote(value);
          if (attribute == 'data-part' && operator == '=') {
            if (part != null) {
              fail('一段选择器只能有一个挂勾');
              return null;
            }
            if (!themeParts.containsKey(text)) {
              fail('没有这个挂勾：$text（T-21）');
              return null;
            }
            part = text;
          } else if (attribute == 'data-state' && (operator == '~=' || operator == '=')) {
            if (state != null) {
              fail('一段选择器只能有一个状态');
              return null;
            }
            state = text;
          } else if (attribute == 'data-variant' && operator == '=') {
            if (variant != null) {
              fail('一段选择器只能有一个变化');
              return null;
            }
            variant = text;
          } else {
            fail('不能用这个属性选择器：${node.source}（T-21）');
            return null;
          }
        case _SelPseudo(:final value):
          final name = value.toLowerCase();
          if (_allowedElements.contains(name)) {
            if (index != rest.length - 1) {
              fail('$name 要放在选择器的最后');
              return null;
            }
            element = name;
          } else if (name == ':not') {
            negations.add(node);
          } else if (_allowedPseudo.contains(name)) {
            if (name != ':disabled') interactive = true;
            classes.add(name);
            pseudos.add(name);
          } else {
            fail('不能用 $name（T-21）');
            return null;
          }
        case _SelTag(:final value):
          final name = value.toLowerCase();
          if (!(insideMarkdown && markdownTags.contains(name)) && !(insideBubble && name == 'a')) {
            fail('只有在 [data-part="markdown"] 里面能选正文的标签、[data-part="bubble-user"] 里面能选 a：$value（T-21）');
            return null;
          }
          tag = name;
        default:
          final text = node.source.trim();
          fail('不能用 ${text.isEmpty ? node.kind : text}（class、id、* 都不行，T-21）');
          return null;
      }
    }
    if (tag != null && (part != null || state != null || variant != null)) {
      fail('标签不能跟挂勾写在同一段');
      return null;
    }
    if (tag == null && part == null) {
      fail('每一段都要选一个挂勾（[data-part="…"]）（T-21）');
      return null;
    }
    final spec = part == null ? null : themeParts[part];
    String apply(String base, String? extra, String kind, String? name) {
      if (name == null) return base;
      if (extra == null) {
        fail('挂勾 $part 没有$kind「$name」');
        return base;
      }
      return extra.startsWith('&')
          ? base.split(',').map((piece) => piece.trim() + extra.substring(1)).join(', ')
          : extra;
    }

    String select(String? stateName, String? variantName) {
      var base = apply(spec!.selector, spec.states[stateName ?? ''], '状态', stateName);
      base = apply(base, spec.variants[variantName ?? ''], '变化', variantName);
      return base;
    }

    // :not() 裡只能寫狀態：:hover 這類，或這個挂勾的 data-state、data-variant。
    final notGroups = <List<ThemeNegation>>[];
    for (final negation in negations) {
      final options = <String>[];
      final group = <ThemeNegation>[];
      for (final option in negation.args ?? const <List<_Sel>>[]) {
        String? notState;
        String? notVariant;
        final pseudo = <String>[];
        for (final inner in option) {
          final value = inner is _SelAttribute ? _unquote(inner.value) : '';
          if (inner is _SelPseudo && _allowedPseudo.contains(inner.value.toLowerCase())) {
            pseudo.add(inner.value.toLowerCase());
          } else if (spec != null &&
              inner is _SelAttribute &&
              inner.attribute == 'data-state' &&
              (inner.operator == '~=' || inner.operator == '=') &&
              notState == null) {
            notState = value;
          } else if (spec != null &&
              inner is _SelAttribute &&
              inner.attribute == 'data-variant' &&
              inner.operator == '=' &&
              notVariant == null) {
            notVariant = value;
          } else {
            fail(':not() 里只能写 :hover、:active、:focus-visible、:disabled 与这个挂勾的状态、变化：${negation.source}（T-21）');
            return null;
          }
        }
        if (pseudo.isEmpty && notState == null && notVariant == null) {
          fail(':not() 不能是空的：${negation.source}（T-21）');
          return null;
        }
        final states = notState != null || notVariant != null ? ':is(${select(notState, notVariant)})' : '';
        options.add(states + pseudo.join());
        group.add(ThemeNegation(state: notState, variant: notVariant, pseudos: pseudo));
      }
      classes.add(':not(${options.join(', ')})');
      notGroups.add(group);
    }
    final last = index == rest.length - 1;
    final guard = last ? _protected : '';
    built.add(
      ThemeCompound(part: part, tag: tag, state: state, variant: variant, pseudos: pseudos, negations: notGroups),
    );
    if (tag != null) {
      output.add(tag + classes.join() + guard + element);
      continue;
    }
    if (part == 'markdown') insideMarkdown = true;
    if (part == 'bubble-user') insideBubble = true;
    output.add(':is(${select(state, variant)})${classes.join()}$guard$element');
  }
  var text = ':root[data-theme="${context.id}"]${scheme != null ? '[data-scheme="$scheme"]' : ''}';
  for (final (index, piece) in output.indexed) {
    text += '${combinators[index] == '>' ? ' > ' : ' '}$piece';
  }
  return ThemeSelector(
    text: text,
    scheme: scheme,
    compounds: built,
    childOf: [false, for (final combinator in combinators.skip(1)) combinator == '>'],
    pseudoElement: element.isEmpty ? null : element,
    specificity: selectorSpecificity(text),
    interactive: interactive,
  );
}

// ---------------------------------------------------------------------------------------------------------------
// 權重

/// 一個選擇器的權重（CSS Selectors 4：id 數、class／屬性／偽類數、標籤／偽元素數，合成 a·10⁶ + b·10³ + c）；`:is()`、`:not()`
/// 取裡面選擇器清單最大的，`:where()` 是 0。
int selectorSpecificity(String selector) {
  final list = _SelectorReader(selector).list();
  var best = 0;
  for (final nodes in list) {
    final value = _specificityOf(nodes);
    if (value > best) best = value;
  }
  return best;
}

int _specificityOf(List<_Sel> nodes) {
  var total = 0;
  for (final node in nodes) {
    switch (node) {
      case _SelAttribute():
        total += 1000;
      case _SelPseudo(:final value, :final args):
        final name = value.toLowerCase();
        if (name.startsWith('::')) {
          total += 1;
        } else if (name == ':where') {
          // 0
        } else if (name == ':is' || name == ':not' || name == ':matches' || name == ':has') {
          var best = 0;
          for (final option in args ?? const <List<_Sel>>[]) {
            final value = _specificityOf(option);
            if (value > best) best = value;
          }
          total += best;
        } else {
          total += 1000;
        }
      case _SelTag():
        total += 1;
      case _SelOther(:final kind):
        if (kind == 'class') total += 1000;
        if (kind == 'id') total += 1000000;
      case _SelCombinator():
        break;
    }
  }
  return total;
}

// ---------------------------------------------------------------------------------------------------------------
// @media

/// `@media` 的條件（主題能寫的那幾個特徵），照這台裝置的狀態算成立不成立。
@immutable
class CssMedia {
  const CssMedia._(this.text, this._queries);

  /// 原文。
  final String text;

  /// 逗號分開的每一個（任一個成立就成立）；每一個是好幾個條件都成立，`not` 開頭的整個反過來。
  final List<({bool not, List<_MediaTest> tests, bool or})> _queries;

  static CssMedia parse(String params) {
    final queries = <({bool not, List<_MediaTest> tests, bool or})>[];
    for (final raw in _commaList(params)) {
      var not = false;
      var or = false;
      final tests = <_MediaTest>[];
      final pattern = RegExp(r'\(([^)]*)\)|([a-zA-Z-]+)');
      for (final match in pattern.allMatches(raw)) {
        final word = match[2]?.toLowerCase();
        if (word != null) {
          if (word == 'not') not = true;
          if (word == 'or') or = true;
          // only、screen、all、and：不影響（screen、all 一定成立）。
          continue;
        }
        final inner = match[1]!;
        final colon = inner.indexOf(':');
        final name = (colon < 0 ? inner : inner.substring(0, colon)).trim().toLowerCase();
        final value = colon < 0 ? null : inner.substring(colon + 1).trim().toLowerCase();
        tests.add(_MediaTest(name, value));
      }
      queries.add((not: not, tests: tests, or: or));
    }
    return CssMedia._(params, queries);
  }

  /// 在 [env] 底下成不成立。
  bool matches(MediaEnv env) {
    for (final query in _queries) {
      final results = [for (final test in query.tests) test.matches(env)];
      final all = query.or ? results.any((value) => value) : results.every((value) => value);
      if (query.not ? !all : all) return true;
    }
    return false;
  }

  /// 條件裡用到哪些（快取的鍵只放用得到的）。
  Set<String> get features => {
    for (final query in _queries)
      for (final test in query.tests) test.name,
  };
}

class _MediaTest {
  const _MediaTest(this.name, this.value);

  final String name;
  final String? value;

  bool matches(MediaEnv env) {
    switch (name) {
      case 'hover':
        return value == null || value == 'hover' ? env.hover : value == 'none' && !env.hover;
      case 'pointer':
        return switch (value) {
          null => true,
          'fine' => env.finePointer,
          'coarse' => !env.finePointer,
          _ => false,
        };
      case 'prefers-reduced-motion':
        return switch (value) {
          null || 'reduce' => env.reducedMotion,
          'no-preference' => !env.reducedMotion,
          _ => false,
        };
      case 'prefers-color-scheme':
        return switch (value) {
          'dark' => env.systemDark,
          'light' => !env.systemDark,
          _ => false,
        };
      case 'min-width' || 'max-width':
        final match = RegExp(r'^(\d*\.?\d+)(px|em|rem)?$').firstMatch(value ?? '');
        if (match == null) return false;
        final number = double.parse(match[1]!);
        final px = match[2] == 'em' || match[2] == 'rem' ? number * 16 : number;
        if (match[2] == null && number != 0) return false;
        return name == 'min-width' ? env.width >= px : env.width <= px;
      default:
        return false;
    }
  }
}

/// `@media` 看的那幾件事（照這台裝置與現在的畫面）。
@immutable
class MediaEnv {
  const MediaEnv({
    this.hover = false,
    this.finePointer = false,
    this.reducedMotion = false,
    this.systemDark = false,
    this.width = 402,
  });

  /// `(hover: hover)`：用滑鼠（電腦）。
  final bool hover;

  /// `(pointer: fine)`。
  final bool finePointer;

  /// `(prefers-reduced-motion: reduce)`：系統要求減少動態效果。
  final bool reducedMotion;

  /// `(prefers-color-scheme: dark)`：系統的深淺（不一定是這台裝置選的那一套）。
  final bool systemDark;

  /// 視窗的寬（CSS 像素，`min-width`、`max-width` 照它）。
  final double width;

  @override
  bool operator ==(Object other) =>
      other is MediaEnv &&
      other.hover == hover &&
      other.finePointer == finePointer &&
      other.reducedMotion == reducedMotion &&
      other.systemDark == systemDark &&
      other.width == width;

  @override
  int get hashCode => Object.hash(hover, finePointer, reducedMotion, systemDark, width);
}

/// 照 postcss 的 list.comma：最外層的逗號切開（括號、引號裡的不切），每段去掉前後空白。
List<String> _commaList(String text) {
  final out = <String>[];
  var depth = 0;
  String? quote;
  var start = 0;
  for (var index = 0; index < text.length; index++) {
    final char = text[index];
    if (quote != null) {
      if (char == '\\') {
        index++;
      } else if (char == quote) {
        quote = null;
      }
      continue;
    }
    if (char == '"' || char == "'") {
      quote = char;
    } else if (char == '(' || char == '[') {
      depth++;
    } else if (char == ')' || char == ']') {
      depth--;
    } else if (char == ',' && depth == 0) {
      out.add(text.substring(start, index).trim());
      start = index + 1;
    }
  }
  out.add(text.substring(start).trim());
  return [
    for (final piece in out)
      if (piece.isNotEmpty) piece,
  ];
}

// ---------------------------------------------------------------------------------------------------------------
// 樣式檔的讀法（postcss 的子集：註解、@ 規則、規則與宣告）

sealed class _Node {}

class _AtRule extends _Node {
  _AtRule(this.name, this.params, this.nodes);

  final String name;
  final String params;

  /// 沒有大括號的（`@import …;`）是 null。
  final List<_Node>? nodes;
}

class _Rule extends _Node {
  _Rule(this.selector, this.nodes);

  final String selector;
  final List<_Node> nodes;
}

class _Decl extends _Node {
  _Decl(this.prop, this.value, this.important);

  final String prop;
  final String value;
  final bool important;
}

/// 拿掉註解（字串裡的照留）；註解沒收尾時讀不懂。
String _stripComments(String css) {
  final out = StringBuffer();
  String? quote;
  for (var index = 0; index < css.length; index++) {
    final char = css[index];
    if (quote != null) {
      out.write(char);
      if (char == '\\' && index + 1 < css.length) {
        out.write(css[++index]);
      } else if (char == quote) {
        quote = null;
      }
      continue;
    }
    if (char == '"' || char == "'") {
      quote = char;
      out.write(char);
      continue;
    }
    if (char == '/' && index + 1 < css.length && css[index + 1] == '*') {
      final end = css.indexOf('*/', index + 2);
      if (end < 0) throw const FormatException('注释没有结尾');
      index = end + 1;
      continue;
    }
    out.write(char);
  }
  return out.toString();
}

class _Reader {
  _Reader(this.text);

  final String text;
  var _at = 0;

  static bool _space(String char) => char == ' ' || char == '\n' || char == '\t' || char == '\r' || char == '\f';

  void _skipSpace() {
    while (_at < text.length && _space(text[_at])) {
      _at++;
    }
  }

  /// 往後讀到 [stops] 裡的一個字（字串、括號裡的不算）；讀到最後是空字串。
  String _scan(Set<String> stops) {
    var depth = 0;
    String? quote;
    while (_at < text.length) {
      final char = text[_at];
      if (quote != null) {
        if (char == '\\') {
          _at++;
        } else if (char == quote) {
          quote = null;
        }
      } else if (char == '"' || char == "'") {
        quote = char;
      } else if (char == '(' || char == '[') {
        depth++;
      } else if (char == ')' || char == ']') {
        if (depth > 0) depth--;
      } else if (depth == 0 && stops.contains(char)) {
        return char;
      }
      _at++;
    }
    if (quote != null) throw const FormatException('字串没有结尾');
    return '';
  }

  List<_Node> block({required bool top}) {
    final out = <_Node>[];
    while (true) {
      _skipSpace();
      if (_at >= text.length) {
        if (!top) throw const FormatException('大括号没有结尾');
        return out;
      }
      final char = text[_at];
      if (char == '}') {
        if (top) throw const FormatException('多出的 }');
        _at++;
        return out;
      }
      if (char == ';') {
        _at++;
        continue;
      }
      if (char == '@') {
        out.add(_atRule());
        continue;
      }
      final start = _at;
      final stop = _scan(const {'{', ';', '}'});
      final head = text.substring(start, _at);
      if (stop == '{') {
        _at++;
        out.add(_Rule(head.trim(), block(top: false)));
        continue;
      }
      if (stop == ';') _at++;
      out.add(_declaration(head));
    }
  }

  _Node _atRule() {
    _at++;
    final start = _at;
    while (_at < text.length && RegExp(r'[-\w]').hasMatch(text[_at])) {
      _at++;
    }
    final name = text.substring(start, _at);
    final paramsStart = _at;
    final stop = _scan(const {'{', ';', '}'});
    final params = text.substring(paramsStart, _at).trim();
    if (stop == '{') {
      _at++;
      return _AtRule(name, params, block(top: false));
    }
    if (stop == ';') _at++;
    return _AtRule(name, params, null);
  }

  _Decl _declaration(String raw) {
    final text = raw.trim();
    final colon = text.indexOf(':');
    if (colon <= 0) throw FormatException('读不懂：$text');
    final prop = text.substring(0, colon).trim();
    if (!RegExp(r'^-{0,2}[A-Za-z_][-\w]*$').hasMatch(prop)) throw FormatException('读不懂：$text');
    var value = text.substring(colon + 1).trim();
    var important = false;
    final match = RegExp(r'!\s*important\s*$', caseSensitive: false).firstMatch(value);
    if (match != null) {
      important = true;
      value = value.substring(0, match.start).trim();
    }
    return _Decl(prop, value, important);
  }
}

// ---------------------------------------------------------------------------------------------------------------
// 選擇器的讀法（postcss-selector-parser 的子集）

sealed class _Sel {
  const _Sel(this.source);

  /// 原文（錯誤訊息用）。
  final String source;

  String get kind;
}

class _SelAttribute extends _Sel {
  const _SelAttribute(super.source, this.attribute, this.operator, this.value);

  final String attribute;
  final String? operator;

  /// 去掉引號的值。
  final String? value;

  @override
  String get kind => 'attribute';
}

class _SelPseudo extends _Sel {
  const _SelPseudo(super.source, this.value, this.args);

  /// 帶冒號的名稱（`:hover`、`::selection`）。
  final String value;

  /// `:not(…)`、`:is(…)` 這類裡面的選擇器清單；其他帶括號的照原文、沒有括號的是 null。
  final List<List<_Sel>>? args;

  @override
  String get kind => 'pseudo';
}

class _SelTag extends _Sel {
  const _SelTag(super.source, this.value);

  final String value;

  @override
  String get kind => 'tag';
}

class _SelOther extends _Sel {
  const _SelOther(super.source, this.kind);

  @override
  final String kind;
}

class _SelCombinator extends _Sel {
  const _SelCombinator(super.source, this.value);

  final String value;

  @override
  String get kind => 'combinator';
}

class _SelectorReader {
  _SelectorReader(this.text);

  final String text;
  var _at = 0;

  static final _ident = RegExp(r'[-\w\u00a0-\uffff]');
  static const _selectorFunctions = {':not', ':is', ':where', ':matches', ':has'};

  /// 印回原文（錯誤訊息用）。
  static String print(List<_Sel> nodes) => nodes.map((node) => node.source).join();

  /// 逗號分開的選擇器清單。
  List<List<_Sel>> list() => [for (final piece in _commaList(text)) _SelectorReader(piece)._one()];

  String _identifier() {
    final start = _at;
    while (_at < text.length && (_ident.hasMatch(text[_at]) || text[_at] == '\\')) {
      if (text[_at] == '\\') _at++;
      _at++;
    }
    return text.substring(start, _at);
  }

  List<_Sel> _one() {
    final out = <_Sel>[];
    bool space(String char) => char == ' ' || char == '\n' || char == '\t' || char == '\r' || char == '\f';
    while (_at < text.length) {
      final char = text[_at];
      if (space(char) || char == '>' || char == '+' || char == '~') {
        final start = _at;
        var value = ' ';
        while (_at < text.length && (space(text[_at]) || '>+~'.contains(text[_at]))) {
          if (!space(text[_at])) {
            if (value != ' ') throw FormatException('组合子重复：${text.substring(start)}');
            value = text[_at];
          }
          _at++;
        }
        // 開頭與結尾的空白不算組合子。
        if (value == ' ' && (out.isEmpty || _at >= text.length)) continue;
        if (out.isEmpty || out.last is _SelCombinator) throw FormatException('组合子的位置不对：$text');
        out.add(_SelCombinator(text.substring(start, _at), value));
        continue;
      }
      final start = _at;
      if (char == '[') {
        _at++;
        var depth = 1;
        String? quote;
        while (_at < text.length && depth > 0) {
          final inner = text[_at];
          if (quote != null) {
            if (inner == '\\') {
              _at++;
            } else if (inner == quote) {
              quote = null;
            }
          } else if (inner == '"' || inner == "'") {
            quote = inner;
          } else if (inner == ']') {
            depth--;
          }
          _at++;
        }
        if (depth > 0) throw FormatException('方括号没有结尾：$text');
        final body = text.substring(start + 1, _at - 1).trim();
        final match = RegExp(
          r'''^([-\w]+)\s*(?:([~|^$*]?=)\s*("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|[^\s"']+)(?:\s+[iIsS])?)?$''',
        ).firstMatch(body);
        if (match == null) throw FormatException('属性选择器读不懂：[$body]');
        out.add(
          _SelAttribute(text.substring(start, _at), match[1]!, match[2], match[3] == null ? null : _unquote(match[3])),
        );
        continue;
      }
      if (char == ':') {
        _at++;
        var name = ':';
        if (_at < text.length && text[_at] == ':') {
          _at++;
          name = '::';
        }
        name += _identifier();
        List<List<_Sel>>? args;
        if (_at < text.length && text[_at] == '(') {
          final open = _at;
          var depth = 0;
          String? quote;
          while (_at < text.length) {
            final inner = text[_at];
            if (quote != null) {
              if (inner == '\\') {
                _at++;
              } else if (inner == quote) {
                quote = null;
              }
            } else if (inner == '"' || inner == "'") {
              quote = inner;
            } else if (inner == '(') {
              depth++;
            } else if (inner == ')') {
              depth--;
              if (depth == 0) break;
            }
            _at++;
          }
          if (_at >= text.length) throw FormatException('括号没有结尾：$text');
          final body = text.substring(open + 1, _at);
          _at++;
          // 空的括號是一個空的選擇器（`:not()` 照網頁端算成空的那一種，驗證時擋下）。
          args = !_selectorFunctions.contains(name.toLowerCase())
              ? const []
              : body.trim().isEmpty
              ? [<_Sel>[]]
              : _SelectorReader(body).list();
        }
        out.add(_SelPseudo(text.substring(start, _at), name, args));
        continue;
      }
      if (char == '.' || char == '#') {
        _at++;
        _identifier();
        out.add(_SelOther(text.substring(start, _at), char == '.' ? 'class' : 'id'));
        continue;
      }
      if (char == '*' || char == '&') {
        _at++;
        out.add(_SelOther(char, char == '*' ? 'universal' : 'nesting'));
        continue;
      }
      if (_ident.hasMatch(char) || char == '\\') {
        final name = _identifier();
        out.add(_SelTag(name, name));
        continue;
      }
      throw FormatException('读不懂「$char」：$text');
    }
    return out;
  }
}
