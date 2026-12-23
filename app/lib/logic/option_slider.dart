// 像素滑桿（OptionMenu 的 slider）的計算：哪幾項排在滑桿上、現在在第幾格、點在哪裡算第幾格。
// 對應 web/src/optionSlider.ts（逐行搬）。選單的一項（OptionItem）網頁端寫在 OptionMenu.tsx，這裡放在純邏輯這一層
// （滑桿的計算用得到，純邏輯不依賴介面），ui/option_menu.dart 轉出去給畫面用。
import 'dart:math' as math;

/// 選單的一項。對應 web/src/OptionMenu.tsx 的 OptionItem。
class OptionItem {
  const OptionItem({
    required this.value,
    required this.label,
    this.description,
    this.detail,
    this.danger,
    this.tag,
    this.disabled = false,
  });

  final String value;
  final String label;

  /// 名稱下面的一行說明。
  final String? description;

  /// 精簡的選單裡接在名稱後面的淡色小字（例如 CLI 自己對模型的說明），放不下的截掉，完整的在滑過的提示。
  final String? detail;

  /// 危險的選項：紅字，選了先在選單裡確認一次，這段是確認時的說明。
  final String? danger;

  /// 名稱後面的小標記（CLI 選單裡標了預設的寫「默认」，`.option-menu-tag`）。
  final String? tag;

  /// 不可用選項：淡化顯示且不可點擊（例如帳號不支援的審批模式）。
  final bool disabled;

  @override
  String toString() => 'OptionItem($value)';
}

/// 滑桿上的幾格（`reset` 那一項放在滑桿外面）與現在的值在第幾格（不在滑桿上是 -1）。
({List<OptionItem> levels, OptionItem? reset, int index}) sliderLevels(
  List<OptionItem> options,
  String? value, [
  String? reset,
]) {
  final levels = options.where((option) => option.value != reset).toList();
  return (
    levels: levels,
    reset: options.where((option) => option.value == reset).firstOrNull,
    index: levels.indexWhere((option) => option.value == value),
  );
}

/// 點在滑桿的哪裡（0 是最左、1 是最右，超出的算到兩端）對到第幾格：最近的那一格。
int sliderStep(double ratio, int count) {
  if (count <= 1) return 0;
  final clamped = math.min(1.0, math.max(0.0, ratio.isFinite ? ratio : 0.0));
  return (clamped * (count - 1)).round();
}

/// 挑了的那一級要不要換：跟現在用的不一樣才算。`inUse` 為假時（CLI 選單裡換了模型，游標停的那一級
/// 還沒在用），挑它也算換。
bool sliderChanged(String? pending, String? value, [bool inUse = true]) {
  if (!inUse) return (pending ?? value) != null;
  return pending != null && pending != value;
}

/// 點了滑桿外面（要離開）時怎麼辦。
enum SliderLeave { close, pick }

/// 點了滑桿外面（要離開）時怎麼辦：沒挑別的就關；不用確認的（新会话頁只是選開始時用哪一級）照挑的
/// 換；要確認的（會話裡的強度）只有按了確認鍵才換，點外面就是不換。
SliderLeave sliderLeave(bool changed, bool confirm) => changed && !confirm ? SliderLeave.pick : SliderLeave.close;
