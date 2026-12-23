// CSS 的值（lib/theme/css_value.dart）：拆節點照 postcss-value-parser，顏色的每一種寫法與 color-mix 的各種空間跟 Chromium 算的
// 比（test/fixtures/theme_tokens.json 的 expressions，由 app/tool/spec/theme-tokens.mjs 在瀏覽器裡量；每個色版差 2 以內，
// 半透明的照疊上去之後的值比：畫布讀回來的 RGB 在透明度低時會差好幾）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/css_value.dart';

/// 預乘過透明度的四個值（0–255）：疊到畫面上看得到的就是這個。
List<int> premultiplied(Color color) => [
  (color.r * color.a * 255).round(),
  (color.g * color.a * 255).round(),
  (color.b * color.a * 255).round(),
  (color.a * 255).round(),
];

List<int> premultipliedOf(List<dynamic> rgba) {
  final alpha = (rgba[3] as num) / 255;
  return [for (var index = 0; index < 3; index++) ((rgba[index] as num) * alpha).round(), (rgba[3] as num).round()];
}

/// 每個色版差多少（預乘過的）。
int distance(Color color, List<dynamic> expected) {
  final ours = premultiplied(color);
  final theirs = premultipliedOf(expected);
  var worst = 0;
  for (var index = 0; index < 4; index++) {
    final gap = (ours[index] - theirs[index]).abs();
    if (gap > worst) worst = gap;
  }
  return worst;
}

void main() {
  final fixture = jsonDecode(File('test/fixtures/theme_tokens.json').readAsStringSync()) as Map<String, dynamic>;

  test('拆節點：函式、分隔、空白、字串照 postcss-value-parser 分', () {
    final nodes = parseCss('color-mix(in oklch, var(--brand) 9%, transparent)');
    expect(nodes, hasLength(1));
    final mix = nodes.single as CssFunction;
    expect(mix.lower, 'color-mix');
    final parts = splitCss(mix.nodes, ',').map(meaningful).toList();
    expect(parts, hasLength(3));
    expect(parts[1].first, isA<CssFunction>());
    expect((parts[1].first as CssFunction).nodes.single.toString(), '--brand');
    expect(stringifyCss(nodes), 'color-mix(in oklch,var(--brand) 9%,transparent)');
    // 字串與 url( 裡面不拆。
    final quoted = parseCss('rgb(1 2 3 " x") url(./assets/a b.png)');
    expect((quoted.first as CssFunction).nodes.whereType<CssString>().single.value, ' x');
    expect(((quoted.last as CssFunction).nodes.single as CssWord).value, './assets/a b.png');
    // 註解是一個節點（驗證時拿掉）。
    expect(meaningful(parseCss('#fff /* x */')), hasLength(1));
  });

  test('每一種顏色的寫法跟 Chromium 算的一樣（每個色版差 2 以內）', () {
    final expressions = (fixture['expressions'] as Map).cast<String, dynamic>();
    expect(expressions, isNotEmpty);
    for (final MapEntry(key: text, value: expected) in expressions.entries) {
      final color = cssColorOf(text);
      if (expected == null) {
        expect(color, isNull, reason: text);
        continue;
      }
      expect(color, isNotNull, reason: text);
      expect(distance(color!, expected as List), lessThanOrEqualTo(2), reason: '$text：$color 對 $expected');
    }
  });

  test('light-dark() 照現在的深淺挑', () {
    expect(cssColorOf('light-dark(#112233, #ddeeff)'), const Color(0xff112233));
    expect(cssColorOf('light-dark(#112233, #ddeeff)', dark: true), const Color(0xffddeeff));
  });

  test('認不得的寫法是 null：currentcolor、相對色彩、var() 沒換掉、括號不成對、百分比超過範圍', () {
    for (final text in [
      'currentcolor',
      'rgb(from red r g b)',
      'var(--bg)',
      'rgb(1 2',
      'color-mix(in oklch, red 120%, blue)',
      'color-mix(in nope, red, blue)',
      'color-mix(in srgb, red 0%, blue 0%)',
      'oklch(0.5 0.1)',
      'notacolor',
      '12px',
    ]) {
      expect(cssColorOf(text), isNull, reason: text);
    }
  });

  test('color-mix 的百分比：沒寫的補成 100% 減另一個；加起來不到 100% 時透明度照比例變淡', () {
    final half = cssColorOf('color-mix(in srgb, #ff0000 30%, #0000ff 20%)')!;
    // 正規化成 60%、40%，透明度乘 0.5。
    expect(premultiplied(half), [77, 0, 51, 128]);
    final one = cssColorOf('color-mix(in srgb, #ff0000 25%, #0000ff)')!;
    expect(premultiplied(one), [64, 0, 191, 255]);
  });

  test('陰影：每一層的長度、顏色、inset；none 是空的；沒寫顏色、em 這類認不得', () {
    final layers = parseCssShadow('0 1px 2px rgb(20 20 19 / 0.05), inset 0 12px 32px -12px #000')!;
    expect(layers, hasLength(2));
    expect(layers.first.y, 1);
    expect(layers.first.blur, 2);
    expect(layers.first.color.a, closeTo(0.05, 0.001));
    expect(layers.last.inset, isTrue);
    expect(layers.last.spread, -12);
    expect(parseCssShadow('none'), isEmpty);
    expect(parseCssShadow('0 1px 2px'), isNull);
    expect(parseCssShadow('0 1em 2px #000'), isNull);
    // 換成 Flutter 的模糊半徑跟 tokens.mjs 一樣：CSS 的 32 是 Flutter 的 26.85。
    expect(layers.last.toBoxShadow().blurRadius, 26.85);
  });
}
