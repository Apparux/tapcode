// 加進來的 CLI 的名稱、命令與中斷鍵（web/src/AgentDetail.tsx 的 CommandItem）：可以改名、換命令、換中斷鍵；移除（連同
// 程序路徑與配置）在編輯裡靠左，點了先確認。樣式照 agents.css 的「加進來的 CLI 的命令、添加 CLI」；數字照
// app/tool/spec/agent-sub3.mjs 的 command 情境量的。
import 'package:flutter/widgets.dart';

import '../../logic/agent_install.dart' show interrupts;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import 'agent_bits.dart';
import 'agent_scope.dart';
import 'parts.dart';

class CommandItem extends StatefulWidget {
  const CommandItem({super.key, required this.scope, required this.onRemoved});

  final AgentScope scope;

  /// 移除之後（回到 CLI 清單）。
  final VoidCallback onRemoved;

  @override
  State<CommandItem> createState() => _CommandItemState();
}

class _CommandItemState extends State<CommandItem> {
  AgentScope get scope => widget.scope;

  final _name = TextEditingController();
  final _command = TextEditingController();
  var _interrupt = 'control';
  var _editing = false;
  var _removing = false;
  var _saving = false;
  var _deleting = false;
  String? _saveError;
  String? _removeError;

  @override
  void dispose() {
    _name.dispose();
    _command.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    try {
      final updated = await scope.api.patch<Map<String, dynamic>>(scope.path, {
        'name': _name.text,
        'command': _command.text,
        'interrupt': _interrupt,
      });
      scope.putAgent({'id': scope.id, ...updated});
      _editing = false;
    } on Object catch (error) {
      _saveError = '$error';
    }
    if (mounted) setState(() => _saving = false);
  }

  Future<void> _remove() async {
    setState(() {
      _deleting = true;
      _removeError = null;
    });
    try {
      await scope.api.delete<Object?>(scope.path);
      // 先回到 CLI 清單，再從清單拿掉。
      widget.onRemoved();
      scope.removeAgent();
      return;
    } on Object catch (error) {
      _removeError = '$error';
    }
    if (mounted) setState(() => _deleting = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final added = scope.agent.added;
    if (added == null) return const SizedBox.shrink();
    final error = _saveError ?? _removeError;
    return PathCard(
      text: [
        Text(
          added.name,
          style: uSans(13.5, weight: FontWeight.w500, color: c.fg),
        ),
        Text(
          added.command,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: uMono(11.5, color: c.mutedFg),
        ),
        Text('中断这一轮用 ${added.interrupt == 'escape' ? 'Esc' : 'Ctrl+C'}', style: uSans(12, color: c.mutedFg)),
      ],
      action: _editing || _removing
          ? null
          : PathAction(
              label: '编辑',
              semantics: '编辑 ${added.name} 的名称与命令',
              onPressed: () => setState(() {
                _saveError = null;
                _name.text = added.name;
                _command.text = added.command;
                _interrupt = added.interrupt;
                _editing = true;
              }),
            ),
      below: _editing
          ? [
              AgentField(
                label: '名称',
                child: PathInput(controller: _name, label: '名称', maxLength: 40, onSubmitted: _save),
              ),
              AgentField(
                label: '命令',
                child: PathInput(
                  controller: _command,
                  label: '命令',
                  placeholder: '程序名（例如 gemini）或绝对路径',
                  mono: true,
                  onSubmitted: _save,
                ),
              ),
              AgentField(
                label: '中断这一轮',
                start: true,
                child: SettingsSeg<String>(
                  label: '中断这一轮用的键',
                  value: _interrupt,
                  options: interrupts,
                  onChanged: (next) => setState(() => _interrupt = next),
                ),
              ),
              if (error != null) FormError(error),
              EndActions(
                // 移除收在編輯裡、靠左，不跟「编辑」並排；點了先確認。
                leading: MutedTextButton(
                  label: '移除…',
                  semantics: '移除 ${added.name}',
                  icon: TapIcon.trash2,
                  onPressed: () => setState(() {
                    _removeError = null;
                    _editing = false;
                    _removing = true;
                  }),
                ),
                children: [
                  TapButton(label: '取消', small: true, onPressed: () => setState(() => _editing = false)),
                  TapButton(
                    label: '保存',
                    small: true,
                    primary: true,
                    spin: _saving,
                    iconSize: 14,
                    onPressed: _saving ? null : _save,
                  ),
                ],
              ),
            ]
          : _removing
          ? [
              Text(
                '移除 ${added.name}？它的程序路径与配置一起删掉；正在跑的会话照样跑完，之后不能再用它开会话。',
                style: uSans(12.5, line: 1.55, color: c.fg2),
              ),
              if (error != null) FormError(error),
              EndActions(
                children: [
                  TapButton(label: '取消', small: true, onPressed: () => setState(() => _removing = false)),
                  ArmedDangerButton(label: '移除', onPressed: _deleting ? null : _remove),
                ],
              ),
            ]
          : null,
    );
  }
}

/// 灰字的文字按鈕（`.text-button.agent-path-reset`）：靠左、往左多出 8，字的左緣對齊內距。
class MutedTextButton extends StatelessWidget {
  const MutedTextButton({
    super.key,
    required this.label,
    required this.semantics,
    required this.icon,
    required this.onPressed,
  });

  final String label;
  final String semantics;
  final TapIcon icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Transform.translate(
      offset: Offset(-8 * k, 0),
      child: FocusTap(
        onTap: onPressed,
        radius: TapSizes.radiusSm * 7 / 8 * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          label: semantics,
          excludeSemantics: true,
          onTap: onPressed,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onPressed,
            child: Container(
              height: 31.6,
              padding: EdgeInsets.symmetric(horizontal: 8 * k),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6 * k,
                children: [
                  TapIconView(icon, size: 14 * k, color: c.mutedFg),
                  Text(
                    label,
                    style: uSans(13, weight: FontWeight.w500, color: c.mutedFg),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
