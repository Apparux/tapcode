// 團隊成員固定顏色（純邏輯）：
// - 8 色固定順序（已通過色盲與深淺色對比檢查），不隨主題更換；
// - 統籌（role=leader）與臨時統籌固定使用目前主題的品牌色，不佔用 8 色編號；
// - 舊版執行內核未回傳 colorIndex 時，依成員清單中非統籌成員的順序取號。
import 'dart:ui' show Color;

/// 固定成員色盤的色數。
const int memberColorCount = 8;

/// 淺色模式下的 8 種成員色（順序固定不可更動）。
const List<Color> memberPaletteLight = [
  Color(0xFF257DE0),
  Color(0xFFEE7FAC),
  Color(0xFFB671F9),
  Color(0xFF00A585),
  Color(0xFFE0641F),
  Color(0xFFA6409A),
  Color(0xFF4D8A00),
  Color(0xFF0089AD),
];

/// 深色模式下的 8 種成員色（順序固定不可更動）。
const List<Color> memberPaletteDark = [
  Color(0xFF338CED),
  Color(0xFFE8619B),
  Color(0xFF7A45D0),
  Color(0xFF00A888),
  Color(0xFFE76624),
  Color(0xFFB659AB),
  Color(0xFF6AA322),
  Color(0xFF0F9DC4),
];

/// 將任意整數正規化至 `0..7` 範圍內。
int normalizeMemberColorIndex(int index) {
  final mod = index % memberColorCount;
  return mod < 0 ? mod + memberColorCount : mod;
}

/// 依 [colorIndex] 與深淺模式取得固定成員色。
Color memberColorAt(int colorIndex, {required bool dark}) {
  final palette = dark ? memberPaletteDark : memberPaletteLight;
  return palette[normalizeMemberColorIndex(colorIndex)];
}

/// 決定成員應使用的顏色編號：統籌不佔號（傳回 null），有 [colorIndex] 優先使用，否則退回 [fallbackOrder]。
int? resolveMemberColorIndex({int? colorIndex, bool isLeader = false, int? fallbackOrder}) {
  if (isLeader) return null;
  if (colorIndex != null) return normalizeMemberColorIndex(colorIndex);
  if (fallbackOrder != null) return normalizeMemberColorIndex(fallbackOrder);
  return null;
}

/// 取得成員對應顏色：統籌固定用 [brandColor]，其餘依 [colorIndex] 或 [fallbackOrder] 查固定 8 色表。
Color memberColor({
  int? colorIndex,
  bool isLeader = false,
  int? fallbackOrder,
  required bool dark,
  required Color brandColor,
}) {
  if (isLeader) return brandColor;
  final resolved = resolveMemberColorIndex(colorIndex: colorIndex, fallbackOrder: fallbackOrder) ?? 0;
  return memberColorAt(resolved, dark: dark);
}

/// 為成員清單計算每名非統籌成員的色號對照表（key 為成員識別碼）：
/// - 統籌不列入（呼叫端一律使用主題品牌色）；
/// - 已帶 `colorIndex` 者沿用後端色號；
/// - 舊版執行內核未提供 `colorIndex` 時，依清單中非統籌成員出現順序（0, 1, 2…）取模分配。
Map<String, int> memberColorIndicesOf<T>(
  Iterable<T> members, {
  required String Function(T member) idOf,
  required bool Function(T member) isLeaderOf,
  int? Function(T member)? colorIndexOf,
}) {
  final result = <String, int>{};
  var order = 0;
  for (final member in members) {
    if (isLeaderOf(member)) continue;
    final id = idOf(member);
    final raw = colorIndexOf?.call(member);
    result[id] = normalizeMemberColorIndex(raw ?? order);
    order++;
  }
  return result;
}

/// 成員頭像圓角方塊底色：成員色 16%（深色 24%）混合表面色。
Color memberAvatarBackground(Color color, {required Color surface, required bool dark}) =>
    Color.lerp(surface, color, dark ? 0.24 : 0.16)!;

/// 時間線時段條底色：成員色 22%（深色 32%）混合表面色。
Color memberSegmentBackground(Color color, {required Color surface, required bool dark}) =>
    Color.lerp(surface, color, dark ? 0.32 : 0.22)!;
