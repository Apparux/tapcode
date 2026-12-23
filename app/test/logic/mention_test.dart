// 搬自 web/src/mention.test.ts（全部 5 項，同樣的預期值）與 web/src/files.test.ts 的 searchFiles（2 項）；自然順序
// （網頁端的 Intl.Collator）另寫一組。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/files.dart';
import 'package:tap_code/logic/mention.dart';

void main() {
  group('mentionAt', () {
    test('finds the @ word being typed before the caret', () {
      expect(mentionAt('@', 1), (start: 0, query: ''));
      expect(mentionAt('看看 @Comp', 8), (start: 3, query: 'Comp'));
      expect(mentionAt('看看 @web/src/Co 和别的', 14), (start: 3, query: 'web/src/Co'));
    });

    test('ignores emails, finished words and text after the caret', () {
      expect(mentionAt('mail me@example.com', 19), isNull);
      expect(mentionAt('@App.tsx 好了', 11), isNull);
      expect(mentionAt('没有引用', 4), isNull);
      // 游標在 @ 前面：還沒開始打。
      expect(mentionAt('看 @App', 1), isNull);
    });
  });

  group('mentionMatches', () {
    const files = [
      'README.md',
      'package.json',
      'web/src/App.tsx',
      'web/src/Composer.tsx',
      'web/src/composer.ts',
      'server/src/main.rs',
    ];

    test('lists changed files first, then the top-level ones, before anything is typed', () {
      expect(mentionMatches(files, ['web/src/Composer.tsx'], ''), [
        'web/src/Composer.tsx',
        'README.md',
        'package.json',
        'server/src/main.rs',
        'web/src/App.tsx',
        'web/src/composer.ts',
      ]);
      expect(mentionMatches(files, [], '', 3), ['README.md', 'package.json', 'server/src/main.rs']);
    });

    test('searches file names first, like the files tab', () {
      expect(mentionMatches(files, [], 'compo'), ['web/src/composer.ts', 'web/src/Composer.tsx']);
      expect(mentionMatches(files, [], 'main'), ['server/src/main.rs']);
      expect(mentionMatches(files, [], 'zzz'), isEmpty);
    });
  });

  group('insertMention', () {
    test('replaces what was typed with the path and leaves the caret after a space', () {
      expect(insertMention('看看 @Comp', (start: 3, query: 'Comp'), 'web/src/Composer.tsx'), (
        text: '看看 @web/src/Composer.tsx ',
        caret: 25,
      ));
      // 後面本來就有空白：不多加一個。
      expect(insertMention('@Ap 哪里有问题', (start: 0, query: 'Ap'), 'web/src/App.tsx'), (
        text: '@web/src/App.tsx 哪里有问题',
        caret: 17,
      ));
    });
  });

  group('searchFiles', () {
    const paths = [
      'web/src/ChangesPanel.tsx',
      'web/src/changes.ts',
      'docs/changes/plan.md',
      'server/src/git.rs',
      'web/src/Sidebar.tsx',
    ];

    test('檔名相連命中優先，其次路徑，再其次字元依序出現', () {
      List<String> found(String query) => [for (final match in searchFiles(paths, query)) match.path];
      expect(found('changes'), ['web/src/changes.ts', 'web/src/ChangesPanel.tsx', 'docs/changes/plan.md']);
      expect(found('chpnl'), ['web/src/ChangesPanel.tsx']);
      // 空白分開的每個詞都要符合。
      expect(found('src git'), ['server/src/git.rs']);
      expect(searchFiles(paths, '  '), isEmpty);
    });

    test('標出命中的範圍', () {
      final match = searchFiles(paths, 'git').first;
      expect(match.marks, [(11, 14)]);
    });

    test('同分時照自然順序：不分大小寫、數字照數值', () {
      // 同樣長、同樣的命中：分數一樣，照路徑的自然順序（預期值是 node 的 Intl.Collator 排出來的）。
      List<String> found(List<String> list, String query) => [for (final match in searchFiles(list, query)) match.path];
      expect(found(['b/note10.md', 'b/note02.md', 'a/Note99.md'], 'note'), [
        'a/Note99.md',
        'b/note02.md',
        'b/note10.md',
      ]);
    });
  });

  group('naturalCompare', () {
    // 預期值是 node 的 `Intl.Collator('zh', { numeric: true, sensitivity: 'base' })` 排出來的。
    test('數字照數值、不分大小寫、標點在數字前、數字在字母前', () {
      final list = ['file10.ts', 'File2.ts', 'file1.ts', 'a_b', 'a-b', 'a1', 'ab', 'a.b'];
      expect([...list]..sort(naturalCompare), ['a_b', 'a-b', 'a.b', 'a1', 'ab', 'file1.ts', 'File2.ts', 'file10.ts']);
      expect(
        [
          ...['a/b', 'a.b', 'a-b', 'a_b', 'a b', 'a~b', r'a$b', 'a@b'],
        ]..sort(naturalCompare),
        ['a b', 'a_b', 'a-b', 'a.b', 'a@b', 'a/b', 'a~b', r'a$b'],
      );
      expect(naturalCompare('App.tsx', 'app.tsx'), 0);
      expect(naturalCompare('v007', 'v7'), 0);
    });
  });
}
