// Codex 會話裡的設定：權限、模型、推理強度在背景替你走一次它自己的 /permissions、/model 選單（它沒有直接帶值的
// 命令）；速度用 /fast 切換、照提示列確認。對應 web/src/cli/codex/index.ts 的 `session` 與 `setFast`。
import '../logic/cli_menu.dart';
import '../logic/option_slider.dart' show OptionItem;
import '../logic/transcript.dart' show CliStatus;
import '../state/cli_menu_controller.dart' show poll;
import 'codex.dart';
import 'codex_options.dart';
import 'codex_screen.dart';
import 'session.dart';

final _selectModel = RegExp('^select model', caseSensitive: false);
final _allModels = RegExp(r'^all models$', caseSensitive: false);
final _reasoning = RegExp('^(select reasoning level|advanced reasoning)', caseSensitive: false);
final _moreReasoning = RegExp('^more reasoning', caseSensitive: false);
final _skipped = RegExp(r'^(all models|more reasoning…|yes, continue anyway)$', caseSensitive: false);

/// 速度：照提示列看現在是不是快速，不一樣才送 /fast，再看提示列確認換了。
Future<void> _setFast(SessionDriver driver, bool on) async {
  final now = codexFooterFast(driver.screen());
  if (now == null) {
    driver.notice('现在读不到 Codex 的提示列，请到终端里输入 /fast 切换');
    return;
  }
  if (now != on) {
    if (!await driver.send('/fast')) return;
    final changed = await poll(() => codexFooterFast(driver.screen()) == on ? true : null, const Duration(seconds: 3));
    if (changed == null) {
      driver.notice('Codex 未切换速度，请到终端里查看');
      return;
    }
  }
  driver.remember(OptionOverride(fast: on));
  driver.flash(on ? '已开启快速模式' : '已关闭快速模式');
}

class CodexSession extends CliSession {
  const CodexSession();

  /// 它 /permissions 的四項精簡成一項一行（說明在提示），跟模型選單一樣。
  @override
  ({List<OptionItem> options, bool compact}) modes(List<String> args, String? current) =>
      (options: codexPermissions, compact: true);

  /// Full access 已在選單裡確認過，Codex 再問時替你選「Yes, continue anyway」。
  @override
  Future<void> setMode(SessionDriver driver, String mode) async {
    final label = codexPermissions.where((item) => item.value == mode).firstOrNull?.label;
    if (label != null) driver.drive('/permissions', (menu) => codexPermissionPick(menu, label), false);
  }

  ({String? id, String? name}) _modelNow(SessionNow now) =>
      codexModelNow(override: now.override.model, status: now.status?.model, name: now.name);

  @override
  ModelMenu models(SessionDriver driver, SessionNow now) {
    final models = now.list?.models ?? const [];
    FastToggle fastToggle([String? description]) => FastToggle(
      checked: now.fast,
      title: '${speedNote(description) ?? '速度更快，用量更多'}。切换后同时设为以后新会话的默认值。',
      change: (on) => _setFast(driver, on),
    );
    // 讀不到模型清單（還在載入或失敗）：仍打開選單以保留快速模式開關，並提供開啟 Codex 原生 /model 選單的入口。
    if (models.isEmpty) {
      return ModelMenu(
        title: '模型：${now.model}',
        options: const [],
        fast: fastToggle(),
        sessionOnly: true,
        other: '/model',
        note: now.listFailed ? '未能读取模型列表，可在下方开关快速模式，或点击「其他模型…」打开 Codex 原生菜单。' : '正在读取模型列表…',
        select: (_) {},
      );
    }
    final current = findCodexModel(now.list, _modelNow(now));
    final speeds = current?.speeds ?? const [];
    final anyHasSpeeds = models.any((item) => (item.speeds?.length ?? 0) > 0);
    // 僅在整份目錄明確提供 service_tiers 元資料、當前模型匹配且其 speeds 為空、且目前未開啟快速模式時才隱藏開關；
    // 自訂代理目錄省略 service_tiers、未匹配的自訂模型或已處於快速模式時一律提供開關（以便切換或關閉）。
    final showFast = speeds.isNotEmpty || now.fast || current == null || !anyHasSpeeds;
    return ModelMenu(
      title: '模型：${now.model}',
      options: [
        for (final item in models)
          OptionItem(value: item.id, label: item.name, description: item.description, detail: item.description),
      ],
      value: current?.id,
      fast: showFast ? fastToggle(speeds.firstOrNull?.description) : null,
      sessionOnly: true,
      // 最後一列打開 Codex 自己的 /model 選單（它的清單裡沒列出的、更多推理強度）。
      other: '/model',
      select: (id) {
        final picked = models.where((item) => item.id == id).firstOrNull;
        if (picked == null || picked.id == current?.id) return;
        // 推理強度照舊；新模型不支援現在這一級時用它的預設。
        final keep = codexKeptEffort(picked, now.effort);
        driver.drive('/model', (menu) => codexModelPick(menu, picked.name, keep), driver.sessionOnly);
      },
    );
  }

  /// 自訂供應者的模型、config.toml 沒設強度時，Codex 的紀錄裡沒有推理強度：仍可從 /model 換。
  @override
  bool get effortWhenUnknown => true;

  /// 沒有「默认」：/model 的推理強度選單裡沒有這一項。
  @override
  EffortMenu efforts(SessionDriver driver, SessionNow now) => EffortMenu(
    options: codexSessionEfforts(now.list, _modelNow(now), now.effort),
    sessionOnly: true,
    select: (effort) => driver.drive('/model', (menu) => codexEffortPick(menu, effort), driver.sessionOnly),
  );

  @override
  ({OptionOverride? override, bool clearModeText, List<String> picked})? menuDone(String command, List<MenuStep> path) {
    OptionOverride? override;
    var clearModeText = false;
    if (command == '/model') {
      final model = path
          .where((step) => _selectModel.hasMatch(step.title) && !_allModels.hasMatch(step.label))
          .firstOrNull
          ?.label;
      // 推理強度可能在「Select Reasoning Level」或它下一層的「Advanced Reasoning」選定。
      final effort = path
          .where((step) => _reasoning.hasMatch(step.title))
          .map((step) => step.label)
          .where((label) => !_moreReasoning.hasMatch(label))
          .lastOrNull;
      override = OptionOverride(model: model, effort: effort == null ? null : (codexEffortOf(effort) ?? effort));
    }
    if (command == '/permissions' && path.isNotEmpty) {
      // 認得的名稱記成權限模式（選項列照它寫名稱、打勾）；認不得的照選單上的名稱顯示。
      final mode = codexPermissionOf(path.first.label);
      override = mode != null
          ? OptionOverride(mode: mode)
          : OptionOverride(modeText: menuLabel(path.first.label, codexMenuText));
      clearModeText = mode != null;
    }
    final picked = [
      for (final step in path)
        if (!_skipped.hasMatch(step.label))
          // 權限照選項列的寫法（Full Access → Full access）。
          switch (command == '/permissions' ? codexPermissionOf(step.label) : null) {
            final String mode => codex.modeLabel(mode),
            null => menuLabel(step.label, codexMenuText),
          },
    ];
    return (override: override, clearModeText: clearModeText, picked: picked);
  }

  @override
  MenuText? get menuText => codexMenuText;

  /// 恢復時帶回去的設定：沒有審批模式（權限照啟動參數）；剛在選項列改的優先，其次是紀錄。
  @override
  LastSettings lastSettings({required OptionOverride override, Map<String, dynamic>? line, CliStatus? status}) =>
      LastSettings(model: override.model ?? status?.model, effort: override.effort ?? status?.effort);
}
