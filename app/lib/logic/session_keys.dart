// 電腦上的快捷鍵（對應 web/src/useSessionKeys.ts 與 App.tsx 的 keydown）：Mac 用 ⌘，其他系統用 Ctrl。
// - Alt＋↑／↓：會話欄裡看得到的上一個、下一個會話；Alt＋Shift＋↑／↓：上一個、下一個在等你或有新回复的會話（繞一圈）；
//   ⌘／Ctrl＋1–9：第幾個置頂的會話（沒有那一個時不攔）。輸入卡有焦點時照樣作用；終端有焦點、輸入法組字中、有面板打開、
//   單行輸入框裡都不攔。
// - ⌘K：打開、收起「搜索会话与操作」；⌘⇧F：搜索所有对话；⌘B：收起、展開側欄（desktop_shell.dart）。
// 這裡是不用畫面的部分：快捷鍵的寫法、按下的是哪一個快捷鍵；測試在 test/logic/session_keys_test.dart。

/// 快捷鍵的寫法：Mac 用符號（⌥⇧↓），其他系統寫成 Alt+Shift+↓（`mod` 是 ⌘ 或 Ctrl）。
String keyHint(List<String> keys, {required bool mac}) {
  const symbols = {'mod': '⌘', 'alt': '⌥', 'shift': '⇧'};
  const names = {'mod': 'Ctrl', 'alt': 'Alt', 'shift': 'Shift'};
  final parts = [for (final key in keys) (mac ? symbols : names)[key] ?? key];
  return mac ? parts.join() : parts.join('+');
}

/// 按下的鍵（照網頁端 KeyboardEvent 的欄位）：哪一個鍵（`ArrowUp`、`k`、`1`…，字母一律小寫）與修飾鍵。
typedef KeyPress = ({String key, bool meta, bool ctrl, bool alt, bool shift});

/// 會話的快捷鍵（useSessionKeys）：要做的事。
sealed class SessionKey {
  const SessionKey();
}

/// Alt＋↑／↓（`calling`：加 Shift，在等你或有新回复的）。
class StepKey extends SessionKey {
  const StepKey(this.delta, {required this.calling});

  final int delta;
  final bool calling;
}

/// ⌘／Ctrl＋數字：第幾個置頂的會話（從 0 起）。
class PinnedKey extends SessionKey {
  const PinnedKey(this.slot);

  final int slot;
}

/// Alt＋[／]：切換上一個／下一個已開啟頁籤（delta 為 -1 或 +1）。
class TabStepKey extends SessionKey {
  const TabStepKey(this.delta);

  final int delta;
}

/// Alt＋W：關閉目前頁籤（CLI 繼續運行）。
class CloseTabKey extends SessionKey {
  const CloseTabKey();
}

/// Alt＋Shift＋T：還原最近關閉的頁籤。
class ReopenTabKey extends SessionKey {
  const ReopenTabKey();
}

/// Alt＋N：新建會話。
class NewSessionKey extends SessionKey {
  const NewSessionKey();
}

/// 會話的快捷鍵：Alt＋↑／↓／[／]／W／N 與 Alt＋Shift＋T 不能同時按 ⌘、Ctrl；
/// 數字要按 ⌘（Mac）或 Ctrl（其他系統），不能同時按另一個、Alt 或 Shift。
SessionKey? sessionKey(KeyPress press, {required bool mac}) {
  if (press.alt && !press.meta && !press.ctrl) {
    final arrow = switch (press.key) {
      'ArrowUp' => -1,
      'ArrowDown' => 1,
      _ => 0,
    };
    if (arrow != 0) return StepKey(arrow, calling: press.shift);
    if (press.shift) {
      if (press.key == 't') return const ReopenTabKey();
      return null;
    }
    return switch (press.key) {
      '[' => const TabStepKey(-1),
      ']' => const TabStepKey(1),
      'w' => const CloseTabKey(),
      'n' => const NewSessionKey(),
      _ => null,
    };
  }
  final modifier = mac ? press.meta && !press.ctrl : press.ctrl && !press.meta;
  if (!modifier || press.alt || press.shift) return null;
  final digit = int.tryParse(press.key);
  if (digit == null || digit < 1 || digit > 9 || press.key.length != 1) return null;
  return PinnedKey(digit - 1);
}

/// App 那一層的快捷鍵（App.tsx 的 keydown）。
enum AppKey { palette, searchAll, sidebar, tabOverview }

/// ⌘（Mac）或 Ctrl（其他系統），不能按 Alt：⌘⇧F 搜索所有对话、⌘K 搜尋面板、⌘B 側欄、⌘E 標籤頁總覽（只在電腦版）。
/// 其他系統的終端有焦點時 Ctrl 組合鍵屬於 CLI（例如 Ctrl+K 刪到行尾、Ctrl+E 移到行尾），不攔（[terminal]）。
AppKey? appKey(KeyPress press, {required bool mac, bool terminal = false, bool desktop = true}) {
  final modifier = mac ? press.meta : press.ctrl;
  if (!modifier || press.alt) return null;
  if (!mac && terminal) return null;
  if (press.key == 'f' && press.shift) return AppKey.searchAll;
  if (press.shift) return null;
  if (press.key == 'k') return AppKey.palette;
  if (press.key == 'b' && desktop) return AppKey.sidebar;
  if (press.key == 'e' && desktop) return AppKey.tabOverview;
  return null;
}
