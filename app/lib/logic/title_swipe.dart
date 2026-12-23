// 手機頂欄的標題左右滑換會話：方向怎麼判斷、標題跟著手指走多少、放手時切不切、相鄰的是哪兩個會話。
// 對應 web/src/TopbarNav.tsx 的 SwipeTitle（門檻與手勢）與 web/src/App.tsx 的 topbarNav.neighbours；畫法與手勢在
// lib/pages/session/swipe_title.dart。
import 'dart:math' as math;

import '../api/models.dart';
import 'session_order.dart';

/// 標題和從旁邊滑進來的相鄰標題之間的距離（`GAP`）。
const titleGap = 28.0;

/// 移動超過這麼多才判斷方向（`SLOP`）：在這之前可能是點擊或往下滑。
const titleSlop = 10.0;

/// 從螢幕左右邊緣這麼近的地方按下的不算（web/src/edgeSwipe.ts 的 `EDGE`）：那裡是拉出會話欄的手勢。頂欄的標題本來
/// 就離邊緣夠遠，這是保險。
const swipeEdge = 24.0;

/// 那一邊沒有會話時越拉越緊：位移是 `offset / (1 + |offset| / 60)`，放手彈回來。
const _rubber = 60.0;

/// 往拉的方向一甩：速度超過這個（px/ms）而且拉過 [_flickDistance] 也切過去。
const flickSpeed = 0.45;
const _flickDistance = 28.0;

/// 放手時拉過標題寬度的這麼多就切過去。
const _commitShare = 0.28;

/// 手指從按下的地方移了多少之後怎麼看待這一下。
enum SwipeIntent {
  /// 還沒移出 [titleSlop]：可能是點擊，先不判斷。
  undecided,

  /// 以上下為主：不是在切換，交給別的手勢。
  vertical,

  /// 以左右為主：開始切換。
  horizontal,
}

/// 手指從按下的地方移了 ([dx], [dy])：兩個方向都還沒超過 [titleSlop] 時不判斷；左右不到上下的 1.5 倍算上下為主。
SwipeIntent swipeIntent(double dx, double dy) {
  if (dx.abs() < titleSlop && dy.abs() < titleSlop) return SwipeIntent.undecided;
  if (dx.abs() < dy.abs() * 1.5) return SwipeIntent.vertical;
  return SwipeIntent.horizontal;
}

/// 會話欄裡這個會話上面那一列（[prev]，往右滑換過去）與下面那一列（[next]，往左滑換過去）；到頭了是 null。
typedef Neighbours = ({Session? prev, Session? next});

/// 會話欄裡這個會話上面、下面那一列：只走看得到的列，與 Alt＋↑／↓ 同一個順序（見 session_order.dart 的
/// stepSession）。
Neighbours neighboursOf(NavOrder order, String id) {
  Session? find(String? target) =>
      target == null ? null : order.all.where((session) => session.id == target).firstOrNull;
  return (
    prev: find(stepSession(order.all, order.visible, id, -1)),
    next: find(stepSession(order.all, order.visible, id, 1)),
  );
}

/// 往這一邊拉（[offset] 負的是往左）換到哪個會話：往左是下一個、往右是上一個。
Session? swipeTarget(Neighbours neighbours, double offset) => offset < 0 ? neighbours.next : neighbours.prev;

/// 標題的位移：那一邊有會話（[target]）時跟著手指；沒有時越拉越緊。
double swipeShift(double offset, {required bool target}) => target ? offset : offset / (1 + offset.abs() / _rubber);

/// [swipeShift] 反過來：從標題現在的位移找回手指拉了多少（彈回的途中又按住時，從那裡接著拉）。
double swipeOffset(double shift, {required bool target}) {
  if (target) return shift;
  // 越拉越緊的位移最多接近 60：再遠的都當成拉到很遠。
  final left = math.max(1 - shift.abs() / _rubber, 0.01);
  return shift / left;
}

/// 越拉越緊時，手指移動一點標題移動多少（[swipeShift] 的斜率，用標題的位移算）：放手時手指的速度照它縮小再交給
/// 彈簧，標題不會突然飛出去。
double swipeSlope(double shift, {required bool target}) {
  if (target) return 1;
  final left = math.max(1 - shift.abs() / _rubber, 0.0);
  return left * left;
}

/// 放手時切不切過去：那一邊有會話（[target]），而且標題移過寬度（[width]）的 28%，或往拉的方向一甩
/// （[velocity] 是 px/ms，超過 0.45）且移過 28。
bool swipeCommits({required double shift, required double velocity, required double width, required bool target}) {
  if (!target) return false;
  final flick = velocity.abs() > flickSpeed && velocity.sign == shift.sign;
  return shift.abs() > width * _commitShare || (flick && shift.abs() > _flickDistance);
}

/// 系統設了減少動態效果時標題不移動，只照拉的距離淡出：不透明度是 1 減去「距離 ÷ 200」，最低 0.4。
double swipeFade(double shift) => 1 - math.min(0.6, shift.abs() / 200);
