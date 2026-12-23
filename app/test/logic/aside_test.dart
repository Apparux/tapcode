// 選字的「引用」（logic/aside.dart）：整理選到的字、引用格式、接在草稿後面。預期值照網頁端 web/src/aside.test.ts。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/aside.dart';

void main() {
  test('整理選到的字：統一換行、去掉行尾空白與頭尾空行、連續空行併成一行；程式碼留著縮排', () {
    expect(cleanQuote('\r\n  第一行  \r\n\r\n\r\n\r\n第二行 \n\n'), '第一行\n\n第二行');
    expect(cleanQuote('\n    if (a) {\n      b();\n    }\n', code: true), '    if (a) {\n      b();\n    }');
    expect(cleanQuote('   '), '');
  });

  test('太長的截掉，照 Unicode 字元算，後面寫「…」', () {
    expect(cleanQuote('😀😀😀😀', limit: 3), '😀😀😀…');
    expect(cleanQuote('abc def', limit: 4), 'abc…');
  });

  test('引用格式：每一行前面加「> 」，空行寫「>」；程式碼包在 ``` 裡（裡面有 ``` 時用四個）', () {
    expect(quoteBlock('第一行\n\n第二行'), '> 第一行\n>\n> 第二行\n\n');
    expect(quoteBlock('a = 1', code: true), '```\na = 1\n```\n\n');
    expect(quoteBlock('```js\nx\n```', code: true), '````\n```js\nx\n```\n````\n\n');
  });

  test('接在草稿後面：沒有草稿時就是引用，有的話空一行接上', () {
    expect(withQuote('', '> a\n\n'), '> a\n\n');
    expect(withQuote('先写的  \n\n', '> a\n\n'), '先写的\n\n> a\n\n');
  });
}
