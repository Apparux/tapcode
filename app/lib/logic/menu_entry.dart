// 右鍵（觸控上是長按）、「⋯」打開的選單裡的一項與一層。對應 web/src/ContextMenu.tsx 的 MenuEntry、MenuLevel 與
// web/src/menuRisk.ts（逐行搬）：選單裡的危險操作（結束與刪除會話、移除項目…）不跟一般操作排在一起，避免誤觸：
// - 只有一項：排在最後一列（前面一條分隔線、不標紅），點了先看說明再確認。
// - 有好幾項：收進最後一列（[dangerGroup]），下一層列出這些操作（紅字），點一項再確認。
// 確認鍵出現後 0.6 秒內按不下去。畫法在 lib/ui/context_menu.dart（它把這幾個類別轉出去用）。測試在
// test/logic/menu_entry_test.dart（搬自 web/src/menuRisk.test.ts）。
import 'dart:async';

import '../ui/icons.dart' show TapIcon;

/// 危險操作的確認：一句說明與確認鍵上的字（「结束进程」）。
class MenuDanger {
  const MenuDanger({required this.confirm, required this.action});

  final String confirm;
  final String action;
}

/// 選單的一層（下一層）：上面一列返回與標題，標題下面一句說明，再來是這一層的項目。
class MenuLevel {
  const MenuLevel({required this.title, this.lead, this.items = const [], this.risky = false});

  final String title;

  /// 標題下面的一句說明。
  final String? lead;
  final List<MenuEntry> items;

  /// 收起來的危險操作（[dangerGroup]）：項目是紅字。
  final bool risky;
}

/// 選單的一項。
class MenuEntry {
  const MenuEntry({
    required this.id,
    required this.label,
    this.icon,
    this.run,
    this.separated = false,
    this.danger,
    this.submenu,
    this.disabled = false,
    this.hint,
    this.note,
  });

  final String id;
  final String label;

  /// 選單項目的輔助說明（顯示在標題下方，用於禁用原因或操作補充；與右側等寬 [hint] 區分）。
  final String? note;

  /// 名稱右邊的淡色小字（等寬字，網頁端的 `hint`）：例如「另开会话」「/rewind」「+2 −1」。
  final String? hint;

  /// 沒有圖示時留一格一樣寬的空白（名稱對齊）。
  final TapIcon? icon;

  /// 在這一項之前畫分隔線。
  final bool separated;

  /// 危險操作：點了先在選單裡確認一次（確認鍵 0.6 秒後才按得下去）。跟一般操作列在一起時排到最後、不標紅；收進
  /// [dangerGroup] 那一層時是紅字。
  final MenuDanger? danger;

  /// 下一層：點了在同一個選單裡換成下一層。
  final MenuLevel? submenu;
  final bool disabled;

  /// 選了之後做的事。做完就收起選單；丟出錯誤時把原因寫在選單裡，不收起。
  final FutureOr<void> Function()? run;

  MenuEntry copyWith({bool? separated}) => MenuEntry(
    id: id,
    label: label,
    icon: icon,
    run: run,
    separated: separated ?? this.separated,
    danger: danger,
    submenu: submenu,
    disabled: disabled,
    hint: hint,
    note: note,
  );
}

/// 危險操作，或收起危險操作的那一列。
bool _risky(MenuEntry entry) => entry.danger != null || (entry.submenu?.risky ?? false);

/// 危險的項目排到最後、前面一條分隔線，其他的照原本的順序；都是（或都不是）危險操作的清單照原本的樣子。
List<MenuEntry> riskyLast(List<MenuEntry> entries) {
  final safe = entries.where((entry) => !_risky(entry)).toList();
  final risky = entries.where(_risky).toList();
  if (safe.isEmpty || risky.isEmpty) return entries;
  return [...safe, risky.first.copyWith(separated: true), ...risky.skip(1)];
}

/// 收起危險操作的最後一列（「结束或删除…」）：點了是下一層，上面一句說明，下面是這些操作（紅字），點一項再確認。
MenuEntry dangerGroup(String label, List<MenuEntry> items, {String? lead, TapIcon? icon}) => MenuEntry(
  id: 'danger',
  label: label,
  icon: icon,
  separated: true,
  submenu: MenuLevel(title: label.replaceFirst(RegExp(r'…$'), ''), lead: lead, items: items, risky: true),
);
