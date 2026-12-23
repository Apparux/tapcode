// 往右滑返回、收起（推入的一頁、右側欄那一頁，ui/swipe_lock.dart 的 PanelSwipeBack）讓給手指下的內容：網頁端 panelDrag.ts
// 的 scrollsBack、ownsSwipe（手指下的內容還能往左捲、自己處理手勢的區塊，從那裡開始的一劃不拖面板）。
//
// - 包在那塊內容外面（[SwipeYield]）。按下時手指的事件先到裡面（命中的路徑由深到淺），這裡先記下「這一劃讓給內容」，外層
//   收起的手勢照 [SwipeYield.claimed] 跳過它：框裡的網頁捲到右邊、圖表拖著看數字。
// - 手指下有往左捲過的橫向捲動區（捲過的程式碼、表格、圖片列）不用包：[ScrollBack] 照它們往上送的捲動通知記下捲到哪裡，
//   按下時照命中的路徑找出手指下的那一個（捲動區接手勢的那一層整塊都接得到，按在空白處也算）。
// - [SwipeYield.native]、[SwipeYield.nativeAt]：裡面是平台的畫面（網頁框），一按下就接手、外層管不到；外層的滑動照舊跟著手指
//   （ui/swipe_lock.dart 的 SwipeLock.claim）。
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

class SwipeYield extends StatelessWidget {
  const SwipeYield({super.key, required this.yields, this.native = false, required this.child});

  /// 手指按下時問：這一劃要不要讓給裡面的內容（例如框裡的網頁捲到右邊、還能往左捲）。
  final bool Function() yields;

  /// 裡面是平台的畫面：按下就接手（不經過手勢競技場的判斷），沒讓給它的那一劃外層照舊滑。
  final bool native;
  final Widget child;

  static final _claimed = <int>{};
  static final _native = <int>{};

  /// [pointer] 這一劃讓給了裡面的內容。
  static bool claimed(int pointer) => _claimed.contains(pointer);

  /// [pointer] 按在平台的畫面上。
  static bool nativeAt(int pointer) => _native.contains(pointer);

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (event) {
      if (yields()) _claimed.add(event.pointer);
      if (native) _native.add(event.pointer);
    },
    onPointerUp: (event) => _forget(event.pointer),
    onPointerCancel: (event) => _forget(event.pointer),
    child: child,
  );

  static void _forget(int pointer) {
    _claimed.remove(pointer);
    _native.remove(pointer);
  }
}

/// 一頁裡的橫向捲動區捲到哪裡：[note] 接住它們往上送的捲動通知（第一次排版的 ScrollMetricsNotification、捲動時的
/// ScrollNotification），記在送出通知的那一層（Scrollable 接手勢的那一層）上；[under] 在按下時照命中的路徑找手指下還能
/// 往左捲（內容能往右移）的那一個：網頁端 panelDrag.ts 的 scrollsBack（`scrollLeft > 0`）。
class ScrollBack {
  final _metrics = Expando<ScrollMetrics>();

  /// 給 NotificationListener 用：記下橫向捲動區的位置，通知照常往上送。
  bool note(Notification notification) {
    final (context, metrics) = switch (notification) {
      ScrollNotification(:final context, :final metrics) => (context, metrics),
      ScrollMetricsNotification(:final context, :final metrics) => (context, metrics),
      _ => (null, null),
    };
    if (context == null || metrics == null || metrics.axis != Axis.horizontal || !context.mounted) return false;
    final box = context.findRenderObject();
    if (box != null) _metrics[box] = metrics;
    return false;
  }

  /// 按在 [position]（畫面座標）時手指下有還能往左捲的橫向捲動區。由深到淺看到 [stop]（滑動的那一層）為止。
  bool under(Offset position, int viewId, RenderObject? stop) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, position, viewId);
    for (final entry in result.path) {
      final target = entry.target;
      if (identical(target, stop)) break;
      if (target is! RenderObject) continue;
      final metrics = _metrics[target];
      if (metrics == null || !metrics.hasPixels || !metrics.hasContentDimensions) continue;
      final back = metrics.axisDirection == AxisDirection.left
          ? metrics.pixels < metrics.maxScrollExtent - 0.5
          : metrics.pixels > metrics.minScrollExtent + 0.5;
      if (back) return true;
    }
    return false;
  }
}

/// 按在 [position]（畫面座標）時手指下是否為文字輸入區（[RenderEditable]）：
/// 輸入框內的橫向拖曳留給游標移動、選字與單行橫捲，不觸發正文橫滑拉出側欄。
bool hitsTextInput(Offset position, int viewId, RenderObject? stop) {
  final result = HitTestResult();
  WidgetsBinding.instance.hitTestInView(result, position, viewId);
  for (final entry in result.path) {
    final target = entry.target;
    if (identical(target, stop)) break;
    if (target is RenderEditable) return true;
  }
  return false;
}
