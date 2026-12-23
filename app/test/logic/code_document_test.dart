// 程式碼編輯器的文件與編輯規則（logic/code_document.dart）：預期值照網頁端 CodeMirror 6 的行為（@codemirror/commands、
// autocomplete 的 closeBrackets、language 的 bracketMatching、lang-markdown 的 insertNewlineContinueMarkup）。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/code_document.dart';

/// 套用一段改動之後的字與游標（`|` 是游標，`[`…`]` 是選取）。
String applied(String text, CodeEdit edit) {
  final out = text.replaceRange(edit.start, edit.end, edit.insert);
  final selection = edit.selection;
  if (selection.isCollapsed) return out.replaceRange(selection.baseOffset, selection.baseOffset, '|');
  return out.replaceRange(selection.end, selection.end, ']').replaceRange(selection.start, selection.start, '[');
}

/// `|` 標出游標的字：拿掉記號的字與游標的位置。
(CodeText, int) at(String marked) {
  final offset = marked.indexOf('|');
  return (CodeText(marked.replaceFirst('|', '')), offset);
}

void main() {
  group('CodeText', () {
    test('每一行的開頭與結尾、某個位置在第幾行', () {
      final doc = CodeText('ab\n\ncd\n');
      expect(doc.lineCount, 4);
      expect([for (var line = 0; line < 4; line++) doc.lineText(line)], ['ab', '', 'cd', '']);
      expect(doc.lineOf(0), 0);
      expect(doc.lineOf(2), 0);
      expect(doc.lineOf(3), 1);
      expect(doc.lineOf(7), 3);
    });

    test('改一段只重算改到的行，後面的照差值平移', () {
      final doc = CodeText('one\ntwo\nthree\nfour');
      doc.replace(4, 7, 'TWO\nand a half');
      expect(doc.text, 'one\nTWO\nand a half\nthree\nfour');
      expect(
        [for (var line = 0; line < doc.lineCount; line++) doc.lineText(line)],
        ['one', 'TWO', 'and a half', 'three', 'four'],
      );
      doc.replace(3, 19, '');
      expect(doc.text, 'onethree\nfour');
      expect(doc.lineCount, 2);
      expect(doc.lineStart(1), 9);
    });
  });

  group('復原', () {
    final t0 = DateTime(2026, 11, 13, 10);
    CodeChange change(int start, String removed, String inserted) => CodeChange(
      start: start,
      removed: removed,
      inserted: inserted,
      before: TextSelection.collapsed(offset: start),
      after: TextSelection.collapsed(offset: start + inserted.length),
    );

    test('500 毫秒內接著打、接著刪的併成一步；隔久了、跳到別處、換行與縮排的分開', () {
      final history = CodeHistory();
      history.record(change(0, '', 'a'), kind: 'input', at: t0);
      history.record(change(1, '', 'b'), kind: 'input', at: t0.add(const Duration(milliseconds: 300)));
      history.record(change(2, '', 'c'), kind: 'input', at: t0.add(const Duration(milliseconds: 1000)));
      history.record(change(2, 'c', ''), kind: 'delete', at: t0.add(const Duration(milliseconds: 1100)));
      history.record(change(9, '', 'x'), kind: 'input', at: t0.add(const Duration(milliseconds: 1200)));
      history.record(change(10, '', '\n  '), kind: 'newline', at: t0.add(const Duration(milliseconds: 1300)));
      history.record(change(13, '', 'y'), kind: 'input', at: t0.add(const Duration(milliseconds: 1400)));
      // 換行自己一步，之後接著打的字併進它（CodeMirror 只看新的改動能不能併）。
      expect(history.undo()!.map((c) => c.inserted), ['\n  ', 'y']);
      expect(history.undo()!.map((c) => c.inserted), ['x']);
      expect(history.undo()!.map((c) => c.inserted), ['c', '']);
      expect(history.undo()!.map((c) => c.inserted), ['a', 'b']);
      expect(history.canUndo, isFalse);
      expect(history.redo()!.map((c) => c.inserted), ['a', 'b']);
      // 新的改動清掉重做。
      history.record(change(2, '', 'z'), kind: 'input', at: t0.add(const Duration(seconds: 5)));
      expect(history.canRedo, isFalse);
    });

    test('組字時每一次換掉同一段也併成一步', () {
      final history = CodeHistory();
      history.record(change(4, '', 'n'), kind: 'input', at: t0);
      history.record(change(4, 'n', 'ni'), kind: 'input', at: t0.add(const Duration(milliseconds: 100)));
      history.record(change(4, 'ni', '你'), kind: 'input', at: t0.add(const Duration(milliseconds: 200)));
      expect(history.undo()!.length, 3);
    });
  });

  group('換行（insertNewlineAndIndent）', () {
    String newline(String marked, {String? language}) {
      final (doc, offset) = at(marked);
      return applied(doc.text, newlineAt(doc, offset, language: language));
    }

    test('照這一行的縮排；游標後面的空白拿掉', () {
      expect(newline('  "a": 1,|  '), '  "a": 1,\n  |');
      expect(newline('  "a": 1,|\n'), '  "a": 1,\n  |\n');
    });

    test('左括號後面多縮一層；夾在一對括號中間拆成三行', () {
      expect(newline('{|', language: 'json'), '{\n  |');
      expect(newline('  "env": {|}', language: 'json'), '  "env": {\n    |\n  }');
      expect(newline('f(|)', language: 'typescript'), 'f(\n  |\n)');
      expect(newline('x = [ |', language: 'python'), 'x = [ \n  |');
    });

    test('YAML、Python 冒號結尾多縮一層；Markdown、Shell 不照括號', () {
      expect(newline('env:|', language: 'yaml'), 'env:\n  |');
      expect(newline('def f():|', language: 'python'), 'def f():\n  |');
      expect(newline('if [ -z "x" ]; then {|', language: 'bash'), 'if [ -z "x" ]; then {\n|');
    });

    test('游標在行首的空白裡：從行首換行', () {
      expect(newline('  |  x'), '\n  |x');
    });

    test('Markdown：清單、編號、勾選、引用接著寫；空的一項結束清單', () {
      expect(newline('- item|', language: 'markdown'), '- item\n- |');
      expect(newline('  * a|', language: 'markdown'), '  * a\n  * |');
      expect(newline('9. nine|', language: 'markdown'), '9. nine\n10. |');
      expect(newline('- [x] done|', language: 'markdown'), '- [x] done\n- [ ] |');
      expect(newline('> quote|', language: 'markdown'), '> quote\n> |');
      expect(newline('- |', language: 'markdown'), '|');
      expect(newline('plain|', language: 'markdown'), 'plain\n|');
    });
  });

  group('Tab 縮排（indentMore、indentLess）', () {
    test('選取碰到的每一行行首加兩個空白，選取跟著挪；在行首的游標留在前面', () {
      final doc = CodeText('a\nb\nc');
      final edit = indentMore(doc, const TextSelection(baseOffset: 1, extentOffset: 3));
      expect(applied(doc.text, edit), '  a[\n  b]\nc');
      final caret = indentMore(doc, const TextSelection.collapsed(offset: 2));
      expect(applied(doc.text, caret), 'a\n|  b\nc');
    });

    test('選到下一行的行首時不算那一行', () {
      final doc = CodeText('a\nb\nc');
      final edit = indentMore(doc, const TextSelection(baseOffset: 0, extentOffset: 2));
      expect(applied(doc.text, edit), '[  a\n]b\nc');
    });

    test('Shift+Tab 每一行退最多兩個空白或一個 Tab；沒有可退的時不動', () {
      final doc = CodeText('    a\n\tb\n c\nd');
      final edit = indentLess(doc, const TextSelection(baseOffset: 4, extentOffset: 11))!;
      expect(applied(doc.text, edit), '  [a\nb\nc]\nd');
      expect(indentLess(CodeText('d'), const TextSelection.collapsed(offset: 0)), isNull);
    });
  });

  group('退格', () {
    String? backspace(String marked) {
      final (doc, offset) = at(marked);
      final edit = backspaceAt(doc, offset);
      return edit == null ? null : applied(doc.text, edit);
    }

    test('夾在一對括號、引號中間：兩個一起刪', () {
      expect(backspace('f(|)'), 'f|');
      expect(backspace('x = "|"'), 'x = |');
      expect(backspace('{|]'), isNull);
    });

    test('行首的空白裡：退到上一層縮排的位置', () {
      expect(backspace('    |x'), '  |x');
      // 只差一個字時照一般的退格。
      expect(backspace('   |x'), isNull);
      expect(backspace('  |'), '|');
      expect(backspace(' |'), isNull);
      expect(backspace('a  |'), isNull);
    });
  });

  group('括號與引號（closeBrackets）', () {
    String? type(String marked, String char, {Set<int> closers = const {}}) {
      final text = marked.replaceAll('[', '').replaceAll(']', '').replaceAll('|', '');
      final TextSelection selection;
      if (marked.contains('[')) {
        final start = marked.indexOf('[');
        selection = TextSelection(baseOffset: start, extentOffset: marked.indexOf(']') - 1);
      } else {
        selection = TextSelection.collapsed(offset: marked.indexOf('|'));
      }
      final edit = typeBracket(CodeText(text), selection, char, closers: closers);
      return edit == null ? null : applied(text, edit);
    }

    test('左括號：後面是空白、行尾或 )]}:;> 時補上右括號', () {
      expect(type('f|', '('), 'f(|)');
      expect(type('|x', '('), isNull);
      expect(type('|)', '['), '[|])');
      expect(type('a| b', '{'), 'a{|} b');
    });

    test('右括號：後面正好是自動補上的那一個時跳過去，不是自動補的照打', () {
      expect(type('f(|)', ')', closers: {2}), 'f()|');
      expect(type('f(|)', ')'), isNull);
    });

    test('引號：前後是字時不補；後面是自動補上的引號時跳過去', () {
      expect(type('x = |', '"'), 'x = "|"');
      expect(type("don|", "'"), isNull);
      expect(type('|abc', '"'), isNull);
      expect(type('"|"', '"', closers: {1}), '""|');
    });

    test('選了一段：用括號、引號包起來', () {
      expect(type('[abc]', '('), '([abc])');
      expect(type('[a\nb]', '"'), '"[a\nb]"');
    });
  });

  group('配對的括號（bracketMatching）', () {
    test('先看游標前面的字，再看後面的；往前找右括號、往後找左括號', () {
      expect(matchBracket('{ "a": [1] }', 0), (start: 0, end: 11, matched: true));
      expect(matchBracket('{ "a": [1] }', 12), (start: 11, end: 0, matched: true));
      expect(matchBracket('{ "a": [1] }', 8), (start: 7, end: 9, matched: true));
      expect(matchBracket('ab', 1), isNull);
    });

    test('種類不同是 false；找到頭尾都沒有時沒有另一個', () {
      expect(matchBracket('(]', 0), (start: 0, end: 1, matched: false));
      expect(matchBracket('((', 0), (start: 0, end: null, matched: false));
    });

    test('只跟同一類的位置配對（字串裡的括號不算）', () {
      const text = '{ "}" }';
      expect(matchBracket(text, 0, same: (a, b) => (a >= 2 && a <= 4) == (b >= 2 && b <= 4)), (
        start: 0,
        end: 6,
        matched: true,
      ));
      expect(matchBracket(text, 0), (start: 0, end: 3, matched: true));
    });
  });
}
