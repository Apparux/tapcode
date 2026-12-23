// 圖表的刻度：數值的整數上限（從 logic/usage.dart 抽出，用量統計照舊經那裡用）、
// 百分比刻度與時間刻度（小時、天、週），都是純函式。
import 'dart:math' as math;

/// 圖表刻度的上限：1、2、2.5、5 乘以 10 的次方中，第一個不小於 `value` 的值。
double niceCeiling(double value) {
  if (!(value > 0) || !value.isFinite) return 1;
  var power = math.pow(10, (math.log(value) / math.ln10).floor()).toDouble();
  // log10 的浮點誤差可能讓次方差一級，這裡校正。
  if (power > value) power /= 10;
  if (power * 10 <= value) power *= 10;
  for (final step in const [1, 2, 2.5, 5]) {
    if (step * power >= value) return step * power;
  }
  return 10 * power;
}

/// 百分比的刻度（0–1）：固定 0%、50%、100%，y 軸一律從 0 到 100%（4 節：不截斷）。
const percentTicks = [0.0, 0.5, 1.0];

// ---- 每桶的序列 ----

/// 分桶的寬度：照回應的 `window.bucket` 畫，不寫死。沒有這一欄（舊後端）時照跨度推：2 天以內每小時、超過 90 天每週、
/// 其餘每天（與後端相同）。
enum ChartBucket {
  hour(Duration(hours: 1)),
  day(Duration(days: 1)),
  week(Duration(days: 7));

  const ChartBucket(this.duration);

  final Duration duration;

  static ChartBucket parse(String? value, {required int span}) => switch (value) {
    'hour' => hour,
    'day' => day,
    'week' => week,
    _ =>
      span <= const Duration(days: 2).inMilliseconds
          ? hour
          : span > const Duration(days: 90).inMilliseconds
          ? week
          : day,
  };
}

/// 一桶在時間窗裡的範圍：`at` 是桶的起點，第一桶可能早於窗的起點（例如 7 天窗的第一桶從當地零點開始），截到窗內；整桶在
/// 窗外時是 null。
({int from, int to})? bucketInWindow(int at, ChartBucket bucket, {required int windowFrom, required int windowTo}) {
  final end = at + bucket.duration.inMilliseconds;
  final from = math.max(at, windowFrom);
  final to = math.min(end, windowTo);
  return to <= from ? null : (from: from, to: to);
}

/// 窗內的每一桶：照 `at` 排序、去掉整桶在窗外的，[ChartPoint.from] 已截到窗的起點。共用圖表（ui/charts/）照桶的序號畫，
/// 資料先經這裡截過再給圖表。
typedef ChartPoint<T> = ({int at, int from, int to, T value});

List<ChartPoint<T>> windowSeries<T>(
  Iterable<({int at, T value})> points,
  ChartBucket bucket, {
  required int windowFrom,
  required int windowTo,
}) {
  final list = [
    for (final point in points)
      if (bucketInWindow(point.at, bucket, windowFrom: windowFrom, windowTo: windowTo) case final span?)
        (at: point.at, from: span.from, to: span.to, value: point.value),
  ];
  list.sort((a, b) => a.at.compareTo(b.at));
  return list;
}

/// 整列每桶的標籤（刻度、提示、表格一律用這個）：[ats] 是照時間排好的桶起點（[windowSeries] 的 `at`），[now] 是
/// 現在（「今天」用）。小時桶一律取整點；每天第一個小時桶帶日期。回傳與 [ats] 一樣長。
List<String> bucketLabels(List<int> ats, ChartBucket bucket, {required int tz, required int now}) => [
  for (var i = 0; i < ats.length; i++)
    bucketLabel(ats[i], bucket, tz: tz, previous: i == 0 ? null : ats[i - 1], now: now),
];

/// 單一桶的寫法（[bucketLabels] 逐桶呼叫它；只有知道前一桶時才直接用，例如只寫選中那一桶的提示），
/// 照 [tz]（分鐘）的當地時間格式化：
/// - 每小時「HH:00」；每天第一個小時桶（[previous] 是前一桶的起點，沒有或在前一天時）寫「MM/DD HH:00」；
/// - 每天「MM/DD」，[now] 的同一天寫「今天」；
/// - 每週「MM/DD 起」。
/// [at] 是桶的起點（第一桶早於窗的起點時照桶的起點寫小時，截窗由 [windowSeries] 管）。
String bucketLabel(int at, ChartBucket bucket, {required int tz, int? previous, int? now}) {
  String two(int v) => v.toString().padLeft(2, '0');
  DateTime local(int ms) => DateTime.fromMillisecondsSinceEpoch(ms + tz * 60000, isUtc: true);
  bool sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;
  final date = local(at);
  final day = '${two(date.month)}/${two(date.day)}';
  // 小時桶一律寫整點（起點不在整點時也一樣）。
  return switch (bucket) {
    ChartBucket.hour =>
      previous == null || !sameDay(local(previous), date) ? '$day ${two(date.hour)}:00' : '${two(date.hour)}:00',
    ChartBucket.day => now != null && sameDay(local(now), date) ? '今天' : day,
    ChartBucket.week => '$day 起',
  };
}
