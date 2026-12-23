// 跟著對話裡按鈕的小框什麼時候收起（lib/logic/anchor_follow.dart）：按鍵那幾項搬自網頁端 web/src/anchorFollow.test.ts 的
// keyScrolls（預期值不改）；捲動那幾項對應 anchorShown（App 用 Rect.overlaps，加上「使用者自己捲的」）。
import 'dart:ui' show Rect;

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/anchor_follow.dart';

void main() {
  group('keyScrolls：哪些按鍵算使用者自己捲動', () {
    final scrolling = [
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.pageUp,
      LogicalKeyboardKey.pageDown,
      LogicalKeyboardKey.home,
      LogicalKeyboardKey.end,
    ];

    test('方向鍵上下、PageUp／PageDown、Home／End 在按鈕上、頁面上都會捲動', () {
      for (final key in scrolling) {
        expect(keyScrolls(key, KeyTarget.other), isTrue, reason: key.debugName);
        expect(keyScrolls(key, KeyTarget.control), isTrue, reason: key.debugName);
      }
    });

    test('在輸入框裡不算（方向鍵移游標、空白鍵打字）', () {
      for (final key in [...scrolling, LogicalKeyboardKey.space]) {
        expect(keyScrolls(key, KeyTarget.editable), isFalse, reason: key.debugName);
      }
    });

    test('空白鍵：在頁面上捲動；在按鈕上是按下它；帶 Ctrl、⌘、Alt 時不算', () {
      expect(keyScrolls(LogicalKeyboardKey.space, KeyTarget.other), isTrue);
      expect(keyScrolls(LogicalKeyboardKey.space, KeyTarget.control), isFalse);
      expect(keyScrolls(LogicalKeyboardKey.space, KeyTarget.other, ctrl: true), isFalse);
      expect(keyScrolls(LogicalKeyboardKey.space, KeyTarget.other, meta: true), isFalse);
      expect(keyScrolls(LogicalKeyboardKey.space, KeyTarget.other, alt: true), isFalse);
    });

    test('其他的鍵不算（左右方向鍵、字、Esc、Tab、Enter）', () {
      for (final key in [
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.arrowRight,
        LogicalKeyboardKey.keyA,
        LogicalKeyboardKey.escape,
        LogicalKeyboardKey.tab,
        LogicalKeyboardKey.enter,
      ]) {
        expect(keyScrolls(key, KeyTarget.other), isFalse, reason: key.debugName);
      }
    });
  });

  group('closesOnScroll：捲動之後要不要收起', () {
    // 對話的可視範圍：頂欄下面到輸入卡上面。
    const viewport = Rect.fromLTRB(0, 52, 402, 700);
    Rect button(double top) => Rect.fromLTWH(300, top, 26, 26);

    test('使用者自己捲的：收起（按鈕還看得到也一樣）', () {
      expect(closesOnScroll(user: true, anchor: button(400), viewport: viewport), isTrue);
    });

    test('程式捲的、按鈕還看得到：不收（小框跟著按鈕）；露出一點也算看得到', () {
      expect(closesOnScroll(user: false, anchor: button(400), viewport: viewport), isFalse);
      expect(closesOnScroll(user: false, anchor: button(40), viewport: viewport), isFalse);
      expect(closesOnScroll(user: false, anchor: button(690), viewport: viewport), isFalse);
    });

    test('程式把按鈕捲到可視範圍外面：收起', () {
      expect(closesOnScroll(user: false, anchor: button(20), viewport: viewport), isTrue);
      expect(closesOnScroll(user: false, anchor: button(700), viewport: viewport), isTrue);
      expect(closesOnScroll(user: false, anchor: button(760), viewport: viewport), isTrue);
    });

    test('按鈕沒有大小（拿掉了）：收起', () {
      expect(closesOnScroll(user: false, anchor: Rect.zero, viewport: viewport), isTrue);
    });
  });
}
