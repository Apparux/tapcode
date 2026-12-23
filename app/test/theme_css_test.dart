// 主題第五步的掛勾樣式（theme.css）：過濾與改寫跟網頁端逐字比（test/fixtures/theme_css.json，由 tool/spec/theme-css.mjs 從
// scripts/theme-check/themeCheck.ts 產生）、權重、層疊（狀態、深淺、@media、var()、簡寫、子孫組合子）、受保護的畫面、主題頁
// 寫的「还没套用的部分」。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/theme/theme_css.dart';
import 'package:tap_code/theme/theme_parts.dart';

final _fixture = jsonDecode(File('test/fixtures/theme_css.json').readAsStringSync()) as Map<String, dynamic>;

Map<String, dynamic> _theme(String id) => (_fixture['themes'] as Map<String, dynamic>)[id] as Map<String, dynamic>;

List<String> _schemesOf(Map<String, dynamic> manifest) => [
  for (final scheme in const ['light', 'dark'])
    if ((manifest['variants'] as Map).containsKey(scheme)) scheme,
];

ThemeSheet _sheetOf(String id) {
  final theme = _theme(id);
  final manifest = theme['manifest'] as Map<String, dynamic>;
  return parseThemeSheet(
    theme['css'] as String,
    id: id,
    schemes: _schemesOf(manifest),
    assets: {...?(manifest['assets'] as List?)?.cast<String>()},
  );
}

/// 試驗用的主題（probe）的一份樣式。
ThemeSheet _probe(String css, {List<String> schemes = const ['light', 'dark']}) =>
    parseThemeSheet(css, id: 'probe', schemes: schemes, assets: const {'assets/bg.png'});

const _root = ":root[data-theme='probe']";

/// 根元素的設計變數（測試用：只認得幾個）。
String? _rootVars(String token) => const {
  '--brand': '#635bff',
  '--fg': '#111111',
  '--border': '#e3e8ee',
  '--composer-shadow': '0 1px 2px rgb(0 0 0 / 0.1)',
  '--radius-pill': '999px',
  '--bg': '#ffffff',
  '--ease': 'cubic-bezier(0.22, 1, 0.36, 1)',
}[token];

ThemeParts _parts(ThemeSheet sheet, {bool dark = false}) => ThemeParts(sheet, dark: dark, root: _rootVars);

PartStyle _resolve(ThemeParts parts, List<PartNode> chain, {MediaEnv env = const MediaEnv(), String? pseudo}) =>
    parts.resolve(chain, env: env, pseudoElement: pseudo);

void main() {
  group('過濾與改寫：跟網頁端逐字一樣', () {
    for (final id in (_fixture['themes'] as Map).keys) {
      test('預設主題 $id', () {
        final theme = _theme(id);
        final sheet = _sheetOf(id);
        expect(sheet.style, theme['style']);
        expect(
          [for (final problem in sheet.problems) '${problem.rule} ${problem.level}'],
          [for (final problem in theme['problems'] as List) '${problem['rule']} ${problem['level']}'],
        );
      });
    }
    for (final entry in (_fixture['cases'] as List).cast<Map<String, dynamic>>()) {
      test('寫法：${entry['name']}', () {
        final sheet = parseThemeSheet(
          entry['css'] as String,
          id: 'probe',
          schemes: (entry['schemes'] as List).cast<String>(),
          assets: {...(entry['assets'] as List).cast<String>()},
        );
        expect(sheet.style, entry['style']);
        expect(
          [for (final problem in sheet.problems) '${problem.rule} ${problem.level}'],
          [for (final problem in entry['problems'] as List) '${problem['rule']} ${problem['level']}'],
          reason: [for (final problem in sheet.problems) problem.message].join('\n'),
        );
      });
    }
  });

  group('權重（照網頁端改寫之後的選擇器）', () {
    test('類別、屬性、偽類、標籤與 :is()、:not() 取最大的', () {
      expect(selectorSpecificity('.a'), 1000);
      expect(selectorSpecificity('a'), 1);
      expect(selectorSpecificity(':root[data-theme="x"]'), 2000);
      expect(selectorSpecificity(':is(.a, .b c)'), 1001);
      expect(selectorSpecificity(':not([data-protected], [data-protected] *)'), 1000);
      expect(selectorSpecificity(':where(.a .b)'), 0);
      expect(selectorSpecificity('#x .a::selection'), 1001001);
      expect(selectorSpecificity("input[role='switch']:checked"), 2001);
    });

    test('改寫之後的權重：狀態整個換掉的（氣泡的 queued、送出鍵的 blocked）照換上的算', () {
      final sheet = _probe('''
$_root [data-part='button'] { color: red; }
$_root [data-part='button']:not([data-variant='danger'], [data-variant='primary']) { color: blue; }
$_root [data-part='bubble-user'][data-state~='queued'] { color: green; }
$_root [data-part='send-button'][data-state~='blocked'] { color: green; }
$_root [data-part='markdown'] pre code { color: inherit; }
''');
      final specificities = [for (final rule in sheet.rules) rule.selectors.single.specificity];
      // :root、[data-theme]、:is(.button)、排除受保護的 :not(…)。
      expect(specificities[0], 4000);
      // :not(:is(.button.is-quiet-danger), :is(.button.is-primary)) 是 (0,2,0)。
      expect(specificities[1], 6000);
      // :is(.chat-user.is-queued .bubble) 是 (0,3,0)。
      expect(specificities[2], 6000);
      expect(specificities[3], 6000);
      // :is(.md) pre code：兩個標籤。
      expect(specificities[4], 4002);
    });
  });

  group('層疊', () {
    test('同一個元素：權重大的贏，一樣大的照先後；狀態與變化照元件報的', () {
      final parts = _parts(_sheetOf('apple-style'), dark: true);
      final plain = _resolve(parts, [const PartNode('button')]);
      expect(plain['border-top-color'], '#424245');
      expect(plain['border-top-left-radius'], '999px', reason: 'var(--radius-pill) 照根元素代換');
      // 深色的主要按鈕：[data-variant='primary'] 的規則權重比較大，框是透明的。
      final primary = _resolve(parts, [
        const PartNode('button', variants: {'primary', 'small'}),
      ]);
      expect(primary['border-top-color'], 'transparent');
      // 按著（:active）才縮。
      expect(plain['transform'], isNull);
      expect(_resolve(parts, [const PartNode('button', active: true)])['transform'], 'scale(0.98)');
      expect(_resolve(parts, [const PartNode('button', active: true, disabled: true)])['transform'], isNull);
    });

    test('深淺：只在另一套的規則不算', () {
      final light = _resolve(_parts(_sheetOf('apple-style')), [const PartNode('button')]);
      expect(light['border-top-color'], '#d2d2d7');
      final dark = _resolve(_parts(_sheetOf('apple-style'), dark: true), [const PartNode('button')]);
      expect(dark['border-top-color'], '#424245');
    });

    test(':not() 裡的變化與狀態；滑過只在規則寫了的那一種', () {
      final parts = _parts(_sheetOf('stripe-style'));
      final plain = _resolve(parts, [const PartNode('button')]);
      expect(plain['box-shadow'], '0 1px 2px rgb(0 0 0 / 0.05)');
      final danger = _resolve(parts, [
        const PartNode('button', variants: {'danger'}),
      ]);
      expect(danger['box-shadow'], isNull, reason: '安靜的危險按鈕照核心，不加陰影');
      final primary = _resolve(parts, [
        const PartNode('button', variants: {'primary'}),
      ]);
      expect(primary['box-shadow'], contains('rgb(99 91 255 / 0.4)'));
      // 滑過：@media (hover: hover) 只給滑鼠。
      final touch = _resolve(parts, [const PartNode('button', hover: true)]);
      expect(touch['box-shadow'], '0 1px 2px rgb(0 0 0 / 0.05)');
      expect(touch['background-color'], isNull, reason: '一般按鈕滑過不換底（只有主要按鈕換）');
      final mouse = _resolve(parts, [
        const PartNode('button', hover: true),
      ], env: const MediaEnv(hover: true, finePointer: true));
      expect(mouse['box-shadow'], contains('0 4px 10px'));
      expect(mouse['transform'], 'translateY(-1px)');
      final reduced = _resolve(parts, [
        const PartNode('button', hover: true),
      ], env: const MediaEnv(hover: true, finePointer: true, reducedMotion: true));
      expect(reduced['transform'], isNull, reason: '要求減少動態效果時不浮起');
      // 按下排在滑過後面，蓋過去。
      final pressed = _resolve(parts, [
        const PartNode('button', hover: true, active: true),
      ], env: const MediaEnv(hover: true, finePointer: true));
      expect(pressed['box-shadow'], 'inset 0 1px 2px rgb(0 0 0 / 0.1)');
      expect(pressed['transform'], 'scale(0.98)');
    });

    test('簡寫拆成分項：後寫的分項蓋過先寫的簡寫', () {
      final parts = _parts(_sheetOf('kinetic-constructivism'));
      final quiet = _resolve(parts, [
        const PartNode('button', variants: {'danger'}),
      ]);
      // border: 2px solid #17130e，再由 [data-variant='danger'] 的 border-color 蓋掉顏色。
      expect(quiet['border-left-width'], '2px');
      expect(quiet['border-left-style'], 'solid');
      expect(quiet['border-left-color'], '#e0231b');
      final topbar = _resolve(parts, [const PartNode('topbar')]);
      expect(topbar['border-bottom-width'], '2px');
      expect(topbar['border-top-width'], isNull, reason: 'border-bottom 只換下面那一邊');
      final composer = _resolve(parts, [
        const PartNode('composer', states: {'focused'}),
      ]);
      expect(composer['border-top-width'], '2px');
      expect(composer['box-shadow'], 'inset 6px 0 0 #e0231b');
    });

    test('Markdown 裡的標籤：pre 裡的 code 照子孫組合子，權重比較大', () {
      final parts = _parts(_sheetOf('notion-style'));
      const markdown = PartNode('markdown');
      final inline = _resolve(parts, [markdown, const PartNode.tag('p'), const PartNode.tag('code')]);
      expect(inline['color'], '#c4302b');
      expect(inline['border-top-left-radius'], '3px');
      final block = _resolve(parts, [markdown, const PartNode.tag('pre'), const PartNode.tag('code')]);
      expect(block['color'], 'inherit');
      expect(block.colorOf('color', inherited: const Color(0xff123456)), const Color(0xff123456));
      final link = _resolve(parts, [markdown, const PartNode.tag('p'), const PartNode.tag('a')]);
      expect(link['text-decoration-color'], 'rgb(55 53 47 / 0.4)');
      final hovered = _resolve(parts, [markdown, const PartNode.tag('p'), const PartNode.tag('a', hover: true)]);
      expect(hovered['text-decoration-color'], '#37352f');
      final quote = _resolve(parts, [markdown, const PartNode.tag('blockquote')]);
      expect(quote.colorOf('border-left-color', current: const Color(0xff222222)), const Color(0xff222222));
    });

    test('子孫與子元素組合子照外層的掛勾', () {
      final sheet = _probe('''
$_root [data-part='sidebar'] [data-part='button'] { color: red; }
$_root [data-part='sidebar'] > [data-part='sidebar-head'] { color: blue; }
$_root [data-part='markdown'] > p { color: green; }
''');
      final parts = _parts(sheet);
      expect(_resolve(parts, [const PartNode('button')])['color'], isNull);
      expect(
        _resolve(parts, [const PartNode('sidebar'), const PartNode('sidebar-row'), const PartNode('button')])['color'],
        'red',
      );
      expect(_resolve(parts, [const PartNode('sidebar'), const PartNode('sidebar-head')])['color'], 'blue');
      expect(
        _resolve(parts, [
          const PartNode('sidebar'),
          const PartNode('sidebar-row'),
          const PartNode('sidebar-head'),
        ])['color'],
        isNull,
        reason: '子元素組合子只看外面那一層',
      );
      expect(_resolve(parts, [const PartNode('markdown'), const PartNode.tag('p')])['color'], 'green');
      expect(
        _resolve(parts, [
          const PartNode('markdown'),
          const PartNode.tag('blockquote'),
          const PartNode.tag('p'),
        ])['color'],
        isNull,
      );
    });

    test('var() 照根元素與外層的自訂屬性代換；引用不到又沒有後備的那一條不算', () {
      final sheet = _probe('''
$_root [data-part='sidebar'] { --brand: #ff0000; }
$_root [data-part='button'] { color: var(--brand); border-color: var(--nothing-here, #00ff00); }
$_root [data-part='chip'] { color: var(--brand); box-shadow: 0 0 0 3px red, var(--composer-shadow); }
''');
      final parts = _parts(sheet);
      expect(_resolve(parts, [const PartNode('button')])['color'], '#635bff');
      expect(_resolve(parts, [const PartNode('sidebar'), const PartNode('button')])['color'], '#ff0000');
      expect(_resolve(parts, [const PartNode('button')])['border-top-color'], '#00ff00');
      final chip = _resolve(parts, [const PartNode('chip')]);
      expect(chip['box-shadow']!.replaceAll(', ', ','), '0 0 0 3px red,0 1px 2px rgb(0 0 0 / 0.1)');
      expect(chip.shadows!.outer, hasLength(2));
      expect(_resolve(parts, [const PartNode('sidebar')]).custom, {'--brand': '#ff0000'});
    });

    test('偽元素的規則只在算那種偽元素時用', () {
      final parts = _parts(_sheetOf('kinetic-constructivism'));
      const markdown = PartNode('markdown');
      final chain = [markdown, const PartNode.tag('pre'), const PartNode.tag('code')];
      expect(_resolve(parts, chain)['color'], isNull);
      expect(_resolve(parts, chain, pseudo: '::selection')['color'], '#17130e');
    });

    test('@media 的條件', () {
      final media = CssMedia.parse('(hover: hover) and (prefers-reduced-motion: no-preference)');
      expect(media.matches(const MediaEnv(hover: true)), isTrue);
      expect(media.matches(const MediaEnv(hover: true, reducedMotion: true)), isFalse);
      expect(media.matches(const MediaEnv()), isFalse);
      expect(CssMedia.parse('(min-width: 600px), (max-width: 300px)').matches(const MediaEnv(width: 402)), isFalse);
      expect(CssMedia.parse('(min-width: 600px), (max-width: 300px)').matches(const MediaEnv(width: 1280)), isTrue);
      expect(CssMedia.parse('not all and (pointer: coarse)').matches(const MediaEnv(finePointer: true)), isTrue);
      expect(CssMedia.parse('not all and (pointer: coarse)').matches(const MediaEnv()), isFalse);
      expect(CssMedia.parse('(prefers-color-scheme: dark)').matches(const MediaEnv(systemDark: true)), isTrue);
    });

    test('值解成顏色、長度、陰影、transform、transition 與字', () {
      final parts = _parts(_sheetOf('kinetic-constructivism'));
      final label = _resolve(parts, [const PartNode('label')]);
      expect(label.letterSpacing(10), closeTo(0.6, 1e-9));
      expect(label.textCase?.name, 'uppercase');
      expect(label.numeric, isNotEmpty);
      expect(label.fontFamily, startsWith("'Space Mono'"));
      final greeting = _resolve(parts, [const PartNode('greeting')]);
      expect(greeting.fontWeight, FontWeight.w900);
      final decoration = greeting.decoration(fontSize: 20)!;
      expect(decoration.lines, ['underline']);
      expect(decoration.thickness, closeTo(5.6, 1e-9));
      expect(decoration.offset, closeTo(6.4, 1e-9));
      expect(decoration.color, const Color(0xffe0231b));
      final stripe = _parts(_sheetOf('stripe-style'));
      final button = _resolve(stripe, [const PartNode('button', active: true)]);
      expect(button.transform, (translate: Offset.zero, scaleX: 0.98, scaleY: 0.98));
      final transition = button.transitionOf('transform')!;
      expect(transition.duration, const Duration(milliseconds: 200));
      final shadows = button.shadows!;
      expect(shadows.outer, isEmpty);
      expect(shadows.inset.single.offset, const Offset(0, 1));
      expect(button.transitionOf('opacity'), isNull);
    });
  });

  group('套用', () {
    test('checkTheme 帶著原文時過濾成 sheet；不合規則的算問題，合規則的照樣套', () {
      final manifest = _theme('apple-style')['manifest'];
      final without = checkTheme('apple-style', manifest);
      expect(without.sheet, isNull);
      final build = checkTheme('apple-style', manifest, css: _theme('apple-style')['css'] as String);
      expect(build.sheet!.rules, isNotEmpty);
      expect(build.ok, isTrue);
      final broken = checkTheme(
        'apple-style',
        manifest,
        css: ".button { color: red; }\n:root[data-theme='apple-style'] [data-part='button'] { color: red; }",
      );
      expect(broken.problems.map((problem) => problem.rule), ['T-21']);
      expect(broken.sheet!.rules, hasLength(1));
    });

    test('主題頁：讀到原文之後只列 App 還沒接上的掛勾與做不到的寫法', () {
      for (final id in (_fixture['themes'] as Map).keys) {
        final build = checkTheme(id, _theme(id)['manifest'], css: _theme(id)['css'] as String);
        final missing = unappliedParts(build);
        for (final part in build.sheet!.parts) {
          final label = '${themePartLabels[part]}的样式';
          expect(missing.contains(label), !appliedThemeParts.contains(part), reason: '$id 的 $part');
        }
      }
      // 只用 App 已經接上的掛勾時不列。
      final sheet = _probe("$_root [data-part='nothing-here'] { color: red; }");
      expect(unappliedSheetParts(sheet), isEmpty);
    });
  });
}
