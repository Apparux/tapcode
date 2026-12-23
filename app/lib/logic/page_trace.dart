// 頁面診斷的純邏輯（網頁端 web/src/focusTrace.ts 的 fitEvents、unexpected）：送多少筆、什麼時候算「輸入卡忽然失去焦點」。
import 'dart:convert';

/// 後端日誌每則最多 4000 位元組（server/src/logs.rs 的 MESSAGE_LIMIT），超過的截掉後面，偏偏是失去焦點的那一刻。留一點給前面的
/// 「页面诊断：」。
const traceBudget = 3800;

/// 失去焦點前這麼久裡碰過頁面，就是自己點走的，不算。
const touchedWithin = 1200;

int _bytes(Object? value) => utf8.encode(jsonEncode(value)).length;

/// 放得進 [budget] 位元組的最近一段事件（從最舊的丟起）；`dropped` 是丟了幾筆。
({List<Map<String, Object?>> events, int dropped}) fitEvents(
  Map<String, Object?> head,
  List<Map<String, Object?>> events, {
  int budget = traceBudget,
}) {
  // 先算沒有事件時的大小（丟掉的筆數照最多的位數算），再從最新的往回加，加到放不下為止。
  var size = _bytes({...head, 'dropped': events.length, 'events': const []});
  var start = events.length;
  while (start > 0) {
    final next = _bytes(events[start - 1]) + (start < events.length ? 1 : 0);
    if (size + next > budget) break;
    size += next;
    start -= 1;
  }
  return (events: events.sublist(start), dropped: start);
}

/// 輸入卡失去焦點時要不要送：頁面在前景，而且不是自己點走的——剛才沒碰頁面，或手指還按在輸入卡上（[holding]：長按輸入框的字時，
/// 按下約半秒就失去焦點）。時間都是毫秒。
bool unexpectedBlur({required int now, required int touchedAt, required bool visible, bool holding = false}) =>
    visible && (holding || now - touchedAt > touchedWithin);
