// 更新日誌貢獻者感謝連結解析的單元測試：單人、多人、中英文、大小寫、GitHub 帳號規則與各式反例。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/release_notes_links.dart';

List<(String, String?)> _linksOf(String input) => [
  for (final p in parseReleaseNoteThanks(input))
    if (p.url != null) (p.text, p.url),
];

void main() {
  test('中文與英文單人感謝：產出正確的 GitHub 主頁連結並保留前後原文', () {
    final zh = parseReleaseNoteThanks('修复登录问题（感谢 @rikkely 的贡献）');
    expect(zh.map((p) => (p.text, p.url)).toList(), [
      ('修复登录问题（感谢 ', null),
      ('@rikkely', 'https://github.com/rikkely'),
      (' 的贡献）', null),
    ]);

    final en = parseReleaseNoteThanks('Fixed login issue (thanks to @rikkely)');
    expect(en.map((p) => (p.text, p.url)).toList(), [
      ('Fixed login issue (thanks to ', null),
      ('@rikkely', 'https://github.com/rikkely'),
      (')', null),
    ]);

    // 不分大小寫與句尾標點。
    expect(_linksOf('Fixed issue (THANKS TO @Alice-1.)'), [('@Alice-1', 'https://github.com/Alice-1')]);
  });

  test('支援多人以「、」「,」「，」「 and 」「和」分隔', () {
    expect(_linksOf('新增功能（感谢 @alice、@bob 和 @carol 的贡献）'), [
      ('@alice', 'https://github.com/alice'),
      ('@bob', 'https://github.com/bob'),
      ('@carol', 'https://github.com/carol'),
    ]);

    expect(_linksOf('Added feature (thanks to @alice, @bob, and @carol)'), [
      ('@alice', 'https://github.com/alice'),
      ('@bob', 'https://github.com/bob'),
      ('@carol', 'https://github.com/carol'),
    ]);

    expect(_linksOf('（感谢 @a1，@b2和@c3 的贡献）'), [
      ('@a1', 'https://github.com/a1'),
      ('@b2', 'https://github.com/b2'),
      ('@c3', 'https://github.com/c3'),
    ]);

    expect(_linksOf('(Thanks to @dev-1 and @dev-2)'), [
      ('@dev-1', 'https://github.com/dev-1'),
      ('@dev-2', 'https://github.com/dev-2'),
    ]);
  });

  test('遵循 GitHub 帳號規則（英數、單一連字號、最長 39 字、首尾非連字號）', () {
    final max39 = 'a' * 39;
    final over40 = 'a' * 40;
    expect(_linksOf('（感谢 @a 的贡献）'), [('@a', 'https://github.com/a')]);
    expect(_linksOf('（感谢 @$max39 的贡献）'), [('@$max39', 'https://github.com/$max39')]);
    expect(_linksOf('（感谢 @$over40 的贡献）'), isEmpty);
    expect(_linksOf('（感谢 @-lead 的贡献）'), isEmpty);
    expect(_linksOf('（感谢 @trail- 的贡献）'), isEmpty);
    expect(_linksOf('（感谢 @double--dash 的贡献）'), isEmpty);
    expect(_linksOf('（感谢 @under_score 的贡献）'), isEmpty);
  });

  test('反例維持純文字：非感謝位置的 @、套件名、信箱與記錄自帶網址', () {
    expect(_linksOf('输入 @ 引用文件'), isEmpty);
    expect(_linksOf('输入 @rikkely 引用成员'), isEmpty);
    expect(_linksOf('升级 @types/node 至最新版本'), isEmpty);
    expect(_linksOf('感谢使用 @types/node'), isEmpty);
    expect(_linksOf('联系 support@example.com 获取帮助'), isEmpty);
    expect(_linksOf('感谢 support@example.com'), isEmpty);
    expect(_linksOf('感谢 @alice@example.com'), isEmpty);
    expect(_linksOf('感谢输入 @ 引用文件'), isEmpty);

    // 記錄自帶網址不會成為連結目標，僅 @帳號 指向固定 GitHub 主頁。
    expect(_linksOf('修复问题（感谢 @rikkely 的贡献，详见 https://evil.example/x）'), [('@rikkely', 'https://github.com/rikkely')]);
    expect(_linksOf('[感谢 @rikkely](https://evil.example/x)'), [('@rikkely', 'https://github.com/rikkely')]);
  });

  test('串列中夾雜不合法帳號時只略過該項，其餘合法帳號仍連結', () {
    expect(_linksOf('(thanks to @alice, @bad--name, and @bob)'), [
      ('@alice', 'https://github.com/alice'),
      ('@bob', 'https://github.com/bob'),
    ]);
  });
}
