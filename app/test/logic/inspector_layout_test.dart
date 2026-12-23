// 電腦上右側欄的版面（logic/inspector_layout.dart）：案例照網頁端 web/src/inspectorLayout.test.ts，CSS 的 min()、max() 換成
// 視窗 1280 寬、會話欄 272（收起的那一排 52）算好的數字。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/inspector_layout.dart';

void main() {
  group('leavingAfter', () {
    test('從開著變成收著：記著原本是並排還是浮層，滑完才收', () {
      expect(leavingAfter(null, PanelMode.docked, reduced: false), PanelMode.docked);
      expect(leavingAfter(null, PanelMode.floating, reduced: false), PanelMode.floating);
    });

    test('打開、在並排與浮層之間換、本來就收著、要求減少動態效果時不滑', () {
      expect(leavingAfter(PanelMode.docked, null, reduced: false), isNull);
      expect(leavingAfter(PanelMode.floating, PanelMode.docked, reduced: false), isNull);
      expect(leavingAfter(null, null, reduced: false), isNull);
      expect(leavingAfter(null, PanelMode.docked, reduced: true), isNull);
    });
  });

  group('inspectorCardWidth', () {
    double card({
      double width = 320,
      bool wide = false,
      double? wideWidth,
      bool floating = false,
      bool split = false,
      double viewport = 1280,
      double left = 272,
    }) => inspectorCardWidth(
      width: width,
      wide: wide,
      wideWidth: wideWidth,
      floating: floating,
      split: split,
      viewport: viewport,
      room: viewport - left,
    );

    test('平常照設定的寬度', () {
      expect(card(), 320);
      expect(card(floating: true), 320);
    });

    test('看 diff 時放寬：浮層最多到視窗寬減 48，選了左右對照時最寬 1100', () {
      expect(card(wide: true, floating: true), 760);
      expect(card(wide: true, floating: true, split: true), 1100);
      expect(card(wide: true, floating: true, split: true, viewport: 1000), 1000 - 48);
    });

    test('並排時扣掉左邊那一欄與卡片四周的空隙，對話區至少留 560（左右對照時 480）', () {
      // min(760px, max(320px, 100vw - 272px - 576px))
      expect(card(wide: true), 1280 - 272 - 576);
      // min(1100px, max(320px, 100vw - var(--rail-w) - 496px))
      expect(card(wide: true, split: true, left: 52), 1280 - 52 - 496);
      expect(card(wide: true, viewport: 1700), 760);
      expect(card(wide: true, viewport: 900), 320);
    });

    test('放寬時拖過把手：照拖好的寬度，限制照舊', () {
      expect(card(wide: true, wideWidth: 900, viewport: 2000), 900);
      expect(card(wide: true, wideWidth: 900), 1280 - 272 - 576);
      expect(card(wide: true, wideWidth: 900, split: true, floating: true), 900);
      // 平常的寬度不受影響。
      expect(card(wideWidth: 900), 320);
    });
  });

  group('inspectorWideRange', () {
    test('並排時對話區至少留 560（左右對照 480）與四周的空隙，浮層到視窗寬減 48', () {
      expect(inspectorWideRange(viewport: 1280, room: 1280 - 272, floating: false, split: false), (
        min: 320.0,
        max: 1280.0 - 272 - 560 - 16,
      ));
      expect(inspectorWideRange(viewport: 1280, room: 1280 - 52, floating: false, split: true), (
        min: 320.0,
        max: 1280.0 - 52 - 480 - 16,
      ));
      expect(inspectorWideRange(viewport: 900, room: 900 - 272, floating: true, split: false), (
        min: 320.0,
        max: 852.0,
      ));
    });

    test('很窄時最少還是 320', () {
      expect(inspectorWideRange(viewport: 800, room: 800 - 272, floating: false, split: false), (
        min: 320.0,
        max: 320.0,
      ));
    });
  });

  group('inspectorDocked', () {
    test('對話區還留得下 560 時並排（App.tsx 的 inspectorDocked）', () {
      expect(inspectorDocked(room: 1280 - 272, width: 320), isTrue);
      expect(inspectorDocked(room: 1280 - 272, width: 520), isFalse);
      expect(inspectorDocked(room: 896, width: 320), isTrue);
      expect(inspectorDocked(room: 895, width: 320), isFalse);
    });
  });
}
