// Claude Code 會話裡的設定：審批模式按 Shift+Tab 換（提示列寫著現在的），模型、強度、速度用它自己的
// /model <名稱>、/effort <等級>、/fast on|off。對應 web/src/cli/claude/index.ts 的 `session`。
import '../logic/cli_menu.dart' show MenuText;
import '../logic/option_slider.dart' show OptionItem;
import '../logic/transcript.dart' show CliStatus;
import '../state/cli_menu_controller.dart' show poll;
import 'claude.dart';
import 'claude_options.dart';
import 'claude_screen.dart';
import 'session.dart';

class ClaudeSession extends CliSession {
  const ClaudeSession();

  @override
  ({List<OptionItem> options, bool compact}) modes(List<String> args, String? current) =>
      (options: claudeSessionModes(args, current), compact: false);

  /// 審批模式：按 Shift+Tab 直到提示列顯示目標模式；繞完一圈還沒有就停。
  @override
  Future<void> setMode(SessionDriver driver, String target) async {
    String? read() => footerMode(driver.screen());
    var current = read();
    if (current == null) {
      // 讀不到提示列（CLI 正開著別的畫面，例如權限確認，這時 Shift+Tab 可能代表同意）：不按。
      driver.notice('现在读不到 Claude Code 的提示列，请到终端里按 Shift+Tab 切换');
      return;
    }
    final start = current;
    for (var step = 0; step < 6 && current != target; step++) {
      await driver.keys('\x1b[Z');
      final before = current;
      final next = await poll(() {
        final mode = read();
        return mode != null && mode != before ? mode : null;
      }, const Duration(milliseconds: 1500));
      if (next == null) break;
      current = next;
      if (current == start) break;
    }
    driver.settle();
    driver.remember(OptionOverride(mode: current));
    if (current != target) {
      driver.notice('这个会话现在不能切到「${claude.modeLabel(target)}」，停在「${claude.modeLabel(current!)}」');
    }
  }

  /// 精簡的清單（參考 Claude Code、Cursor 的模型選單）：模型一行一個，名稱後面是 Claude Code 自己的說明（寫著
  /// 別名現在對應的模型），速度是一個開關，CLI 自己的模型選單在最後一列。
  @override
  ModelMenu models(SessionDriver driver, SessionNow now) {
    final options = claudeModels(now.list);
    return ModelMenu(
      title: '模型：${now.model}${now.fast ? ' · 快速模式' : ''}',
      options: options,
      value: claudeModelAlias(now.model, options, now.override.model),
      fast: FastToggle(
        checked: now.fast,
        title: '最多快 2.5 倍，单价更高；仅 Opus，其他模型会先切换到 Opus。订阅方案从 usage credits 扣费，不占套餐额度。',
        change: (on) => driver.run('/fast ${on ? 'on' : 'off'}'),
      ),
      other: '/model',
      select: (value) => driver.run('/model $value'),
    );
  }

  @override
  EffortMenu efforts(SessionDriver driver, SessionNow now) => EffortMenu(
    options: claudeSessionEfforts(now.effort),
    reset: 'auto',
    select: (value) => driver.run('/effort $value'),
  );

  @override
  MenuText? get menuText => claudeMenuText;

  /// 恢復時帶回去的設定：剛在選項列改的最新，其次是 statusLine，再來是紀錄。
  @override
  LastSettings lastSettings({required OptionOverride override, Map<String, dynamic>? line, CliStatus? status}) =>
      LastSettings(
        model: override.model ?? (line?['model'] as Map?)?['id'] as String? ?? status?.model,
        mode: override.mode ?? status?.permissionMode,
        effort: override.effort ?? (line?['effort'] as Map?)?['level'] as String? ?? status?.effort,
      );
}
