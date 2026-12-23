// 團隊成員的角色說明（成員列表採就地詳情編輯）：
// 共用說明文字與新建團隊、添加成員面板裡可展開的「角色说明」欄位。字數照後端（`server/src/teams.rs` 的 `ROLE_PROMPT_MAX_CHARS`）算 Unicode 字元。
import 'package:flutter/widgets.dart';

import '../../logic/team.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import '../session/addon_field.dart' show AddonField, AddonFieldState, FieldAddons;
import 'team_tap.dart';

/// 詳情設定頁與新建面板共用的說明。
const teamRolePromptNote = '成员第一次收到消息或任务时附上；修改后随下一条消息送达，不会打断当前工作。';

/// 新建團隊、添加成員面板裡的「角色说明」：預設收起（有內容時寫第一行；超長時標紅並可由外部自動展開），展開後是多行欄位與字數。
class TeamRolePromptDraftField extends StatefulWidget {
  const TeamRolePromptDraftField({
    super.key,
    required this.controller,
    this.disabled = false,
    this.label = '角色说明',
    this.expandNonce = 0,
    this.addons,
    this.addonKey,
    this.fieldKey,
  });

  final TextEditingController controller;
  final bool disabled;

  /// 讀屏念的名稱（新建面板寫第幾位成員）。
  final String label;

  /// 外部要求展開此欄時遞增（例如表單送出校驗到該成員角色說明超長）。
  final int expandNonce;

  /// 語言轉換等輸入插件；未給時退回一般多行欄位。
  final FieldAddons? addons;

  /// 成員 CLI 變更時用以重建插件（切換「发送前自动转换」預設）。
  final Object? addonKey;

  /// 供外層送出前呼叫 [AddonFieldState.prepare]。
  final GlobalKey<AddonFieldState>? fieldKey;

  @override
  State<TeamRolePromptDraftField> createState() => _TeamRolePromptDraftFieldState();
}

class _TeamRolePromptDraftFieldState extends State<TeamRolePromptDraftField> {
  final _focus = FocusNode();
  var _open = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    if (widget.expandNonce > 0) _open = true;
  }

  @override
  void didUpdateWidget(covariant TeamRolePromptDraftField old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
    if (widget.expandNonce != old.expandNonce && widget.expandNonce > 0 && !_open) {
      _open = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    _focus.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _toggle() {
    setState(() => _open = !_open);
    if (_open) WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final preview = rolePromptPreview(widget.controller.text);
    final tooLong = rolePromptError(widget.controller.text);
    final count = widget.controller.text.trim().runes.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        TeamTap(
          label: _open ? '收起${widget.label}' : '展开${widget.label}',
          selected: _open,
          minSize: touch ? 36 : null,
          radius: TapSizes.radiusSm * k,
          onTap: widget.disabled ? null : _toggle,
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: 2 * k),
            child: Row(
              spacing: 4 * k,
              children: [
                TapIconView(
                  _open ? TapIcon.chevronDown : TapIcon.chevronRight,
                  size: 12,
                  color: tooLong != null ? c.destructive : c.mutedFg,
                ),
                Text(
                  '角色说明',
                  style: TapText.sans(
                    11.4,
                    height: 16.0,
                    weight: FontWeight.w500,
                    color: tooLong != null ? c.destructive : c.fg2,
                  ),
                ),
                if (!_open)
                  Expanded(
                    child: Text(
                      preview ?? '未设置',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.2, height: 16.0, color: tooLong != null ? c.destructive : c.mutedFg),
                    ),
                  ),
                if (tooLong != null)
                  Container(
                    padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1 * k),
                    decoration: BoxDecoration(
                      color: c.destructive.withValues(alpha: 0.12),
                      border: Border.all(color: c.destructive.withValues(alpha: 0.45), width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                    ),
                    child: Text(
                      '超出字数 $count/$teamRolePromptMax',
                      style: TapText.mono(10.0, height: 14.0, weight: FontWeight.w600, color: c.destructive),
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (_open) ...[
          Container(
            decoration: tooLong == null
                ? null
                : BoxDecoration(
                    border: Border.all(color: c.destructive, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                  ),
            child: widget.addons != null
                ? Semantics(
                    container: true,
                    child: IgnorePointer(
                      ignoring: widget.disabled,
                      child: Opacity(
                        opacity: widget.disabled ? 0.6 : 1.0,
                        child: AddonField(
                          key: widget.fieldKey,
                          controller: widget.controller,
                          focusNode: _focus,
                          label: widget.label,
                          placeholder: '例如：负责前端界面与交互的实现，完成后说明改动的文件与测试结果。',
                          addons: widget.addons,
                          addonKey: widget.addonKey,
                          minHeight: 88 * k,
                          maxLength: 100000,
                        ),
                      ),
                    ),
                  )
                : Semantics(
                    label: widget.label,
                    textField: true,
                    child: FieldBox(
                      controller: widget.controller,
                      focus: _focus,
                      placeholder: '例如：负责前端界面与交互的实现，完成后说明改动的文件与测试结果。',
                      keyboard: TextInputType.multiline,
                      lines: 4,
                    ),
                  ),
          ),
          Row(
            spacing: 8 * k,
            children: [
              Expanded(
                child: Text(
                  tooLong ?? teamRolePromptNote,
                  style: TapText.sans(11.0, height: 16.0, color: tooLong != null ? c.destructive : c.mutedFg),
                ),
              ),
              Text(
                '$count / $teamRolePromptMax',
                style: TapText.mono(
                  10.5,
                  height: 16.0,
                  weight: tooLong != null ? FontWeight.w600 : FontWeight.w400,
                  color: tooLong != null ? c.destructive : c.mutedFg,
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}
