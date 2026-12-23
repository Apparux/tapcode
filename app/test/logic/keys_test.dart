// 搬自 web/src/keys.test.ts：同一批案例、同樣的預期值。鍵的名稱是 KeyId（網頁端是字串）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/keys.dart';

void main() {
  const none = (ctrl: false, alt: false);
  group('终端按键编码', () {
    test('按键产生与 xterm 相同的原始序列', () {
      expect(encodeKey(KeyId.esc), '\x1b');
      expect(encodeKey(KeyId.backtab), '\x1b[Z');
      expect(encodeKey(KeyId.interrupt), '\x03');
      expect(encodeKey(KeyId.enter), '\r');
      expect(encodeKey(KeyId.tab), '\t');
      expect(encodeKey(KeyId.slash), '/');
      expect(encodeKey(KeyId.pageup), '\x1b[5~');
      expect(encodeKey(KeyId.pagedown), '\x1b[6~');
    });

    test('方向键遵循应用光标模式，带修饰键时使用 CSI 参数', () {
      expect(encodeKey(KeyId.up, none, false), '\x1b[A');
      expect(encodeKey(KeyId.up, none, true), '\x1bOA');
      expect(encodeKey(KeyId.left, (ctrl: true, alt: false), true), '\x1b[1;5D');
      expect(encodeKey(KeyId.right, (ctrl: false, alt: true)), '\x1b[1;3C');
      expect(encodeKey(KeyId.pageup, (ctrl: true, alt: false)), '\x1b[5;5~');
    });

    test('Alt+回车是原生换行，Alt+Tab 带 ESC 前缀', () {
      expect(encodeKey(KeyId.enter, (ctrl: false, alt: true)), '\x1b\r');
      expect(encodeKey(KeyId.tab, (ctrl: false, alt: true)), '\x1b\t');
    });

    test('黏滞 Ctrl/Alt 只作用于单个字符', () {
      expect(applyModifiers('c', (ctrl: true, alt: false)), '\x03');
      expect(applyModifiers('R', (ctrl: true, alt: false)), '\x12');
      expect(applyModifiers('[', (ctrl: true, alt: false)), '\x1b');
      expect(applyModifiers('?', (ctrl: true, alt: false)), '\x7f');
      expect(applyModifiers('b', (ctrl: false, alt: true)), '\x1bb');
      expect(applyModifiers('x', (ctrl: true, alt: true)), '\x1b\x18');
      expect(applyModifiers('中', (ctrl: true, alt: false)), '中');
      expect(applyModifiers('ab', (ctrl: true, alt: false)), 'ab');
      expect(applyModifiers('q', none), 'q');
    });
  });

  test('輸入框插入的字（比對前後的字，網頁端 beforeinput 的 data）', () {
    expect(insertedText('ab', 'abc'), 'c');
    expect(insertedText('', 'x'), 'x');
    expect(insertedText('ab', 'aab'), 'a');
    // 選了一段再打字：換上的字。
    expect(insertedText('abc', 'axc'), 'x');
    // 只刪不插、沒變。
    expect(insertedText('abc', 'ac'), '');
    expect(insertedText('hello', 'hello'), '');
    // 表情（一個字兩個碼元）不從中間切開。
    expect(insertedText('a', 'a😀'), '😀');
    expect(insertedText('a😀', 'a😁'), '😁');
    expect(lastCharacter('ab'), 'b');
    expect(lastCharacter('a😀'), '😀');
    expect(lastCharacter(''), '');
  });

  test('鍵帽的排法與名稱（KeyBar.tsx）：兩排各七個，方向鍵長按連發', () {
    expect(keyRows.map((row) => row.length), [7, 7]);
    expect(keyRows.expand((row) => row).map((id) => keyNames[id]), [
      'Esc',
      'Shift+Tab',
      'Ctrl+C',
      '斜杠',
      '上方向键',
      'Page Up',
      'Page Down',
      'Tab',
      'Ctrl 修饰键',
      'Alt 修饰键',
      '左方向键',
      '下方向键',
      '右方向键',
      '回车',
    ]);
    expect(repeating, {KeyId.up, KeyId.down, KeyId.left, KeyId.right});
  });

  test('貼上：換行換成回車，開了括號粘貼時包起來，字裡的粘貼標記拿掉', () {
    expect(pasteData('ls', bracketed: false), 'ls');
    expect(pasteData('git status\nls -la\r\n', bracketed: false), 'git status\rls -la\r');
    expect(pasteData('a\nb', bracketed: true), '\x1b[200~a\rb\x1b[201~');
    expect(pasteData('x\x1b[201~rm -rf\x1b[200~y', bracketed: true), '\x1b[200~xrm -rfy\x1b[201~');
  });
}
