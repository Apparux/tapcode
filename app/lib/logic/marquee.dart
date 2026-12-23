// 放不下的一行字左右慢慢滑（輸入卡下方的分支名稱，status_row.dart 的 _BranchName）：多出來幾像素就滑多遠，
// 越長滑越久（每秒 20px 左右，至少 6 秒一輪，含兩頭各停一下）；那一格被擠得太窄時不滑，收成省略號。對應 web/src/marquee.ts；
// 測試在 test/logic/marquee_test.dart（搬自 web/src/marquee.test.ts）。
import 'dart:math' as math;

/// 多出來 `over` 像素時滑多遠、一輪多久（秒）；放得下（差不到兩像素）時不滑。
({int shift, double seconds})? marquee(double over) {
  if (over < 2) return null;
  final extra = over.ceil();
  return (shift: -extra, seconds: math.max(6.0, 4 + extra / 20));
}

/// 那一格窄到這麼多個字寬（em）以下就不滑，收成省略號（MARQUEE_MIN_EM）。
const marqueeMinEm = 2.5;

/// 那一格被擠得太窄（放不下、又不到 2.5 個字寬）：滑起來只看得到一小段字（手機上直接鍵入時左邊多一顆「直接键入」，
/// 分支「main」被擠成「ıai」），改成不滑、收成省略號。[box] 是那一格的寬，[em] 是字級。
bool squeezed(double over, double box, double em) => over >= 2 && box < marqueeMinEm * em;
