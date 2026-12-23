// 「程序」那一頁的一項：找到的程序、手動指定路徑（web/src/AgentPaths.tsx 的 AgentPathItem）。後端會在 PATH 與常見安裝位置
// （nvm、npm、bun、~/.local/bin…）自動尋找；找不到或想用別的版本時可以手動指定。只改 Tap-Code 自己的設定，不碰 CLI 的
// 設定。改了就存：離開輸入框、按回車、點找到的路徑或「改回自动查找」時存，狀態寫在頁頭（存好可撤銷、失敗可重試）。
// 樣式照 styles.css 的「設定：CLI 程式路徑」；數字照 app/tool/spec/agent-sub3.mjs 的 program 情境量的。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../logic/paths.dart' show executablePlaceholder, isAbsolutePath;
import '../../state/auto_save.dart';
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart' show SaveStatus;
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/key_focus.dart';
import '../../ui/ui_scale.dart';
import 'agent_bits.dart';
import 'agent_scope.dart';

class AgentPathItem extends StatefulWidget {
  const AgentPathItem({super.key, required this.scope});

  final AgentScope scope;

  @override
  State<AgentPathItem> createState() => _AgentPathItemState();
}

class _AgentPathItemState extends State<AgentPathItem> {
  AgentScope get scope => widget.scope;

  final _value = TextEditingController();
  var _open = false;

  /// 手動指定的路徑（null 是自動尋找）：改了就存，存好可以撤銷。
  late final _saver = ValueSaver<String?>(scope.agent.customPath, _write, onRestore: _restore);

  /// 最後送出去存的那一個（正在存時也算：按回車接著失焦不會送兩次）。
  late String? _committed = scope.agent.customPath;

  @override
  void initState() {
    super.initState();
    _value.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    // 打到一半直接離開這一頁：寫好的路徑也存。
    if (_open) _commit();
    _saver.dispose();
    _value.dispose();
    super.dispose();
  }

  Future<void> _write(String? executable) async {
    final updated = await scope.api.put<Map<String, dynamic>>(scope.path, {'executable': executable});
    scope.putAgent({'id': scope.id, ...updated});
  }

  void _restore(String? executable) {
    _committed = executable;
    if (mounted) _value.text = executable ?? '';
  }

  /// 照輸入框裡的存：留空是改回自動尋找；不是絕對路徑時寫原因、不存。
  void _commit() {
    final value = _value.text.trim();
    final target = value.isEmpty ? null : value;
    if (target == _committed) {
      if (!_saver.canRetry) _saver.problem(null);
      return;
    }
    if (target != null && !isAbsolutePath(target)) {
      _saver.problem('请输入绝对路径');
      return;
    }
    _committed = target;
    unawaited(_saver.save(target));
  }

  void _use(String? path) {
    _value.text = path ?? '';
    _commit();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final agent = scope.agent;
    final name = scope.name;
    final others = [
      for (final path in agent.candidates)
        if (path != agent.executable) path,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 頁頭的保存狀態（電腦吸在路徑那一列右邊，手機吸在標題列下面）。
        SaveStatus(doc: _saver, gap: 10 * k),
        PathCard(
          text: [
            Text(
              '路径',
              style: uSans(13.5, weight: FontWeight.w500, color: c.fg),
            ),
            if (agent.available)
              Text(
                agent.executable,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: uMono(11.5, color: c.mutedFg),
              )
            else
              Text('未找到', style: uSans(12, color: c.destructive)),
            if (agent.custom) Text('手动指定', style: uSans(11, color: c.brand)),
          ],
          action: _open
              ? null
              : PathAction(
                  label: agent.available ? '更改' : '指定路径',
                  semantics: '${agent.available ? '更改' : '指定'} $name 的程序路径',
                  onPressed: () => setState(() {
                    _open = true;
                    _saver.saved = agent.customPath;
                    _committed = agent.customPath;
                    _saver.problem(null);
                    _value.text = agent.customPath ?? '';
                  }),
                ),
          below: !_open
              ? null
              : [
                  PathInput(
                    controller: _value,
                    label: '$name 的程序路径',
                    placeholder: executablePlaceholder(agent.id, current: agent.executable),
                    mono: true,
                    autofocus: !UiScale.touchOf(context),
                    onSubmitted: _commit,
                    onBlur: _commit,
                  ),
                  if (others.isNotEmpty)
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 6 * k,
                      runSpacing: 6 * k,
                      children: [
                        Text('在执行机器上找到：', style: uSans(12, color: c.mutedFg)),
                        for (final path in others) _Chip(path: path, onTap: () => _use(path)),
                      ],
                    ),
                  Text('填写绝对路径，离开输入框时自动保存；留空则自动查找。', style: uSans(12, color: c.mutedFg)),
                  EndActions(
                    leading: agent.custom ? TapButton(label: '改回自动查找', small: true, onPressed: () => _use(null)) : null,
                    children: [
                      TapButton(
                        label: '完成',
                        small: true,
                        onPressed: () {
                          _commit();
                          setState(() => _open = false);
                        },
                      ),
                    ],
                  ),
                ],
        ),
      ],
    );
  }
}

/// 找到的其他路徑（`.chip`）：膠囊、1 的框，點了填進輸入框。
class _Chip extends StatelessWidget {
  const _Chip({required this.path, required this.onTap});

  final String path;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusPill,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: path,
        excludeSemantics: true,
        onTap: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 28 * 13 / 14),
            padding: EdgeInsets.symmetric(horizontal: 12 * k),
            decoration: BoxDecoration(
              color: c.bg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    path,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: uMono(11.5, color: c.fg2),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
