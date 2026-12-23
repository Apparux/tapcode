// 新建團隊與添加成員共用的 CLI 啟動選項列（配置、審批模式、模型與快速模式、思考強度）。
// 直接共用新會話首頁的同一套選項邏輯與元件（StartMenus、OptionMenu、OptionPair、cli/options.dart），
// 手機 390 寬時以 Wrap 自動折行，不擠壓成員名稱欄位。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/models.dart' show AgentModels, Json;
import '../../cli/index.dart' show StartOptions, StartPatch, cliOf;
import '../../logic/context_detail.dart' show contextWindowPresets, formatContextWindow;
import '../../logic/new_draft.dart' show StartMenus;
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/option_menu.dart';
import '../../ui/ui_scale.dart';

/// 讀過的模型清單快取（`那台|CLI`，與新會話頁同樣 60 秒內不重讀）。
final _models = <String, ({AgentModels list, int at})>{};
final _loading = <String>{};

/// 清掉團隊啟動選項快取的模型清單（測試用）。
void clearTeamModelCaches() {
  _models.clear();
  _loading.clear();
}

String _modelKey(ServerSpace space, String agent) => '${space.api.address}${space.api.base}|models:$agent';

/// 讀取指定伺服器與 CLI 已快取的模型清單；尚未讀到時為 null。
AgentModels? teamModelsOf(ServerSpace? space, String agent) =>
    space == null ? null : _models[_modelKey(space, agent)]?.list;

/// 載入指定 CLI 的模型清單（60 秒內不重讀；讀不到時退回空清單，Codex 仍可選默认模型、Claude Code 用內建別名）。
void ensureTeamModels(ServerSpace? space, String agent, VoidCallback onLoaded) {
  if (space == null || cliOf(agent)?.options == null) return;
  final key = _modelKey(space, agent);
  final now = DateTime.now().millisecondsSinceEpoch;
  final cached = _models[key];
  if ((cached != null && now - cached.at < 60000) || _loading.contains(key)) return;
  _loading.add(key);
  unawaited(
    space.api
        .get<Map<String, dynamic>>('/agents/${Uri.encodeComponent(agent)}/models')
        .then(AgentModels.fromJson)
        .catchError((Object _) => const AgentModels())
        .then((list) {
          _models[key] = (list: list, at: DateTime.now().millisecondsSinceEpoch);
          _loading.remove(key);
          onLoaded();
        }),
  );
}

Json? _agentInfo(ServerSpace? space, String? agent) =>
    agent == null ? null : space?.agents.where((item) => item['id'] == agent).firstOrNull;

/// 為指定伺服器建立與新會話頁一致的 [StartMenus]。
StartMenus teamStartMenus(ServerSpace? space) =>
    StartMenus(book: (id) => _agentInfo(space, id), listOf: (id) => teamModelsOf(space, id));

/// 單一團隊成員的啟動選項列：配置（有多組配置時）、審批模式、模型（含快速模式開關）與思考強度。
/// 不支援選項的 CLI（終端或外部加進來的 CLI）不顯示。
class TeamMemberOptionBar extends StatelessWidget {
  const TeamMemberOptionBar({
    super.key,
    required this.agent,
    required this.start,
    required this.menus,
    required this.onChangeStart,
    this.profile,
    this.onChangeProfile,
    this.disabled = false,
  });

  final String agent;
  final StartOptions start;
  final String? profile;
  final StartMenus menus;
  final ValueChanged<StartPatch> onChangeStart;
  final ValueChanged<String?>? onChangeProfile;
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    if (cliOf(agent)?.options == null) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    final profiles = menus.profileMenu(agent, profile);
    final profileChip = profiles == null
        ? null
        : OptionMenu(
            label: '配置',
            icon: TapIcon.layers,
            text: profiles.current?.name ?? '默认',
            look: ChipLook.inline,
            value: profiles.current?.id,
            options: profiles.options,
            disabled: disabled,
            onSelect: (id) => onChangeProfile?.call(id),
          );

    // 審批模式在表單裡保留文字（不隨手機縮成純盾牌），窄寬度時靠 Wrap 折行即可看清目前選的模式。
    final modeChip = OptionMenu(
      label: '审批模式',
      icon: TapIcon.shieldCheck,
      text: menus.modeText(agent, start.mode, short: true, id: profile),
      look: ChipLook.inline,
      value: start.mode,
      options: menus.modeOptions(agent, profile),
      disabled: disabled,
      onSelect: (mode) => onChangeStart(StartPatch(mode: mode)),
    );

    final toggle = menus.speedToggle(agent, start);
    final accent = cliOf(agent)?.pixelAccent;
    final modelPair = OptionPair(
      model: OptionMenu(
        label: '模型',
        text: menus.modelText(agent, start.model, profile),
        after: menus.fastShown(agent, start) ? const FastModeIndicator() : null,
        look: ChipLook.model,
        compact: true,
        value: start.model,
        options: menus.modelOptions(agent, profile),
        toggles: [
          OptionToggle(
            label: '快速模式',
            checked: toggle.checked,
            stay: true,
            disabled: toggle.disabled,
            title: toggle.title,
            onChange: (on) => onChangeStart(toggle.change(on)),
          ),
        ],
        footer: ContextWindowMenuFooter(
          value: start.contextWindow,
          disabled: disabled,
          onChanged: (window) => onChangeStart(
            window == null ? const StartPatch(clearContextWindow: true) : StartPatch(contextWindow: window),
          ),
        ),
        disabled: disabled,
        onSelect: (model) => onChangeStart(menus.withModel(agent, start, model)),
      ),
      effort: OptionMenu(
        label: '思考强度',
        text: menus.effortText(agent, start, profile),
        look: ChipLook.effort,
        value: start.effort,
        options: menus.effortOptions(agent, start.model, profile),
        slider: OptionSlider(
          low: '更快',
          high: '更强',
          reset: 'auto',
          accent: SliderAccent(color: accent?.$1 ?? c.brand, strong: accent?.$2 ?? c.brand),
        ),
        disabled: disabled,
        onSelect: (effort) => onChangeStart(StartPatch(effort: effort)),
      ),
    );

    return Wrap(
      spacing: 4 * k,
      runSpacing: 4 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [?profileChip, modeChip, modelPair],
    );
  }
}

/// 新會話模型選單底部（緊接快速模式下方）的上下文上限分段選擇器：默认／200K／500K／1M。
class ContextWindowMenuFooter extends StatelessWidget {
  const ContextWindowMenuFooter({super.key, required this.value, required this.onChanged, this.disabled = false});

  final int? value;
  final ValueChanged<int?> onChanged;
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final options = <int?>[
      null,
      ...contextWindowPresets,
      if (value != null && value! > 0 && !contextWindowPresets.contains(value)) value,
    ];
    return Padding(
      padding: EdgeInsets.fromLTRB(9 * k, 4 * k, 9 * k, 5 * k),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 5 * k,
        children: [
          Text(
            '上下文上限',
            style: TapText.sans(touch ? 10.8 : 11.0, height: 15.0, weight: FontWeight.w500, color: c.mutedFg),
          ),
          Container(
            padding: EdgeInsets.all(2.5 * k),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
            child: Row(
              spacing: 2 * k,
              children: [
                for (final option in options)
                  Expanded(
                    child: _ContextSegment(
                      key: ValueKey('start-context-limit-${option ?? 'default'}'),
                      label: option == null ? '默认' : formatContextWindow(option),
                      selected: value == option,
                      disabled: disabled,
                      onTap: () => onChanged(option),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ContextSegment extends StatefulWidget {
  const _ContextSegment({
    super.key,
    required this.label,
    required this.selected,
    required this.disabled,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool disabled;
  final VoidCallback onTap;

  @override
  State<_ContextSegment> createState() => _ContextSegmentState();
}

class _ContextSegmentState extends State<_ContextSegment> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final radius = innerRadius(TapSizes.radiusSm * k, 1.5 * k);
    final activeBg = theme.dark ? c.borderStrong : c.panelBg;
    final bg = widget.selected
        ? activeBg
        : (!touch && _over && !widget.disabled ? activeBg.withValues(alpha: 0.45) : null);
    return FocusTap(
      onTap: widget.disabled ? null : widget.onTap,
      radius: radius,
      unit: k,
      child: Semantics(
        button: true,
        selected: widget.selected,
        enabled: !widget.disabled,
        label: '上下文上限：${widget.label}',
        excludeSemantics: true,
        child: MouseRegion(
          cursor: widget.disabled ? MouseCursor.defer : SystemMouseCursors.click,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.disabled ? null : widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: (touch ? 28 : 24) * k),
              alignment: Alignment.center,
              padding: EdgeInsets.symmetric(horizontal: 4 * k),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(radius),
                boxShadow: widget.selected
                    ? [
                        BoxShadow(
                          color: theme.dark ? const Color(0x33000000) : const Color(0x1a141413),
                          blurRadius: 2 * k,
                          offset: Offset(0, 1 * k),
                        ),
                      ]
                    : null,
              ),
              child: Text(
                widget.label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(
                  touch ? 11.2 : 11.0,
                  height: 15.0,
                  weight: widget.selected ? FontWeight.w600 : FontWeight.w500,
                  color: widget.selected ? c.fg : c.mutedFg,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
