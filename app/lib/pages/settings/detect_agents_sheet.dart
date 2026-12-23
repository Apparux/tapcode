// 「检测本机的 Agent」（web/src/DetectAgentsSheet.tsx）：每個認得的 CLI（接好的與加 CLI 的範本）在執行機器上找到幾份、
// 各是什麼版本，Tap-Code 正在用哪一份。找到但還沒加的範本可以直接添加；接好的 CLI 沒找到時點「安装」打開它那一頁（在
// 那裡選安裝方式、檢查必備的元件）。打開了才檢測（每一份都要起一次程序問版本）。樣式照 agents.css 的「检测本机的
// Agent」；數字照 app/tool/spec/agent-sub3.mjs 的 detect 情境量的。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/agent_install.dart';
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/agent_pages.dart' show DocScroll;
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx, lineStrut;
import '../../ui/icon.dart';
import '../../ui/sheet.dart';
import 'add_agent_sheet.dart' show AddAgentNote, PresetGrid;
import 'agent_bits.dart';
import 'settings.dart';

/// 打開「检测本机的 Agent」；點了某個 CLI 傳回它的 ID（由清單打開它那一頁），收起是 null。[context] 要在 SettingsScope 底下。
Future<String?> showDetectAgents(BuildContext context) {
  final controller = SettingsScope.read(context);
  final server = controller.viewed;
  final api = controller.scopedApi;
  return showSheet<String>(
    context,
    title: '检测本机的 Agent',
    wide: true,
    builder: (_) => DetectAgentsBody(api: api, onAdded: (agent) => controller.putAgent(server, agent)),
  );
}

class DetectAgentsBody extends StatefulWidget {
  const DetectAgentsBody({super.key, required this.api, required this.onAdded});

  /// 那台的請求。
  final Api api;

  /// 加了一個範本：把後端回的 CLI 換進清單。
  final ValueChanged<Map<String, dynamic>> onAdded;

  @override
  State<DetectAgentsBody> createState() => _DetectAgentsBodyState();
}

class _DetectAgentsBodyState extends State<DetectAgentsBody> {
  List<DetectedAgent>? _agents;
  String? _detectError;

  /// 正在檢測（第一次與「重新检测」）。
  var _busy = true;

  /// 正在加的那個範本。
  String? _adding;
  String? _addError;

  @override
  void initState() {
    super.initState();
    unawaited(_detect());
  }

  Future<void> _detect() async {
    setState(() => _busy = true);
    try {
      final data = await widget.api.post<Map<String, dynamic>>('/agents/detect');
      _agents = [
        for (final item in data['agents'] is List ? data['agents'] as List : const [])
          if (item is Map) DetectedAgent.fromJson(item.cast<String, dynamic>()),
      ];
      _detectError = null;
    } on Object catch (error) {
      _agents ??= const [];
      _detectError = '$error';
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _add(String preset) async {
    if (_adding != null) return;
    setState(() {
      _adding = preset;
      _addError = null;
    });
    try {
      widget.onAdded(await widget.api.post<Map<String, dynamic>>('/agents', {'preset': preset}));
      unawaited(_detect());
    } on Object catch (error) {
      _addError = '$error';
    }
    if (mounted) setState(() => _adding = null);
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final agents = _agents;
    final error = _addError ?? _detectError;
    return DocScroll(
      children: [
        const AddAgentNote('在执行机器的 PATH 以及 nvm、npm、bun、~/.local/bin 等常见位置查找已安装的 CLI，并读取各自的版本。'),
        SizedBox(height: 12 * k),
        if (agents == null)
          const LoadingLine('正在检测…', live: true)
        else
          PresetGrid(
            children: [
              for (final entry in agents)
                _DetectedCard(
                  key: ValueKey(entry.id),
                  entry: entry,
                  adding: _adding == entry.id,
                  disabled: _adding != null || _busy,
                  onAdd: () => _add(entry.id),
                  onOpen: () => Navigator.of(context).pop(entry.id),
                ),
            ],
          ),
        if (error != null) ...[SizedBox(height: 12 * k), FailedLine(error)],
        SizedBox(height: 12 * k),
        Align(
          alignment: Alignment.centerRight,
          child: TapButton(
            label: '重新检测',
            icon: TapIcon.refreshCw,
            iconSize: 15,
            gap: 6,
            spin: _busy,
            onPressed: _busy ? null : _detect,
          ),
        ),
        SizedBox(height: 8 * k),
      ],
    );
  }
}

class _DetectedCard extends StatelessWidget {
  const _DetectedCard({
    super.key,
    required this.entry,
    required this.adding,
    required this.disabled,
    required this.onAdd,
    required this.onOpen,
  });

  final DetectedAgent entry;
  final bool adding;
  final bool disabled;
  final VoidCallback onAdd;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final copies = foundCopies(entry);
    final found = copies.isNotEmpty;
    final small = uSans(12, line: 1.45, color: c.mutedFg);
    final code = uMono(11.5, line: 1.45, color: c.mutedFg);
    Widget button(String label, VoidCallback onTap, {bool spin = false}) => Semantics(
      container: true,
      child: TapButton(label: label, small: true, gap: 5, iconSize: 14, spin: spin, onPressed: disabled ? null : onTap),
    );
    return PresetCard(
      borderColor: found ? mix(c.success, 0.35, c.border) : null,
      mark: entry.builtin
          ? AgentMark(framed: false, child: AgentIcon(entry.id, size: 18 * k))
          : AgentMark(letter: markOf(entry.name)),
      body: PresetText(
        children: [
          PresetTitle(name: entry.name, command: entry.command),
          if (found)
            for (final copy in copies)
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.end,
                spacing: 6 * k,
                runSpacing: 2 * k,
                children: [
                  if (copy.path == entry.using)
                    IconLine(
                      text: '正在使用',
                      icon: TapIcon.circleCheck,
                      iconSize: 12,
                      gap: 3,
                      shrink: true,
                      style: small.copyWith(color: c.success, fontWeight: tapWeight(FontWeight.w600)),
                    ),
                  Text(
                    copy.version != null ? 'v${copy.version}' : '版本未知',
                    style: uMono(12, line: 1.45, color: c.mutedFg),
                  ),
                  Text(copy.path, style: code),
                ],
              )
          else
            Text.rich(
              TextSpan(
                children: [
                  const TextSpan(text: '未找到'),
                  if (!entry.builtin && entry.install != null) ...[
                    const TextSpan(text: '，安装命令：'),
                    TextSpan(
                      text: entry.install,
                      style: uMono(12, line: 1.45, color: c.mutedFg),
                    ),
                  ],
                ],
              ),
              style: small,
              strutStyle: lineStrut(12 * 13 / 14, 1.45),
            ),
        ],
      ),
      action: entry.builtin
          ? button(!found && entry.installable ? '安装' : '查看', onOpen)
          : entry.added
          ? button('查看', onOpen)
          : found
          ? button('添加', onAdd, spin: adding)
          : null,
    );
  }
}
