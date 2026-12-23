// 直接鍵入：輸入法的一次改動換成送進終端的 DEL 與字（lib/logic/terminal_typing.dart）。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/terminal_typing.dart';

/// 輸入框平常放著的兩個看不見的字。
const z = typingPlaceholder;

/// 一個看不見的字。
final z1 = typingPlaceholder.substring(1);

/// 拼音的音節分隔（U+2006）。
final gap = String.fromCharCode(0x2006);

/// 組合用的尖音符（U+0301）。
final acute = String.fromCharCode(0x0301);

TextEditingValue v(String text, {TextRange composing = TextRange.empty}) => TextEditingValue(
  text: text,
  selection: TextSelection.collapsed(offset: text.length),
  composing: composing,
);

void main() {
  test('打字、預測列選詞、貼上：只送多出來的字，換行換成回車', () {
    expect(typedEdit(v(z), v('${z}e')), (deletes: 0, text: 'e'));
    // 清回的通知尚未到達平台：輸入法在舊的字後面接著打，只送新打的那一個字。
    expect(typedEdit(v('${z}e'), v('${z}ec')), (deletes: 0, text: 'c'));
    expect(typedEdit(v('${z}ec'), v('${z}ech')), (deletes: 0, text: 'h'));
    expect(typedEdit(v(z), v('${z}hello ')), (deletes: 0, text: 'hello '));
    // 貼上多行的字、CLI 沒開括號粘貼：換行換成回車。
    expect(typedEdit(v(z), v('${z}ls -la\nexit\r\nend')), (deletes: 0, text: 'ls -la\rexit\rend'));
    expect(typedEdit(v(z), v(z)), (deletes: 0, text: ''));
  });

  test('從鍵盤貼上多行的字：照括號粘貼送，先刪的字照舊送 DEL；單獨的換行、不含換行的多字照舊', () {
    const open = '\x1b[200~';
    const close = '\x1b[201~';
    expect(typedEdit(v(z), v('${z}ls -la\nexit\r\nend'), bracketed: true), (
      deletes: 0,
      text: '${open}ls -la\rexit\rend$close',
    ));
    expect(typedEdit(v(z), v('${z}ls -la\nexit\r\nend')), (deletes: 0, text: 'ls -la\rexit\rend'));
    // 只有換行的兩個字、只有 `\r` 的換行也算貼上；字裡的粘貼標記拿掉，不會提早結束粘貼。
    expect(typedEdit(v(z), v('$z\n\n'), bracketed: true), (deletes: 0, text: '$open\r\r$close'));
    expect(typedEdit(v(z), v('${z}a\rb'), bracketed: true), (deletes: 0, text: '${open}a\rb$close'));
    expect(typedEdit(v(z), v('${z}x$close\nrm -rf'), bracketed: true), (deletes: 0, text: '${open}x\rrm -rf$close'));
    // 清回的通知尚未到達平台時貼上：只包新貼上的字。
    expect(typedEdit(v('${z}ab'), v('${z}ab\npwd\n'), bracketed: true), (deletes: 0, text: '$open\rpwd\r$close'));
    // 先刪再換上多行的字（選取打過的字再貼上）：刪掉的字照舊先送 DEL；後面重打的字一起包進去。
    expect(typedEdit(v('${z}ab'), v('${z}x\ny'), bracketed: true), (deletes: 2, text: '${open}x\ry$close'));
    expect(typedEdit(v('${z}abc'), v('${z}aX\nYbc'), bracketed: true), (deletes: 2, text: '${open}X\rYbc$close'));
    // 單獨的換行（按回車）照舊送回車，`\r\n` 也只算一個字。
    expect(typedEdit(v(z), v('$z\n'), bracketed: true), (deletes: 0, text: '\r'));
    expect(typedEdit(v(z), v('$z\r'), bracketed: true), (deletes: 0, text: '\r'));
    expect(typedEdit(v(z), v('$z\r\n'), bracketed: true), (deletes: 0, text: '\r'));
    expect(typedEdit(v('${z}ls'), v('${z}ls\n'), bracketed: true), (deletes: 0, text: '\r'));
    // 不含換行的多字（預測列、自動修正、選字）、表情照舊逐字送。
    expect(typedEdit(v(z), v('${z}hello '), bracketed: true), (deletes: 0, text: 'hello '));
    expect(typedEdit(v('${z}teh'), v('${z}the'), bracketed: true), (deletes: 2, text: 'he'));
    expect(typedEdit(v(z), v('$z👍'), bracketed: true), (deletes: 0, text: '👍'));
    expect(typedEdit(v(z), v('$z👍🎉'), bracketed: true), (deletes: 0, text: '👍🎉'));
    // 組字中的字不送；選字時只送選定的字。
    expect(typedEdit(v(z), v('${z}ni', composing: const TextRange(start: 2, end: 4)), bracketed: true), (
      deletes: 0,
      text: '',
    ));
    expect(typedEdit(v('${z}ni', composing: const TextRange(start: 2, end: 4)), v('$z你好'), bracketed: true), (
      deletes: 0,
      text: '你好',
    ));
  });

  test('退格：刪掉的字一個送一個 DEL，看不見的字被刪掉也送（空的輸入框按退格）', () {
    expect(typedEdit(v(z), v(z1)), (deletes: 1, text: ''));
    expect(typedEdit(v(z1), v('')), (deletes: 1, text: ''));
    // 長按退格改成一次刪一個詞：兩個看不見的字一起刪掉。
    expect(typedEdit(v(z), v('')), (deletes: 2, text: ''));
    expect(typedEdit(v('${z}ab'), v('${z}a')), (deletes: 1, text: ''));
    // 表情（兩個碼元）、組合字元算一個字。
    expect(typedEdit(v('$z👍'), v(z)), (deletes: 1, text: ''));
    expect(typedEdit(v('${z}e$acute'), v(z)), (deletes: 1, text: ''));
    expect(typedEdit(v('${z}a'), v('${z}a👍')), (deletes: 0, text: '👍'));
    expect(typedEdit(v('$z😀'), v('$z😁')), (deletes: 1, text: '😁'));
  });

  test('拼音：組字範圍裡的字不送，選字時只送選定的字，分隔不送', () {
    expect(typedEdit(v(z), v('${z}n', composing: const TextRange(start: 2, end: 3))), (deletes: 0, text: ''));
    expect(
      typedEdit(
        v('${z}ni', composing: const TextRange(start: 2, end: 4)),
        v('${z}ni${gap}h', composing: const TextRange(start: 2, end: 6)),
      ),
      (deletes: 0, text: ''),
    );
    // 組字中按退格。
    expect(
      typedEdit(
        v('${z}ni${gap}h', composing: const TextRange(start: 2, end: 6)),
        v('${z}ni', composing: const TextRange(start: 2, end: 4)),
      ),
      (deletes: 0, text: ''),
    );
    expect(typedEdit(v('${z}ni${gap}hao', composing: const TextRange(start: 2, end: 8)), v('$z你好')), (
      deletes: 0,
      text: '你好',
    ));
    // 已打好的字後面接著組字、選字。
    expect(typedEdit(v('$z你好s', composing: const TextRange(start: 4, end: 5)), v('$z你好世')), (deletes: 0, text: '世'));
    // 組字沒換字就確定（失去焦點這類）：送字母本身，不帶分隔。
    expect(typedEdit(v('${z}ni${gap}hao', composing: const TextRange(start: 2, end: 8)), v('${z}ni${gap}hao')), (
      deletes: 0,
      text: 'nihao',
    ));
    expect(composingText(v('${z}ni', composing: const TextRange(start: 2, end: 4))), 'ni');
    expect(composingText(v('${z}ni')), isNull);
  });

  test('自動修正、替換前一個詞：刪掉的字送 DEL，再送換上的字；後面留著的字刪掉再重打', () {
    expect(typedEdit(v('${z}teh'), v('${z}the')), (deletes: 2, text: 'he'));
    expect(typedEdit(v('${z}teh '), v('${z}the ')), (deletes: 3, text: 'he '));
    expect(typedEdit(v('${z}he'), v('${z}hello ')), (deletes: 0, text: 'llo '));
    // 輸入框裡的游標在中間（空白鍵當觸控板移過）：後面的字刪掉再重打，終端那一行跟輸入框一致。
    expect(typedEdit(v('${z}abc'), v('${z}aXbc')), (deletes: 2, text: 'Xbc'));
    // 游標在兩個看不見的字中間時打字：看不見的字不送、不刪。
    expect(typedEdit(v(z), v('${z1}x$z1')), (deletes: 0, text: 'x'));
  });
}
