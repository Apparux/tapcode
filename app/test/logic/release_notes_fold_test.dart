import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/github_client_releases.dart';
import 'package:tap_code/logic/update.dart';

/// scripts/release-notes.sh 的格式：英文摺疊在前，簡體中文在後。摺疊的標記不能出現在任何一種語言的內容裡。
const _body = '''
<details>
<summary>English</summary>

### Changelog

## pre-0.0.4 · Dec 24
- First item.
- Second item.

### <!-- end -->

</details>

### 更新日志

## pre-0.0.4 · 12月24日
- 第一条。
- 第二条。
''';

void main() {
  test('英文摺疊時，從 GitHub 讀到的兩種語言都不含摺疊的標記', () {
    final parts = splitReleaseBodyLangs(_body);
    expect(parts.en, '## pre-0.0.4 · Dec 24\n- First item.\n- Second item.');
    expect(parts.zh, '## pre-0.0.4 · 12月24日\n- 第一条。\n- 第二条。');
  });

  test('英文摺疊時，更新日誌頁只列出該語言的條目', () {
    final zh = parseReleaseSections(_body, lang: 'zh');
    expect(zh.map((s) => s.version), ['pre-0.0.4']);
    expect(zh.single.items, ['第一条。', '第二条。']);
    final en = parseReleaseSections(_body, lang: 'en');
    expect(en.map((s) => s.version), ['pre-0.0.4']);
    expect(en.single.items, ['First item.', 'Second item.']);
    expect(noteLines(_body).map((l) => l.text), ['pre-0.0.4 · 12月24日', '第一条。', '第二条。']);
  });
}
