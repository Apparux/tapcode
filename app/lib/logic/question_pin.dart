// 往下讀一輪回覆時，停在頁頂的是哪一句、被下一句推到哪裡。只看清單這時建出來的項目：清單是按需建出的，比建出來的最早一項
// 還早的一定都在畫面上方，所以那一句還沒建出來時照樣知道是它。畫面在 pages/session/question_pin.dart。
import 'dart:math' as math;

/// 停在頁頂的那一句：[turn] 是第幾輪，-1 是讀進來的第一輪再前面那一輪（提問還沒讀進來）；[top] 是它的上緣（被推走時
/// 小於停留的位置）；[cover] 是那一句下面那段淡出的底色有多濃（0 到 1），[hide] 是那一句所在的一整行有多濃。
typedef PinSpot = ({int turn, double top, double cover, double hide});

/// 停留的位置（頁頂往下）：電腦、手機。跟下一句之間至少隔 [pinGap]。
const pinStick = 12.0;
const pinStickMobile = 8.0;
const pinGap = 20.0;

/// 原本的泡泡離開停留的位置這麼遠時，下面那段底色才全濃：濃淡只照捲動的位置，不另外計時，來回捲動不會閃。那一句所在的
/// 一整行要快得多：停著的跟原本的錯開幾個像素就看得出是兩份，旁邊的時間也會跟經過的內容疊在一起。
const pinFade = 16.0;
const pinHide = 4.0;

/// 背後的底色在那一句下面再往下淡出這麼長。
const pinTail = 24.0;

/// 現在該停哪一句。[turns] 是每一輪的開頭在清單的第幾個單位（由早到晚）；[ask] 答某一輪的開頭是不是畫成你的泡泡：斜線命令、
/// 整個換成卡片的系統通知也是新的一輪（前一句不再停著），但它們自己不停在頁頂。[shown] 是建出來的單位在頁面裡的上下緣，
/// [height] 是停著的那一行多高，[stick] 是停在哪裡，[gap] 是跟下一句至少隔多遠；[earlier] 是讀進來的第一輪之前還有內容
/// （知道那一句問什麼）。
///
/// 泡泡整個捲過停留的位置才換成停著的那一行：只有一行的泡泡剛好疊在原處，看不出交接；好幾行的等最後一行也到了才換，
/// 不會同時看到兩份。
PinSpot? questionPin({
  required List<int> turns,
  required bool Function(int turn) ask,
  required Map<int, ({double top, double bottom})> shown,
  required double stick,
  required double height,
  double gap = pinGap,
  bool earlier = false,
}) {
  if (shown.isEmpty || height <= 0) return null;
  final first = shown.keys.reduce(math.min);
  final last = shown.keys.reduce(math.max);
  // 建出來的最早一項之前（含）的最後一輪。
  var low = 0;
  var high = turns.length;
  while (low < high) {
    final middle = (low + high) >> 1;
    if (turns[middle] < first) {
      low = middle + 1;
    } else {
      high = middle;
    }
  }
  var turn = low - 1;
  var past = pinFade;
  var known = turn >= 0;
  if (!known && earlier) {
    // 讀進來的第一輪之前那幾項：最上面一項已經捲到停留的位置，才算在讀那一輪。
    final top = shown[first]!.top;
    if ((turns.isEmpty || first < turns.first) && top <= stick) {
      known = true;
      past = stick - top;
    }
  }
  double? next;
  for (var at = low; at < turns.length; at++) {
    final span = shown[turns[at]];
    if (span == null) {
      if (turns[at] > last) break;
      continue;
    }
    final passed = stick + height - span.bottom;
    // 剛好在原處（點了回到開頭）也算還沒捲過：原本的泡泡看得到、按得到，不必再停一份。
    if (passed <= 0.5) {
      next = span.top;
      break;
    }
    turn = at;
    known = true;
    past = passed;
  }
  if (!known || (turn >= 0 && !ask(turn))) return null;
  final top = next == null ? stick : math.min(stick, next - gap - height);
  if (top + height <= 0) return null;
  double share(double length) => (past / length).clamp(0.0, 1.0);
  return (turn: turn, top: top, cover: share(pinFade), hide: share(pinHide));
}

/// 停著的那一行寫的字：換行與連續的空白併成一個；很長的只取開頭（後面反正省略）。
String pinText(String text) =>
    (text.length > 400 ? text.substring(0, 400) : text).replaceAll(RegExp(r'\s+'), ' ').trim();
