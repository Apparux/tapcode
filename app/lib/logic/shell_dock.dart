// 對話下面的終端面板（電腦上，設定 → 外观的「开的终端」選了「对话下面」）的高度與要不要放在下面。對應 web/src/shellDock.ts
// 與 storage.ts 的 SHELL_DOCK_HEIGHT；測試在 test/logic/shell_dock_test.dart（搬自 shellDock.test.ts）。

/// 高度的範圍與預設值（CSS 像素）。
const shellDockMin = 140.0;
const shellDockMax = 900.0;
const shellDockInitial = 280.0;

/// 面板至少留給上面（對話與輸入卡）的高度。
const shellDockKeep = 260.0;

/// 面板有多高：照存下來的高度（沒存過是預設），不超出範圍；會話區不夠高時先讓給上面的對話與輸入卡（至少留 [keep]），
/// 但面板自己最矮也有 [shellDockMin]。[space] 是整個會話區的高度（還沒量到時是 0，照存的）。
double shellDockHeight(double? saved, double space, {double keep = shellDockKeep}) {
  final wanted = (saved ?? shellDockInitial).clamp(shellDockMin, shellDockMax);
  if (space == 0) return wanted.roundToDouble();
  return (wanted < space - keep ? wanted : space - keep).clamp(shellDockMin, double.infinity).roundToDouble();
}

/// 拖動上緣時最高能到多高（同樣讓上面至少留 [keep]）。
double shellDockTop(double space, {double keep = shellDockKeep}) {
  if (space == 0) return shellDockMax;
  final room = space - keep;
  return (room < shellDockMax ? room : shellDockMax).clamp(shellDockMin, double.infinity);
}

/// 會話底下開的終端放在對話下面嗎：只有電腦版（手機的右側欄是一頁，照舊在「终端」分頁）、選了對話下面。
bool shellDocked(String dock, {required bool mobile}) => !mobile && dock == 'bottom';
