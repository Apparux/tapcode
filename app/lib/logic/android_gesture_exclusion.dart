// Android 10+ 系統邊緣返回手勢排除區（View.setSystemGestureExclusionRects）純計算：
// - AOSP WindowManager 限制每側排除區總高度不超過 200dp（超出時系統只保留底端 200dp），且鍵盤（IME）覆蓋區永不排除。
// - 一律以 FlutterView 原始實體像素（physicalSize、devicePixelRatio、systemGestureInsets、viewPadding、viewInsets）計算，
//   不受 UiScale 字級縮放（FittedBox 改寫 MediaQuery.devicePixelRatio）影響，保證實體像素高度嚴格 <= floor(200 * dpr)。
// - 排除帶放在單手握持拇指最常觸達的中下段（約螢幕高度 60% 處），避開頂欄（狀態列 + 56dp）與底角語音助理／導覽條（底留白 + 48dp），
//   鍵盤彈出時自動上移至鍵盤上方 12dp 處。
import 'dart:math' as math;
import 'dart:ui' show Size;

/// 傳給 Android `android.graphics.Rect` 的視窗實體像素整數矩形。
class PhysicalIntRect {
  const PhysicalIntRect({required this.left, required this.top, required this.right, required this.bottom});

  final int left;
  final int top;
  final int right;
  final int bottom;

  int get width => right - left;
  int get height => bottom - top;

  Map<String, int> toJson() => {'left': left, 'top': top, 'right': right, 'bottom': bottom};

  @override
  bool operator ==(Object other) =>
      other is PhysicalIntRect &&
      other.left == left &&
      other.top == top &&
      other.right == right &&
      other.bottom == bottom;

  @override
  int get hashCode => Object.hash(left, top, right, bottom);

  @override
  String toString() => 'PhysicalIntRect($left, $top, $right, $bottom)';
}

/// 單次計算出的排除區方案：包含傳給原生層的實體像素矩形清單，以及供 Flutter 指標比對（`PointerEvent.position.dy`）的未縮放邏輯 dp 區間。
class AndroidSidebarExclusionPlan {
  const AndroidSidebarExclusionPlan({
    required this.rectsPx,
    required this.topDp,
    required this.bottomDp,
    required this.leftActive,
    required this.rightActive,
  });

  static const empty = AndroidSidebarExclusionPlan(
    rectsPx: [],
    topDp: 0,
    bottomDp: 0,
    leftActive: false,
    rightActive: false,
  );

  final List<PhysicalIntRect> rectsPx;
  final double topDp;
  final double bottomDp;
  final bool leftActive;
  final bool rightActive;

  bool get isEmpty => rectsPx.isEmpty;

  /// [globalY]（`PointerEvent.position.dy`，未經 `UiScale` 縮放的 `FlutterView` 邏輯 dp）是否落在左側已排除的貼邊手勢帶內。
  bool allowsLeftBezelAt(double globalY) => leftActive && globalY >= topDp && globalY <= bottomDp;

  /// [globalY] 是否落在右側已排除的貼邊手勢帶內。
  bool allowsRightBezelAt(double globalY) => rightActive && globalY >= topDp && globalY <= bottomDp;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! AndroidSidebarExclusionPlan) return false;
    if (other.leftActive != leftActive ||
        other.rightActive != rightActive ||
        other.topDp != topDp ||
        other.bottomDp != bottomDp ||
        other.rectsPx.length != rectsPx.length) {
      return false;
    }
    for (var i = 0; i < rectsPx.length; i++) {
      if (other.rectsPx[i] != rectsPx[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(Object.hashAll(rectsPx), topDp, bottomDp, leftActive, rightActive);
}

/// Android AOSP 單側手勢排除上限（200dp）。
const kAndroidMaxGestureExclusionDp = 200.0;

/// 部分廠商 ROM（HyperOS、ColorOS、One UI 調寬靈敏度）實際攔截寬度可達 28–32dp，水平排除寬度至少覆蓋 32dp。
const _kMinExclusionEdgeWidthDp = 32.0;

/// 頂欄與狀態列下方保留給系統返回與頂欄操作的高度（dp）。
const _kTopSafeMarginDp = 56.0;

/// 底部導覽條／底角斜滑助理保留高度（dp）。
const _kBottomSafeMarginDp = 48.0;

/// 軟體鍵盤上方保留間距（dp）。
const _kKeyboardClearanceDp = 12.0;

/// 單手握持拇指自然橫越螢幕邊緣的中心比例（距頂部 60%）。
const _kThumbCenterRatio = 0.60;

AndroidSidebarExclusionPlan computeAndroidSidebarExclusion({
  required Size physicalSize,
  required double devicePixelRatio,
  required double gestureLeftPx,
  required double gestureRightPx,
  required double paddingTopPx,
  required double paddingBottomPx,
  required double keyboardBottomPx,
  required bool excludeLeft,
  required bool excludeRight,
}) {
  if (devicePixelRatio <= 0) return AndroidSidebarExclusionPlan.empty;
  final widthPx = physicalSize.width.floor();
  final heightPx = physicalSize.height.floor();
  if (widthPx <= 0 || heightPx <= 0) return AndroidSidebarExclusionPlan.empty;

  // 三鍵導覽（systemGestureInsets 為 0）沒有左右邊緣返回手勢，無需向系統註冊排除矩形。
  final wantLeft = excludeLeft && gestureLeftPx > 0;
  final wantRight = excludeRight && gestureRightPx > 0;
  if (!wantLeft && !wantRight) return AndroidSidebarExclusionPlan.empty;

  final maxHeightPx = (kAndroidMaxGestureExclusionDp * devicePixelRatio).floor();
  if (maxHeightPx <= 0) return AndroidSidebarExclusionPlan.empty;

  var minTopPx = (paddingTopPx + _kTopSafeMarginDp * devicePixelRatio).round().clamp(0, heightPx);
  final bottomReservePx = math.max(
    paddingBottomPx + _kBottomSafeMarginDp * devicePixelRatio,
    keyboardBottomPx + _kKeyboardClearanceDp * devicePixelRatio,
  );
  var maxBottomPx = (heightPx - bottomReservePx.round()).clamp(0, heightPx);

  final minUsefulPx = math.min(maxHeightPx, (48.0 * devicePixelRatio).round());
  if (maxBottomPx - minTopPx < minUsefulPx) {
    // 橫屏或分屏高度較矮時放寬上下安全邊距，仍避開狀態列與鍵盤／底欄本身。
    minTopPx = paddingTopPx.round().clamp(0, heightPx);
    maxBottomPx = (heightPx - math.max(paddingBottomPx, keyboardBottomPx).round()).clamp(0, heightPx);
  }

  final availHeightPx = maxBottomPx - minTopPx;
  if (availHeightPx <= 0 || availHeightPx < math.min(maxHeightPx, (32.0 * devicePixelRatio).round())) {
    return AndroidSidebarExclusionPlan.empty;
  }

  final bandHeightPx = math.min(maxHeightPx, availHeightPx);
  final desiredCenterPx = (heightPx * _kThumbCenterRatio).round();
  final topPx = (desiredCenterPx - bandHeightPx ~/ 2).clamp(minTopPx, maxBottomPx - bandHeightPx);
  final bottomPx = topPx + bandHeightPx;

  final minEdgeWidthPx = (_kMinExclusionEdgeWidthDp * devicePixelRatio).ceil();
  final rects = <PhysicalIntRect>[];
  if (wantLeft) {
    final leftWidth = math.max(gestureLeftPx.ceil(), minEdgeWidthPx).clamp(1, widthPx);
    rects.add(PhysicalIntRect(left: 0, top: topPx, right: leftWidth, bottom: bottomPx));
  }
  if (wantRight) {
    final rightWidth = math.max(gestureRightPx.ceil(), minEdgeWidthPx).clamp(1, widthPx);
    rects.add(PhysicalIntRect(left: widthPx - rightWidth, top: topPx, right: widthPx, bottom: bottomPx));
  }
  if (rects.isEmpty) return AndroidSidebarExclusionPlan.empty;

  return AndroidSidebarExclusionPlan(
    rectsPx: List<PhysicalIntRect>.unmodifiable(rects),
    topDp: topPx / devicePixelRatio,
    bottomDp: bottomPx / devicePixelRatio,
    leftActive: wantLeft,
    rightActive: wantRight,
  );
}
