// 「代码高亮」插件的 Dart 版（lib/plugins/code_highlight/）：搬自 plugins/default/code-highlight/src/highlight.test.ts（3 項，同樣的
// 預期值），另加照 CSS 層疊算出的分類、配色、檔名對應的語言（web/src/Preview.tsx 的 languageOf）。
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/code_language.dart';
import 'package:tap_code/plugins/code_highlight/highlight.dart';
import 'package:tap_code/plugins/code_highlight/spans.dart';
import 'package:tap_code/theme/theme.dart';

/// 某段字的分類。
HlKind? _kindOf(List<HlRun> runs, String text) => runs.firstWhere((run) => run.text.contains(text)).kind;

void main() {
  group('代码高亮', () {
    test('照語言與別名上色', () {
      expect(highlightHtml('const a = 1;', 'ts'), contains('<span class="hljs-keyword">const</span>'));
      expect(highlightHtml('fn main() {}', 'rs'), contains('hljs-'));
      expect(highlightHtml('echo "\$HOME"', 'sh'), contains('hljs-string'));
      expect(highlightHtml('+ added\n- removed', 'diff'), contains('hljs-addition'));
    });

    test('認不得的語言、太大的程式碼不上色', () {
      expect(highlightHtml('x', 'brainfuck'), isNull);
      expect(highlightHtml('a' * 70000, 'ts'), isNull);
      expect(highlightRuns('x', 'brainfuck'), isNull);
      expect(highlightRuns('a' * 70000, 'ts'), isNull);
      // 檔案預覽的上限比較大。用一般的程式碼：一整串 7 萬個字母的識別字在 highlight.js 的規則下是平方的時間（11.12 的
      // typescript 多了可選參數的規則，Dart 上要五十幾秒；網頁端的 highlight.js 也要二十幾秒）。
      expect(highlightRuns('let a = 1;\n' * 7000, 'ts', previewHighlightLimit), isNotNull);
    });

    test('上色後仍然是跳脫過的文字', () {
      expect(highlightHtml('const s = "<script>";', 'ts'), contains('&lt;script&gt;'));
    });
  });

  group('照 CSS 的層疊分類', () {
    test('關鍵字、字串、數字、註解、型別', () {
      final runs = highlightRuns('const n: number = 1; // 注释\nclass A extends B {}', 'typescript')!;
      expect(_kindOf(runs, 'const'), HlKind.keyword);
      expect(_kindOf(runs, '1'), HlKind.number);
      expect(_kindOf(runs, '// 注释'), HlKind.comment);
      expect(runs.firstWhere((run) => run.text.contains('// 注释')).italic, isTrue);
      expect(_kindOf(runs, 'number'), HlKind.type);
      // `.hljs-title.class_` 是型別色，不是一般 `.hljs-title` 的函式色。
      expect(_kindOf(runs, 'A'), HlKind.type);
      expect(runs.map((run) => run.text).join(), 'const n: number = 1; // 注释\nclass A extends B {}');
    });

    test('函式名稱是函式色', () {
      final runs = highlightRuns('def greet(name):\n    return name', 'py')!;
      expect(_kindOf(runs, 'greet'), HlKind.function);
      expect(_kindOf(runs, 'def'), HlKind.keyword);
    });

    test('沒有規則的（字串裡的 `\${}`）跟外層同色', () {
      final runs = highlightRuns(r'const s = `a${b}c`;', 'js')!;
      // `.hljs-subst` 沒有顏色規則：照外層 `.hljs-string` 的顏色。
      expect(_kindOf(runs, r'${b}'), HlKind.string);
    });

    test('`.hljs-meta .hljs-keyword` 是 meta 的灰', () {
      final runs = highlightRuns('#include <stdio.h>', 'c')!;
      expect(_kindOf(runs, 'include'), HlKind.meta);
    });

    test('diff 的增刪分開', () {
      final runs = highlightRuns('+ added\n- removed', 'patch')!;
      expect(_kindOf(runs, 'added'), HlKind.addition);
      expect(_kindOf(runs, 'removed'), HlKind.deletion);
    });

    test('嵌在 HTML 裡的 CSS 與 JS 也上色', () {
      final runs = highlightRuns('<style>a { color: red }</style><script>let x = 1</script>', 'html')!;
      expect(_kindOf(runs, 'let'), HlKind.keyword);
      expect(_kindOf(runs, 'color'), HlKind.attr);
    });
  });

  test('配色照 --hl-*，粗體用等寬字的 wght 600', () {
    final span = spansOf(const [
      (text: 'a', kind: HlKind.keyword, italic: false, bold: false),
      (text: 'b', kind: null, italic: false, bold: false),
      (text: 'c', kind: null, italic: false, bold: true),
    ], TapColors.dark);
    final children = span.children!.cast<TextSpan>();
    expect(children[0].style!.color, TapColors.dark.hlKeyword);
    expect(children[1].style, isNull);
    expect(children[2].style!.fontWeight, FontWeight.w600);
    expect(highlightCode('let a = 1', 'zzz', TapColors.light), isNull);
    expect(highlightCode('let a = 1', 'ts', TapColors.light)!.toPlainText(), 'let a = 1');
  });

  test('別名換成正式的名稱，認不得的是 null', () {
    expect(highlightLanguage('TSX'), 'typescript');
    // highlight.js 自己認得的別名照原樣交給它。
    expect(highlightLanguage('golang'), 'golang');
    expect(highlightHtml('func main() {}', 'golang'), contains('hljs-keyword'));
    expect(highlightLanguage('mermaid'), isNull);
  });

  test('在背景算的跟直接算的一樣', () async {
    final code = List.filled(1200, 'fn main() { let x = "a"; }').join('\n');
    final later = await highlightRunsLater(code, 'rust');
    final now = highlightRuns(code, 'rust', previewHighlightLimit)!;
    expect(later!.length, now.length);
    expect(later.map((run) => run.text).join(), code);
  });

  test('檔名對應的程式語言（Preview.tsx 的 languageOf）', () {
    expect(languageOf('src/main.rs'), 'rs');
    expect(languageOf('/a/b/Dockerfile'), 'dockerfile');
    expect(languageOf('CMakeLists.txt'), 'cmake');
    expect(languageOf('.env.local'), 'bash');
    expect(languageOf('.zshrc'), 'bash');
    expect(languageOf('notes.txt'), isNull);
    expect(languageOf('run.LOG'), isNull);
    expect(languageOf('README'), isNull);
    expect(languageOf('.hidden'), isNull);
    expect(languageOf('trailing.'), isNull);
  });
}
