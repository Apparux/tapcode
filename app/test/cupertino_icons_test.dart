// 官方 Cupertino 元件把圖示宣告與字型資產分開；打包時必須包含系統工具列引用的字型。
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoIcons;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Cupertino 系統圖示字型已列入字型清單，並可從應用程式資產讀取', () async {
    final manifest = jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
    final family = 'packages/${CupertinoIcons.iconFontPackage}/${CupertinoIcons.iconFont}';
    final font = manifest.cast<Map<String, dynamic>>().singleWhere((entry) => entry['family'] == family);
    final files = (font['fonts'] as List).cast<Map<String, dynamic>>();
    expect(files, isNotEmpty);
    for (final file in files) {
      final data = await rootBundle.load(file['asset'] as String);
      expect(data.lengthInBytes, greaterThan(12));
      // SFNT 的 TrueType／OpenType 標頭，避免清單存在但實際打包成空檔或錯誤內容。
      expect(data.getUint32(0), anyOf(0x00010000, 0x4f54544f));
    }
  });
}
