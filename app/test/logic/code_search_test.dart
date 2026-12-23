// 程式碼編輯器的搜尋與取代（logic/code_search.dart）：照 CodeMirror 的 SearchQuery。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/code_search.dart';

List<String> found(String text, CodeQuery query) => [
  for (final match in query.matches(text)) text.substring(match.start, match.end),
];

void main() {
  const text = 'Bash(npm) bash Bashful\nbash';

  test('不分大小寫；勾 match case 才分', () {
    expect(found(text, const CodeQuery(search: 'bash')), ['Bash', 'bash', 'Bash', 'bash']);
    expect(found(text, const CodeQuery(search: 'bash', caseSensitive: true)), ['bash', 'bash']);
  });

  test('by word：前後要是字的邊界', () {
    expect(found(text, const CodeQuery(search: 'bash', wholeWord: true)), ['Bash', 'bash', 'bash']);
  });

  test('regexp；寫錯的正規表示式不算有效', () {
    expect(found(text, const CodeQuery(search: r'\(\w+\)', regexp: true)), ['(npm)']);
    expect(const CodeQuery(search: '(', regexp: true).valid, isFalse);
    expect(const CodeQuery().valid, isFalse);
  });

  test(r'不是正規表示式時 \n、\t 是換行、Tab', () {
    expect(found(text, const CodeQuery(search: r'Bashful\nbash')), ['Bashful\nbash']);
  });

  test('下一個從選取的結尾往後找、找到最後繞回開頭；只有選的這一個時不動', () {
    const query = CodeQuery(search: 'bash');
    expect(query.next(text, const TextRange(start: 0, end: 4)), const TextRange(start: 10, end: 14));
    expect(query.next(text, const TextRange(start: 23, end: 27)), const TextRange(start: 0, end: 4));
    expect(const CodeQuery(search: 'npm').next(text, const TextRange(start: 5, end: 8)), isNull);
  });

  test('上一個從選取的開頭往前找、繞回結尾', () {
    const query = CodeQuery(search: 'bash');
    expect(query.previous(text, const TextRange(start: 10, end: 14)), const TextRange(start: 0, end: 4));
    expect(query.previous(text, const TextRange(start: 0, end: 4)), const TextRange(start: 23, end: 27));
  });

  test(r'正規表示式的取代：$&、$1、$$', () {
    const query = CodeQuery(search: r'(\w+)\((\w+)\)', regexp: true, replace: r'$2:$1 [$&] $$');
    expect(query.replacementFor(text, const TextRange(start: 0, end: 9)), r'npm:Bash [Bash(npm)] $');
    expect(
      const CodeQuery(search: 'x', replace: r'a\tb').replacementFor('x', const TextRange(start: 0, end: 1)),
      'a\tb',
    );
  });
}
