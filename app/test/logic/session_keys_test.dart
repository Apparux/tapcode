// 電腦上的快捷鍵（lib/logic/session_keys.dart，對應 web/src/useSessionKeys.ts 與 App.tsx 的 keydown；網頁端沒有單獨的測試，
// 這裡照它的寫法補）：寫法、哪些組合算、哪些不攔。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/session_keys.dart';

KeyPress press(String key, {bool meta = false, bool ctrl = false, bool alt = false, bool shift = false}) =>
    (key: key, meta: meta, ctrl: ctrl, alt: alt, shift: shift);

void main() {
  test('寫法：Mac 用符號接在一起，其他系統用 + 接', () {
    expect(keyHint(['alt', 'shift', '↓'], mac: true), '⌥⇧↓');
    expect(keyHint(['alt', 'shift', '↓'], mac: false), 'Alt+Shift+↓');
    expect(keyHint(['mod', 'shift', 'F'], mac: false), 'Ctrl+Shift+F');
    expect(keyHint(['mod', '1–9'], mac: true), '⌘1–9');
    expect(keyHint(['mod', 'B'], mac: false), 'Ctrl+B');
  });

  test('Alt＋↑／↓ 換會話，加 Shift 是等你或有新回复的；同時按 ⌘ 或 Ctrl 不算', () {
    expect(sessionKey(press('ArrowDown', alt: true), mac: true), isA<StepKey>().having((key) => key.delta, 'delta', 1));
    final calling = sessionKey(press('ArrowUp', alt: true, shift: true), mac: false);
    expect(
      calling,
      isA<StepKey>().having((key) => key.calling, 'calling', isTrue).having((key) => key.delta, 'delta', -1),
    );
    expect(sessionKey(press('ArrowDown', alt: true, meta: true), mac: true), isNull);
    expect(sessionKey(press('ArrowDown', alt: true, ctrl: true), mac: false), isNull);
    expect(sessionKey(press('ArrowDown'), mac: true), isNull);
  });

  test('⌘／Ctrl＋1–9 是置頂的會話；同時按另一個修飾鍵、Alt、Shift，或 0 都不算', () {
    expect(sessionKey(press('1', meta: true), mac: true), isA<PinnedKey>().having((key) => key.slot, 'slot', 0));
    expect(sessionKey(press('9', ctrl: true), mac: false), isA<PinnedKey>().having((key) => key.slot, 'slot', 8));
    expect(sessionKey(press('1', ctrl: true), mac: true), isNull);
    expect(sessionKey(press('1', meta: true, ctrl: true), mac: true), isNull);
    expect(sessionKey(press('2', ctrl: true, meta: true), mac: false), isNull);
    expect(sessionKey(press('3', ctrl: true, shift: true), mac: false), isNull);
    expect(sessionKey(press('0', ctrl: true), mac: false), isNull);
  });

  test('⌘K 搜尋面板、⌘⇧F 搜索所有对话、⌘B 側欄、⌘E 標籤頁總覽（只在電腦版）；其他系統終端有焦點時 Ctrl 組合鍵屬於 CLI', () {
    expect(appKey(press('k', meta: true), mac: true), AppKey.palette);
    expect(appKey(press('f', meta: true, shift: true), mac: true), AppKey.searchAll);
    expect(appKey(press('f', ctrl: true, shift: true), mac: false), AppKey.searchAll);
    expect(appKey(press('b', ctrl: true), mac: false), AppKey.sidebar);
    expect(appKey(press('b', ctrl: true), mac: false, desktop: false), isNull);
    expect(appKey(press('e', meta: true), mac: true), AppKey.tabOverview);
    expect(appKey(press('e', ctrl: true), mac: false), AppKey.tabOverview);
    expect(appKey(press('e', ctrl: true), mac: false, desktop: false), isNull);
    expect(appKey(press('e', ctrl: true), mac: false, terminal: true), isNull);
    expect(appKey(press('e', meta: true), mac: true, terminal: true), AppKey.tabOverview);
    expect(appKey(press('k', ctrl: true), mac: false, terminal: true), isNull);
    // Mac 的 ⌘ 不是終端的組合鍵：終端有焦點時照樣作用。
    expect(appKey(press('k', meta: true), mac: true, terminal: true), AppKey.palette);
    expect(appKey(press('k', meta: true, alt: true), mac: true), isNull);
    expect(appKey(press('k', meta: true, shift: true), mac: true), isNull);
    expect(appKey(press('f', meta: true), mac: true), isNull);
    expect(appKey(press('k', ctrl: true), mac: true), isNull);
  });
}
