// 輸入框裡的上傳小膠囊：草稿與輸入框的字互換、位置互換、名稱（照 web/src/pillDoc.test.ts 的案例，預期值不改；ProseMirror
// 的段落換成輸入框裡的換行，一個小膠囊是一個字元）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/composer.dart' show spacedRefs;
import 'package:tap_code/logic/pill_field.dart';

const a = '@.tap-code/uploads/a-1a2b3c.png';
const b = '@.tap-code/uploads/b-4d5e6f.jpeg';
const log = '.tap-code/uploads/build-9f8e7d.log';

void main() {
  test('上傳引用換成一個字元；換回草稿一字不差', () {
    final codes = PillCodes();
    final draft = '比较 $a 和 $b\n\n再看 $log';
    final field = codes.encode(draft);
    expect(field.length, '比较 '.length + 1 + ' 和 '.length + 1 + '\n\n再看 '.length + 1);
    expect(codes.pillsIn(field).map((item) => item.index), [3, 7, 13]);
    expect(codes.decode(field), draft);
    for (final text in ['', '\n', 'a\n', a, '$a$b', '看$a好']) {
      expect(codes.decode(codes.encode(text)), text);
    }
  });

  test('同一個引用同一個字元，換一個輸入卡也認得同一個引用（用的是自己的那一份）', () {
    final codes = PillCodes();
    final field = codes.encode('$a $b $a');
    expect(field.codeUnitAt(0), field.codeUnitAt(4));
    expect(field.codeUnitAt(0), isNot(field.codeUnitAt(2)));
    expect(codes.refOf(field.codeUnitAt(2)), b);
    expect(codes.isPill('a'.codeUnitAt(0)), isFalse);
  });

  test('小膠囊的名稱：圖片照第一次出現的順序，檔案寫原本的檔名', () {
    final codes = PillCodes();
    final field = codes.encode('$b $a\n$b $log');
    final pills = codes.pillsIn(field);
    expect(pills.map((item) => item.pill.label), ['图片 1', '图片 2', '图片 1', 'build.log']);
    expect(pills[0].pill.from, 0);
    expect(pills[1].pill.from, b.length + 1);
    expect(pills[1].pill.ref, a);
    expect(pills[1].pill.to, b.length + 1 + a.length);
  });

  test('位置互換：小膠囊在輸入框裡佔一格、在草稿裡是整個引用', () {
    final codes = PillCodes();
    final draft = '看 $a 好\n下一行';
    final field = codes.encode(draft);
    // 「看 」之後是小膠囊（輸入框位置 2），小膠囊之後是 3。
    expect(codes.toField(draft, 2), 2);
    expect(codes.toField(draft, 2 + a.length), 3);
    expect(codes.toDraft(field, 2), 2);
    expect(codes.toDraft(field, 3), 2 + a.length);
    // 落在引用中間：近的那一邊。
    expect(codes.toField(draft, 4), 2);
    expect(codes.toField(draft, 2 + a.length - 2), 3);
    // 第二行的開頭。
    final second = draft.indexOf('下');
    expect(codes.toField(draft, second), field.indexOf('下'));
    expect(codes.toDraft(field, field.indexOf('下')), second);
    expect(codes.toField(draft, draft.length), field.length);
    for (var offset = 0; offset <= draft.length; offset++) {
      final pos = codes.toField(draft, offset);
      if (offset <= 2 || offset >= 2 + a.length) expect(codes.toDraft(field, pos), offset);
    }
  });

  test('小膠囊緊貼著英文字：草稿裡接在一起，送出時補上空白', () {
    final codes = PillCodes();
    final field = 'look${String.fromCharCode(codes.codeOf(a))}here';
    final draft = codes.decode(field);
    expect(draft, 'look${a}here');
    expect(spacedRefs(draft), 'look $a here');
    expect(codes.decode(codes.encode(draft)), draft);
  });

  test('退格刪掉那一個字元：整個引用從草稿裡拿掉', () {
    final codes = PillCodes();
    final field = codes.encode('看 $a 好');
    final deleted = field.substring(0, 2) + field.substring(3);
    expect(codes.decode(deleted), '看  好');
  });

  test('碼位用完一輪：從頭換掉最早的', () {
    final codes = PillCodes();
    final first = codes.codeOf('@.tap-code/uploads/x-000000.png');
    for (var i = 1; i <= pillLast - pillFirst; i++) {
      codes.codeOf('@.tap-code/uploads/x-${i.toRadixString(16).padLeft(6, '0')}.png');
    }
    expect(codes.refOf(pillLast), isNotNull);
    final again = codes.codeOf('@.tap-code/uploads/y-000000.png');
    expect(again, first);
    expect(codes.refOf(first), '@.tap-code/uploads/y-000000.png');
  });
}
