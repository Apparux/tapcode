// 電腦上右側欄的版面：並排在對話旁邊、浮在對話上面，或收著；卡片多寬、放寬時能拖多寬。對應 web/src/inspectorLayout.ts 與
// App.tsx 的 inspectorDocked；測試在 test/logic/inspector_layout_test.dart（搬自 inspectorLayout.test.ts，CSS 的長度換成
// 算好的數字）。寬度都是 CSS 像素：[viewport] 是視窗寬，[room] 是會話區（視窗寬扣掉左邊的會話欄或收起的那一排）。
import 'dart:math' as math;

/// 右側欄現在的樣子。
enum PanelMode { docked, floating }

/// 卡片四周露出底色的寬度（左右各 8）：這一欄比卡片寬這麼多。
const panelGutter = 16.0;

/// 看 diff、預覽時放寬：預設 760（選了左右對照 1100），拖動把手以後照拖好的，最窄 320。
const wideMin = 320.0;
const wideNormal = 760.0;
const wideSplit = 1100.0;

/// 對話區還留得下 560 時並排；不夠寬時浮在對話上面。
bool inspectorDocked({required double room, required double width}) => room >= width + panelGutter + 560;

/// 收起的那一刻要不要讓卡片滑出去：從開著（並排或浮層）變成收著、沒有要求減少動態效果時，記著原本是哪一種；打開、在並排
/// 與浮層之間換、本來就收著時不必。
PanelMode? leavingAfter(PanelMode? mode, PanelMode? last, {required bool reduced}) =>
    mode != null || last == null || reduced ? null : last;

/// 卡片的寬度：平常照設定；看 diff、預覽時放寬——浮層最多到視窗寬減 48；並排時對話區至少留 560（選了左右對照時 480），
/// 扣掉卡片四周的空隙。
double inspectorCardWidth({
  required double width,
  required bool wide,
  double? wideWidth,
  required bool floating,
  required bool split,
  required double viewport,
  required double room,
}) {
  if (!wide) return width;
  final want = wideWidth ?? (split ? wideSplit : wideNormal);
  if (floating) return math.min(want, viewport - 48);
  return math.min(want, math.max(wideMin, room - (split ? 480 : 560) - panelGutter));
}

/// 放寬時拖動的範圍：跟 [inspectorCardWidth] 同一個限制，拖的時候看到的就是放手以後的寬度。
({double min, double max}) inspectorWideRange({
  required double viewport,
  required double room,
  required bool floating,
  required bool split,
}) {
  final space = floating ? viewport - 48 : room - (split ? 480 : 560) - panelGutter;
  return (min: wideMin, max: math.max(wideMin, space.floorToDouble()));
}
