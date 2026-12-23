// 登入頁的訪問憑據（logic/access_token.dart）：預期值照網頁端 web/src/accessToken.test.ts。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/access_token.dart';

void main() {
  test('拿掉夾在中間的空白與換行（拼音鍵盤打英文會插入空白）', () {
    expect(cleanToken('  f16c b128 81d5\nbc  '), 'f16cb12881d5bc');
  });

  test('剩下的不是可見的 ASCII 字元時是格式有誤', () {
    expect(cleanToken('令牌abc'), isNull);
    expect(cleanToken(''), '');
  });
}
