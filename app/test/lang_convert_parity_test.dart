// Rust（server/src/lang_convert.rs）與 Dart（app/lib/plugins/lang_convert/）共用案例檔的一致性測試：
// 讀取 test/fixtures/lang_convert_cases.json 與真實字典 assets/zhtw/zhtw.json，核對日常、正式與個人詞庫
// 下草稿轉換的輸出逐字一致，並驗證共用案例檔結構完整。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/plugins/lang_convert/engine.dart';
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/plugins/lang_convert/text.dart';

ZhTwStyle _parseStyle(String? raw) => raw == 'formal' ? ZhTwStyle.formal : ZhTwStyle.everyday;

Map<String, String> _parsePersonal(Object? raw) {
  if (raw is! Map) return const {};
  return {
    for (final entry in raw.entries)
      if (entry.key is String && entry.value is String) entry.key as String: entry.value as String,
  };
}

String _convertLikeRustDraft(ZhTwEngine engine, String input, ZhTwSettings settings) {
  if (!hasHan(input) || isSlashCommand(input)) return input;
  return convertDraft(input, draftConverter(engine, input, const {}, settings)).text;
}

void main() {
  late ZhTwEngine engine;
  late Map<String, dynamic> fixture;

  setUpAll(() async {
    final dictText = await File('assets/zhtw/zhtw.json').readAsString();
    engine = await buildZhTwEngine(
      ZhTwData.fromJson((jsonDecode(dictText) as Map).cast<String, dynamic>()),
      pause: false,
    );
    fixture = (jsonDecode(await File('test/fixtures/lang_convert_cases.json').readAsString()) as Map)
        .cast<String, dynamic>();
  });

  test('draftCases 在 Dart 端與 Rust 共用預期輸出逐字一致', () {
    final cases = (fixture['draftCases'] as List).cast<Map<String, dynamic>>();
    expect(cases, isNotEmpty);
    expect(cases.any((item) => item['name'] == 'draft_known_limitation_unmasked_path_url_json'), isTrue);
    expect(cases.any((item) => item['name'] == 'guards_keep_tongguo_for_acceptance_and_review'), isTrue);
    for (final item in cases) {
      final name = item['name'] as String;
      final input = item['input'] as String;
      final expected = item['expected'] as String;
      final settings = ZhTwSettings(
        style: _parseStyle(item['style'] as String?),
        personal: _parsePersonal(item['personal']),
      );
      expect(_convertLikeRustDraft(engine, input, settings), expected, reason: 'draftCases[$name] 輸出與共用案例預期不符');
    }
  });

  test('teamCases 結構與欄位完整（供後端團隊投遞遮罩測試共用）', () {
    final cases = (fixture['teamCases'] as List).cast<Map<String, dynamic>>();
    expect(cases, isNotEmpty);
    for (final item in cases) {
      expect(item['name'], isA<String>());
      expect((item['input'] as String).isNotEmpty, isTrue);
      expect((item['expected'] as String).isNotEmpty, isTrue);
      expect(item['memberNames'], isA<List>());
      expect(item['verifyNames'], isA<List>());
    }
  });
}
