// 圖表色（ui/charts/chart_palette.dart）：16 個主題變體查得到類別色，頁面上推導的色階與規格一致，第三方主題退回經典。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/charts/chart_palette.dart';

String hex(Color c) => '#${[c.r, c.g, c.b].map((v) => (v * 255).round().toRadixString(16).padLeft(2, '0')).join()}';

void main() {
  // 5.4 的表：主題、深淺、圖表底色、4 階色。
  const ramps = <(String, bool, int, List<String>)>[
    ('default', false, 0xfffafafb, ['#8ab3f1', '#4f8def', '#2e6bca', '#074aa5']),
    ('default', true, 0xff090910, ['#194485', '#085dce', '#2d7ffa', '#6fa6fd']),
    ('apple-style', false, 0xfff5f5f7, ['#87afed', '#5e8cd4', '#3f6bb0', '#204b8d']),
    ('apple-style', true, 0xff161617, ['#1f498c', '#0562da', '#3a86fb', '#79adfe']),
    ('claude', false, 0xfff5f4ee, ['#e79981', '#cf6f50', '#aa4d30', '#862c0b']),
    ('claude', true, 0xff1d1d1b, ['#87351a', '#af5234', '#d57355', '#fb9576']),
    ('harness', false, 0xfff9f9f9, ['#89b1ef', '#4d8ced', '#2c6ac8', '#0548a3']),
    ('harness', true, 0xff0b0b0b, ['#194485', '#085dce', '#2d7ffa', '#6fa6fd']),
    ('kinetic-constructivism', false, 0xffe3ddd0, ['#759cd9', '#2e76e2', '#0353bd', '#003784']),
    ('kinetic-constructivism', true, 0xff211e1a, ['#244f92', '#1168e1', '#468efc', '#84b4ff']),
    ('liquid-glass', false, 0xffeeebf8, ['#80a7e5', '#4482e3', '#2360be', '#034095']),
    ('liquid-glass', true, 0xff151629, ['#204b8d', '#0863dc', '#3c88fd', '#7faffa']),
    ('notion-style', false, 0xfff7f6f3, ['#87afed', '#4c8aec', '#2b68c6', '#0347a2']),
    ('notion-style', true, 0xff202020, ['#265193', '#146ae3', '#488ffe', '#89b6fa']),
    ('stripe-style', false, 0xfff6f9fc, ['#7fb4ed', '#5292d4', '#3070b0', '#06508d']),
    ('stripe-style', true, 0xff0a2540, ['#285497', '#186de7', '#5093fc', '#8cb9fe']),
  ];

  test('16 个主题变体都查得到 3 个类别色', () {
    expect(chartPaletteTable.length, 8);
    for (final (id, dark, _, _) in ramps) {
      final seed = chartPaletteSeed(id, dark: dark);
      expect(seed.categorical, hasLength(3), reason: '$id $dark');
      expect(seed, same(chartPaletteTable[id]![dark]), reason: '$id $dark');
    }
    // 5.3 表里的几个色值。
    expect(chartPaletteSeed('claude', dark: false).categorical, [0xffb25435, 0xff406f9e, 0xff607a4e]);
    expect(chartPaletteSeed('stripe-style', dark: true).categorical, [0xff146ae3, 0xffc26cc7, 0xff289785]);
  });

  test('页面上推导的色阶与 5.4 的表一致', () {
    for (final (id, dark, surface, expected) in ramps) {
      final seed = chartPaletteSeed(id, dark: dark);
      final ramp = chartRamp(hue: seed.hue, chroma: seed.chroma, surface: Color(surface), dark: dark);
      expect([for (final c in ramp) hex(c)], expected, reason: '$id ${dark ? '深色' : '浅色'}');
      // 第 1 阶对底色至少 2:1；深色越多越亮、浅色越多越暗。
      expect(contrastRatio(ramp.first, Color(surface)), greaterThanOrEqualTo(2.0));
    }
  });

  test('第三方主题与官方「经典」：照经典同一深浅的那一组', () {
    expect(chartPaletteSeed('my-own-theme', dark: false), same(chartPaletteTable['default']![false]));
    expect(chartPaletteSeed('my-own-theme', dark: true), same(chartPaletteTable['default']![true]));
    expect(chartPaletteSeed(null, dark: true), same(chartPaletteTable['default']![true]));
  });

  test('OKLCH 转换：色域外是 null，色域内与附录 B 的 toHex 相同', () {
    expect(oklchColor(0.95, 0.4, 259), isNull);
    expect(hex(oklchColor(0.43, 0.16, 259)!), '#074aa5');
    expect(hex(oklchColor(0.53, 0.20, 259)!), '#0863dc');
  });
}
