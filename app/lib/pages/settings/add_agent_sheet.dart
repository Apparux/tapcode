// 「添加 CLI」（web/src/AddAgentSheet.tsx）：常見的終端型 CLI 範本（Gemini CLI、OpenCode…，寫明這台機器找不找得到、
// 怎麼安裝），或自己寫名稱與命令。加好了直接打開它那一頁（設配置、看狀態）。樣式照 agents.css 的 `.add-agent`、
// `.preset-card`；數字照 app/tool/spec/agent-sub3.mjs 的 add 情境量的。
// 跟網頁端不一樣的：「自定义命令」的兩個輸入框，網頁端沒有套到樣式（瀏覽器預設的框），這裡照「命令」那一頁的輸入框畫。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/agent_install.dart';
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart' show DocScroll;
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx, lineStrut;
import '../../ui/icon.dart';
import '../../ui/sheet.dart';
import '../../ui/ui_scale.dart';
import 'agent_bits.dart';
import 'parts.dart';
import 'settings.dart';

/// 打開「添加 CLI」；加好了傳回新的 CLI 的 ID（清單已經換上），收起是 null。[context] 要在 SettingsScope 底下。
Future<String?> showAddAgent(BuildContext context) {
  final controller = SettingsScope.read(context);
  final server = controller.viewed;
  final api = controller.scopedApi;
  return showSheet<String>(
    context,
    title: '添加 CLI',
    wide: true,
    builder: (_) => AddAgentBody(api: api, onAdded: (agent) => controller.putAgent(server, agent)),
  );
}

/// 面板的說明（`.add-agent-note`）：13×縮放、行高 1.6。
class AddAgentNote extends StatelessWidget {
  const AddAgentNote(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Text(text, style: uSans(13, line: 1.6, color: TapTheme.colorsOf(context).fg2));
}

/// 卡片排成格子（`.preset-cards`：`repeat(auto-fill, minmax(300px, 1fr))`、隔 8）：放得下幾欄排幾欄，同一排一樣高。
class PresetGrid extends StatelessWidget {
  const PresetGrid({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return LayoutBuilder(
      builder: (context, box) {
        final columns = ((box.maxWidth + 8 * k) / (300 * k + 8 * k)).floor().clamp(1, 99);
        if (columns == 1) {
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 8 * k, children: children);
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            for (var at = 0; at < children.length; at += columns)
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 8 * k,
                  children: [
                    for (var index = at; index < at + columns; index++)
                      Expanded(child: index < children.length ? children[index] : const SizedBox.shrink()),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

class AddAgentBody extends StatefulWidget {
  const AddAgentBody({super.key, required this.api, required this.onAdded});

  /// 那台的請求。
  final Api api;

  /// 加好了：把後端回的 CLI 換進清單。
  final ValueChanged<Map<String, dynamic>> onAdded;

  @override
  State<AddAgentBody> createState() => _AddAgentBodyState();
}

class _AddAgentBodyState extends State<AddAgentBody> {
  List<AgentPreset>? _presets;
  String? _loadError;

  /// 正在加的那一個：範本的 ID，自己寫的是空字串；沒有在加是 null。
  String? _adding;
  String? _addError;

  /// 「自定义命令」打開了。
  var _custom = false;
  final _name = TextEditingController();
  final _command = TextEditingController();
  var _interrupt = 'control';

  @override
  void initState() {
    super.initState();
    _name.addListener(() => setState(() {}));
    _command.addListener(() => setState(() {}));
    unawaited(_load());
  }

  @override
  void dispose() {
    _name.dispose();
    _command.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final data = await widget.api.get<Map<String, dynamic>>('/agents/presets');
      _presets = [
        for (final item in data['presets'] is List ? data['presets'] as List : const [])
          if (item is Map) AgentPreset.fromJson(item.cast<String, dynamic>()),
      ];
    } on Object catch (error) {
      _presets = const [];
      _loadError = '$error';
    }
    if (mounted) setState(() {});
  }

  Future<void> _add(String key, Map<String, Object?> request) async {
    if (_adding != null) return;
    setState(() {
      _adding = key;
      _addError = null;
    });
    try {
      final agent = await widget.api.post<Map<String, dynamic>>('/agents', request);
      widget.onAdded(agent);
      if (mounted) Navigator.of(context).pop(agent['id'] is String ? agent['id'] as String : null);
      return;
    } on Object catch (error) {
      _addError = '$error';
    }
    if (mounted) setState(() => _adding = null);
  }

  void _addCustom() {
    if (_name.text.trim().isEmpty || _command.text.trim().isEmpty) return;
    unawaited(_add('', {'name': _name.text, 'command': _command.text, 'interrupt': _interrupt}));
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final presets = _presets;
    final error = _addError ?? _loadError;
    final busy = _adding != null;
    final small = uSans(12, line: 1.45, color: c.mutedFg);
    return DocScroll(
      children: [
        const AddAgentNote(
          '加进来的 CLI 照终端的方式开会话：在项目目录里打开，在终端里操作；一样能设程序路径与几组配置。'
          'Tap-Code 读不到它们的对话记录，也看不出它们在忙还是空着。',
        ),
        SizedBox(height: 12 * k),
        if (presets == null)
          const LoadingLine('正在找这台机器上的 CLI…')
        else
          PresetGrid(
            children: [
              for (final preset in presets)
                PresetCard(
                  key: ValueKey(preset.id),
                  faded: preset.added,
                  mark: AgentMark(letter: markOf(preset.name)),
                  body: PresetText(
                    children: [
                      PresetTitle(name: preset.name, command: preset.command),
                      Text(preset.note, style: small),
                      if (preset.installed)
                        IconLine(
                          text: '这台机器上找得到',
                          icon: TapIcon.circleCheck,
                          iconSize: 12,
                          gap: 4,
                          style: small.copyWith(color: c.success),
                        )
                      else
                        Text.rich(
                          TextSpan(
                            children: [
                              const TextSpan(text: '没找到，安装：'),
                              TextSpan(
                                text: preset.install,
                                style: uMono(11.5, line: 1.45, color: c.mutedFg),
                              ),
                            ],
                          ),
                          style: small,
                          strutStyle: lineStrut(12 * 13 / 14, 1.45),
                        ),
                    ],
                  ),
                  action: Semantics(
                    container: true,
                    child: TapButton(
                      label: preset.added ? '已添加' : '添加',
                      small: true,
                      gap: 5,
                      iconSize: 14,
                      spin: _adding == preset.id,
                      onPressed: preset.added || busy ? null : () => _add(preset.id, {'preset': preset.id}),
                    ),
                  ),
                ),
              PresetCard(
                dashed: true,
                mark: AgentMark(
                  child: TapIconView(TapIcon.squareTerminal, size: 15 * k, color: c.fg2),
                ),
                body: !_custom
                    ? PresetText(
                        children: [
                          const PresetTitle(name: '自定义命令'),
                          Text('任意命令行程序：写名称与命令（程序名或绝对路径）', style: small),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 8 * k,
                        children: [
                          AgentField(
                            label: '名称',
                            child: PathInput(
                              controller: _name,
                              label: '名称',
                              maxLength: 40,
                              placeholder: '例如 我的工具',
                              // 觸控的裝置不自動聚焦（鍵盤不要自己跳出來）。
                              autofocus: !UiScale.touchOf(context),
                              onSubmitted: _addCustom,
                            ),
                          ),
                          AgentField(
                            label: '命令',
                            child: PathInput(
                              controller: _command,
                              label: '命令',
                              placeholder: '程序名（例如 gemini）或绝对路径',
                              mono: true,
                              onSubmitted: _addCustom,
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
                          EndActions(
                            children: [
                              TapButton(label: '取消', small: true, onPressed: () => setState(() => _custom = false)),
                              TapButton(
                                label: '添加',
                                small: true,
                                primary: true,
                                iconSize: 14,
                                spin: _adding == '',
                                onPressed: busy || _name.text.trim().isEmpty || _command.text.trim().isEmpty
                                    ? null
                                    : _addCustom,
                              ),
                            ],
                          ),
                        ],
                      ),
                action: _custom
                    ? null
                    : TapButton(
                        label: '写一个',
                        icon: TapIcon.plus,
                        small: true,
                        gap: 5,
                        iconSize: 14,
                        onPressed: () => setState(() {
                          _custom = true;
                          _name.clear();
                          _command.clear();
                          _interrupt = 'control';
                        }),
                      ),
              ),
            ],
          ),
        if (error != null) ...[SizedBox(height: 12 * k), FormError(error)],
        SizedBox(height: 8 * k),
      ],
    );
  }
}
