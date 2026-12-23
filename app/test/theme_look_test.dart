// 主題包解成實際的顏色與陰影（lib/theme/theme_look.dart）：跟網頁端在 Chromium 裡算的比（test/fixtures/theme_tokens.json，
// app/tool/spec/theme-tokens.mjs 產生：倉庫的 7 個預設主題，每一套深淺、根元素的兩種 harness、終端配色開與關，會話欄的
// 一列另寫一種 harness）。每個色版差 2 以內（半透明的照疊上去之後的值比）。另外是推導的規則：var() 的引用與後備、跟官方的
// 寫法成圈、型別不合時照網頁端略過、主題沒動到的照 tokens.dart 量的值、寫了自己 harness 的元素只換那一組。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/ansi.dart';
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/theme/color_mix.dart';
import 'package:tap_code/theme/theme_look.dart';
import 'package:tap_code/theme/token_specs.dart';
import 'package:tap_code/theme/tokens.dart';

import 'css_value_test.dart' show distance;

final _fixture = jsonDecode(File('test/fixtures/theme_tokens.json').readAsStringSync()) as Map<String, dynamic>;

Map<String, dynamic> _theme(String id) => (_fixture['themes'] as Map)[id] as Map<String, dynamic>;

/// 一個主題包（照 fixture 裡的 theme.json 驗證）。
ThemePack _pack(String id) {
  final build = checkTheme(id, _theme(id)['manifest']);
  return ThemePack(id: id, hash: 'test', build: build);
}

/// 每個顏色變數跟 Chromium 的比：傳回差超過 2 的那幾個。
List<String> _colorGaps(TapColors colors, Map<String, dynamic> expected) => [
  for (final token in colorTokens)
    if (expected[token] case final List rgba)
      if (distance(colorOf(colors, token)!, rgba) > 2) '$token：${colorOf(colors, token)} 對 $rgba',
];

/// 陰影跟 Chromium 的比（框外的那幾層；inset 的那幾層在 theme_sizes_test.dart 比）。
List<String> _shadowGaps(TapShadows shadows, Map<String, dynamic> expected) {
  final gaps = <String>[];
  for (final token in shadowTokens) {
    final layers = [
      for (final layer in expected[token] as List? ?? const [])
        if (layer['inset'] != true) layer as Map<String, dynamic>,
    ];
    final ours = shadowOf(shadows, token)!;
    if (ours.length != layers.length) {
      gaps.add('$token 的層數 ${ours.length} 對 ${layers.length}');
      continue;
    }
    for (final (index, layer) in layers.indexed) {
      final shadow = ours[index];
      final blur = ((((layer['blur'] as num) / 2 - 0.5) / 0.57735) * 100).round() / 100;
      if (shadow.offset != Offset((layer['x'] as num).toDouble(), (layer['y'] as num).toDouble()) ||
          shadow.spreadRadius != (layer['spread'] as num).toDouble() ||
          (shadow.blurRadius - (blur < 0 ? 0 : blur)).abs() > 0.01 ||
          distance(shadow.color, layer['color'] as List) > 2) {
        gaps.add('$token 第 ${index + 1} 層：$shadow 對 $layer');
      }
    }
  }
  return gaps;
}

void main() {
  test('官方的寫法自己算，跟 Chromium 算的一樣（推導用的算法沒有偏掉）', () {
    for (final item in _theme('default')['cases'] as List) {
      final dark = item['scheme'] == 'dark';
      final computed = debugComputedColors(null, dark: dark);
      final expected = (item['root'] as Map)['colors'] as Map<String, dynamic>;
      final gaps = [
        for (final MapEntry(key: token, value: rgba) in expected.entries)
          if (computed[token] case final Color color)
            if (distance(color, rgba as List) > 2) '$token：$color 對 $rgba',
      ];
      expect(gaps, isEmpty, reason: '${item['scheme']}');
      // 每一個顏色變數都算得出來（漸層之外）。
      expect(computed.keys.toSet(), containsAll(colorTokens), reason: '${item['scheme']}');
    }
  });

  test('官方的「默认」：tokens.dart 量的值就是 Chromium 的（fixture 與 tokens.mjs 同一種量法）', () {
    for (final item in _theme('default')['cases'] as List) {
      final dark = item['scheme'] == 'dark';
      final root = item['root'] as Map<String, dynamic>;
      expect(_colorGaps(dark ? TapColors.dark : TapColors.light, root['colors'] as Map<String, dynamic>), isEmpty);
    }
  });

  for (final id in [
    'claude',
    'harness',
    'apple-style',
    'kinetic-constructivism',
    'liquid-glass',
    'notion-style',
    'stripe-style',
  ]) {
    test('主題「$id」的每一種情況，顏色與陰影跟網頁端一樣（每個色版差 2 以內）', () {
      final pack = _pack(id);
      expect(pack.build.usable, isTrue);
      final cases = _theme(id)['cases'] as List;
      expect(cases, isNotEmpty);
      for (final item in cases.cast<Map<String, dynamic>>()) {
        final where = '${item['scheme']}、harness ${item['harness']}、终端配色${item['terminal'] == true ? '开' : '关'}';
        final look = pack.look(
          dark: item['scheme'] == 'dark',
          terminal: item['terminal'] == true,
          harness: item['harness'],
        );
        final root = item['root'] as Map<String, dynamic>;
        expect(_colorGaps(look.colors, root['colors'] as Map<String, dynamic>), isEmpty, reason: where);
        expect(_shadowGaps(look.shadows, root['shadows'] as Map<String, dynamic>), isEmpty, reason: where);
        if (item['rowHarness'] case final String other) {
          final row = item['row'] as Map<String, dynamic>;
          final own = look.harnessed(other);
          expect(
            _colorGaps(own.colors, row['colors'] as Map<String, dynamic>),
            isEmpty,
            reason: '$where，會話欄的一列是 $other',
          );
          expect(
            _shadowGaps(own.shadows, row['shadows'] as Map<String, dynamic>),
            isEmpty,
            reason: '$where，會話欄的一列是 $other',
          );
        }
      }
    });
  }

  test('claude：主題寫了 --brand、沒寫 --brand-fill（浅色）時填滿色跟著 --brand；推出來的淡色跟著變', () {
    final look = _pack('claude').look(dark: false);
    expect(look.colors.brand.toARGB32(), 0xffb25435);
    expect(look.colors.brandFill.toARGB32(), 0xffb25435);
    expect(look.colors.primary.toARGB32(), 0xffb25435);
    // --brand-soft：color-mix(in oklch, var(--brand) 9%, transparent)。
    expect(look.colors.brandSoft.a, closeTo(0.09, 0.005));
    expect(look.valueOf('--brand-soft'), 'color-mix(in oklch,#b25435 9%,transparent)');
    // 沒動到的照 tokens.dart 量的值（同一個顏色）。
    expect(look.colors.success, isNot(TapColors.light.success));
    expect(look.colors.warningSoft, isNot(TapColors.light.warningSoft));
    expect(look.colors.hlAdd.toARGB32(), 0xff5d774b);
  });

  test('harness：根元素是 Claude Code 時整個畫面是 Claude 橘；Codex 的那一列只換它寫的 --brand-fill，--primary 照根元素', () {
    final pack = _pack('harness');
    final claude = pack.look(dark: false, harness: 'claude');
    expect(claude.colors.brandFill.toARGB32(), 0xffba5b3c);
    expect(claude.colors.primary.toARGB32(), 0xffba5b3c);
    final row = claude.harnessed('codex');
    expect(row.colors.brandFill.toARGB32(), 0xff3941ff);
    expect(row.colors.primary.toARGB32(), 0xffba5b3c);
    // 同一個 harness 的列跟根元素同一份；沒有 harness 的（終端）照根元素。
    expect(identical(claude.harnessed('claude').colors, claude.colors), isTrue);
    expect(identical(claude.harnessed(null).colors, claude.colors), isTrue);
    // 同樣的條件拿到同一份（不必重畫）。
    expect(identical(pack.look(dark: false, harness: 'claude'), claude), isTrue);
    // 沒寫 harness 的主題，換 harness 也是同一份。
    final plain = _pack('stripe-style');
    expect(identical(plain.look(dark: false, harness: 'claude'), plain.look(dark: false, harness: 'codex')), isTrue);
  });

  test('終端配色：關掉時主題的 --term-* 整段不套，程式碼區塊照舊是主題寫的；開著時只用樣式上色的地方照對比調過的那一組', () {
    final pack = _pack('claude');
    final on = pack.look(dark: false);
    final off = pack.look(dark: false, terminal: false);
    expect(on.colors.termBg.toARGB32(), 0xfffaf9f5);
    expect(off.colors.termBg, TapColors.light.termBg);
    expect(off.colors.termFg, TapColors.light.termFg);
    expect(off.colors.codeBg, on.colors.codeBg);
    expect(off.tones, isNull);
    final tones = on.tones!;
    final palette = TerminalPalette.of(on.colors);
    expect(tones.fg, ensureContrast(palette.foreground, palette.background));
    expect(tones.green.toARGB32(), ensureContrast(const Color(0xff788c5d), const Color(0xfffaf9f5)).toARGB32());
    expect(contrastRatio(tones.yellow, on.colors.termBg), greaterThanOrEqualTo(4.5));
    // 沒帶終端配色的主題沒有這一組。
    expect(_pack('harness').look(dark: false).tones, isNull);
  });

  ThemeBuild build(Map<String, String> tokens, {Map<String, Object?>? harness}) => checkTheme('t1', {
    'id': 't1',
    'name': '测试',
    'version': '1.0.0',
    'apiVersion': 1,
    'variants': {
      'light': {'tokens': tokens, 'harness': ?harness},
    },
  });

  test('照 oklch 寫的（含 color-mix(in oklch, …) 混出來的）帶著寫的 L、C、H：混色時彩度是 0 的也照寫的色相，其他寫法的不算數', () {
    // Chromium 量測值 `color-mix(in oklch, oklch(0.54 0.2 280) 12%, <主題寫的>)`（--brand 是官方的），[r, g, b, a]。
    final look = resolveTheme(
      build({
        '--bg': 'oklch(0.99 0 0)',
        '--muted': 'oklch(0.99 0 90)',
        '--border': 'color-mix(in oklch, oklch(0.99 0 0) 50%, oklch(0.9 0 0))',
        '--surface': '#ffffff',
        '--ring': 'color-mix(in srgb, #ffffff 50%, #eeeeee)',
      }),
      id: 't1',
      dark: false,
    );
    final colors = look.colors;
    expect(colors.bg, isA<OklchColor>());
    expect((colors.bg as OklchColor).hue, 0);
    expect(colors.surface, isA<ThemeColor>());
    expect(colors.ring, isA<ThemeColor>());
    for (final (name, color, rgb) in [
      ('oklch(0.99 0 0)：色相 0', colors.bg, [247, 228, 236, 255]),
      ('oklch(0.99 0 90)：色相 90', colors.muted, [245, 231, 217, 255]),
      ('兩個色相 0 的混出來還是色相 0', colors.border, [234, 215, 223, 255]),
      ('#ffffff：色相不算數，照 --brand 的', colors.surface, [233, 235, 253, 255]),
      ('在 sRGB 裡混出來的：色相不算數', colors.ring, [226, 228, 246, 255]),
    ]) {
      final mixed = colorMix(colors.brand, 0.12, color);
      expect(distance(mixed, rgb), lessThanOrEqualTo(1), reason: '$name：$mixed');
    }
  });

  test('var() 的引用：主題的值引用別的變數，跟著那個變數（含官方推出來的）', () {
    final look = resolveTheme(build({'--brand': '#ff0000', '--surface': 'var(--brand-soft)'}), id: 't1', dark: false);
    expect(look.colors.surface, look.colors.brandSoft);
    expect(look.colors.brandSoft, isNot(TapColors.light.brandSoft));
    expect(look.colors.link.toARGB32(), 0xffff0000);
  });

  test('跟官方的寫法成圈：整個圈都無效，照官方的寫法再算一次；引用它的照後備', () {
    // 驗證（T-12）已經把跟官方的寫法成圈的拿掉（見 logic/theme_check_test.dart）；推導這一層照樣照 CSS 的規則處理，這裡直接給
    // 沒經過驗證的那一份：--link 的官方寫法是 var(--brand)，--brand 寫成 var(--link) 就成圈，兩個都無效。
    const raw = ThemeBuild(
      usable: true,
      schemes: ['light'],
      variants: {
        'light': ThemeVariantTokens(general: {'--brand': 'var(--link)', '--surface': 'var(--brand, #123456)'}),
      },
    );
    final look = resolveTheme(raw, id: 't1', dark: false);
    expect(look.valueOf('--brand'), isNull);
    expect(look.valueOf('--link'), isNull);
    expect(look.colors.surface.toARGB32(), 0xff123456);
    // 畫不出來的照官方的寫法：--brand 照官方的、--link 是 var(--brand) 在這個主題裡又成圈，照官方的值。
    expect(look.colors.brand, TapColors.light.brand);
    // 經過驗證的：--brand 拿掉了，照官方的；--surface 跟著官方的 --brand。
    final checked = resolveTheme(
      build({'--brand': 'var(--link)', '--surface': 'var(--brand, #123456)'}),
      id: 't1',
      dark: false,
    );
    expect(checked.valueOf('--brand'), 'oklch(0.54 0.2 280)');
    expect(checked.colors.brand, TapColors.light.brand);
    expect(checked.valueOf('--surface'), 'oklch(0.54 0.2 280)');
  });

  test('型別不合的值照網頁端略過，照官方的值；漸層的底這一步照官方的寫法在主題裡再算', () {
    final look = resolveTheme(
      build({'--bg': '12px', '--fg': '#102030', '--app-bg': 'linear-gradient(#fff, #000)', '--surface': '#eeeeee'}),
      id: 't1',
      dark: false,
    );
    expect(look.colors.bg, TapColors.light.bg);
    expect(look.colors.fg.toARGB32(), 0xff102030);
    // --app-bg 是漸層：照官方的 var(--bg)。
    expect(look.colors.appBg, TapColors.light.bg);
    // --sidebar-bg 的官方寫法是 var(--surface)：跟著主題的 --surface。
    expect(look.colors.sidebarBg.toARGB32(), 0xffeeeeee);
  });

  test('沒動到的變數一律照 tokens.dart 量的值（官方的「默认」畫面不變）', () {
    final look = resolveTheme(build({'--destructive': '#dd0000'}), id: 't1', dark: false);
    for (final token in colorTokens) {
      if (token == '--destructive' || token == '--destructive-fill') continue;
      expect(colorOf(look.colors, token), colorOf(TapColors.light, token), reason: token);
    }
    expect(look.colors.destructiveFill.toARGB32(), 0xffdd0000);
    expect(identical(look.shadows.shadowFloat, TapShadows.light.shadowFloat), isTrue);
  });

  test('寫了自己 harness 的元素：那一組的值引用根元素算好的（不重新推導其他變數）', () {
    final look = resolveTheme(
      build(
        {'--brand': '#00aa00'},
        harness: {
          'codex': {
            'tokens': {'--brand': '#0000ff', '--bubble': 'color-mix(in srgb, var(--link) 50%, white)'},
          },
        },
      ),
      id: 't1',
      dark: false,
      harness: 'claude',
    );
    final row = look.harnessed('codex');
    expect(row.colors.brand.toARGB32(), 0xff0000ff);
    // --link 在根元素是 var(--brand) = #00aa00：那一列沒有重新宣告 --link，照根元素的。
    expect(row.colors.link.toARGB32(), 0xff00aa00);
    expect(row.colors.bubble, cssColorFromTest('color-mix(in srgb, #00aa00 50%, white)'));
    expect(row.colors.brandSoft, look.colors.brandSoft);
  });
}

Color cssColorFromTest(String text) => resolveTheme(
  checkTheme('t2', {
    'id': 't2',
    'name': '测试',
    'version': '1.0.0',
    'apiVersion': 1,
    'variants': {
      'light': {
        'tokens': {'--bubble': text},
      },
    },
  }),
  id: 't2',
  dark: false,
).colors.bubble;
