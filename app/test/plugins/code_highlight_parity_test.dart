// 「代码高亮」的 Dart 版跟網頁端插件逐種語言比（樣本與網頁端插件那一版 highlight.js 的輸出在 test/fixtures/hljs_parity.json，
// 由 tool/hljs_parity.mjs 產生）：Dart 版（re_highlight 的解析器與規則；dart、java、perl、swift、typescript 是
// tool/hljs_dart.mjs 照 11.12 產生的規則）上色同一段，HTML 要一字不差。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/plugins/code_highlight/highlight.dart';

String _plain(String html) => html
    .replaceAll(RegExp('<[^>]+>'), '')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#x27;', "'")
    .replaceAll('&amp;', '&');

void main() {
  final fixture = jsonDecode(File('test/fixtures/hljs_parity.json').readAsStringSync()) as Map<String, dynamic>;
  final samples = (fixture['samples'] as List).cast<Map<String, dynamic>>();

  test('樣本涵蓋網頁端插件收的 39 種語言', () {
    expect(samples.map((sample) => sample['language']).toSet(), hasLength(39));
  });

  for (final sample in samples) {
    final language = sample['language'] as String;
    test('$language 跟網頁端插件（highlight.js ${fixture['version']}）一樣', () {
      final html = highlightHtml(sample['code'] as String, language)!;
      expect(_plain(html), sample['code']);
      expect(html, sample['html']);
    });
  }
}
