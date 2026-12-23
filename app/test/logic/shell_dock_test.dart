// 對話下面的終端面板的高度（logic/shell_dock.dart）：案例與預期值照網頁端 web/src/shellDock.test.ts。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/shell_dock.dart';

void main() {
  group('shellDockHeight', () {
    test('沒存過是預設的高度；存過的照存的', () {
      expect(shellDockHeight(null, 860), shellDockInitial);
      expect(shellDockHeight(320, 860), 320);
    });

    test('不超出範圍', () {
      expect(shellDockHeight(40, 860), shellDockMin);
      expect(shellDockHeight(5000, 2000), shellDockMax);
    });

    test('會話區不夠高：先讓給上面的對話與輸入卡，面板最矮也有 min', () {
      expect(shellDockHeight(500, 700), 700 - 260);
      expect(shellDockHeight(500, 300), shellDockMin);
    });

    test('還沒量到會話區（0）：照存的', () {
      expect(shellDockHeight(500, 0), 500);
    });
  });

  group('shellDockTop', () {
    test('拖動時最高讓上面留 260，不超過範圍、不低於最矮', () {
      expect(shellDockTop(860), 600);
      expect(shellDockTop(3000), shellDockMax);
      expect(shellDockTop(300), shellDockMin);
      expect(shellDockTop(0), shellDockMax);
    });
  });

  group('shellDocked', () {
    test('只有電腦、選了對話下面才放在下面', () {
      expect(shellDocked('bottom', mobile: false), isTrue);
      expect(shellDocked('bottom', mobile: true), isFalse);
      expect(shellDocked('side', mobile: false), isFalse);
    });
  });
}
