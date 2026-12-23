// Codex 在設定 → Agent 裡的小頁面（從總覽點進來）：供应者、模型、审批与沙箱。每一頁只管一件事，改了就存回 config.toml
// 最上層（lib/state/config_doc.dart），頂上寫「已保存 · 撤销」。對應 web/src/cli/codex/pages.tsx；數字照網頁端量的
// （app/tool/spec/agent-sub2.mjs 的 codex-*）。
import 'dart:async' show unawaited;

import 'package:flutter/widgets.dart';

import '../logic/agent_native.dart';
import '../logic/context_detail.dart' show formatContextWindow;
import '../pages/new_draft.dart' show clearDraftCaches;
import '../pages/team/team_member_options.dart' show clearTeamModelCaches;
import '../state/config_doc.dart';
import '../ui/agent_pages.dart' show AutoText;
import 'codex_config.dart';
import 'codex_provider_page.dart';
import 'doc_parts.dart';
import 'settings_pages.dart';

const _file = 'config.toml';

void _save(ConfigDoc doc, String key, String value) =>
    doc.write((content) => withTomlTop(content, key, value.isEmpty ? null : value));

void _saveInt(ConfigDoc doc, String key, String value) {
  clearDraftCaches();
  clearTeamModelCaches();
  unawaited(
    doc.write((content) => withTomlTopInt(content, key, int.tryParse(value.trim().replaceAll('_', '')))).then((saved) {
      if (saved) {
        clearDraftCaches();
        clearTeamModelCaches();
      }
    }),
  );
}

/// Codex：模型、推理強度與預設上下文上限。
class CodexModelPage extends StatelessWidget {
  const CodexModelPage({super.key, required this.doc});

  final ConfigDoc doc;

  @override
  Widget build(BuildContext context) => DocPage(
    doc: doc,
    file: _file,
    builder: (context) {
      final text = doc.file?.content ?? '';
      final rawWindow = tomlTop(text, 'model_context_window');
      final parsedWindow = int.tryParse(rawWindow.replaceAll('_', ''));
      const presets = [('200000', '200K'), ('272000', '272K'), ('500000', '500K'), ('1000000', '1M')];
      final windowOptions = <(String, String)>[
        ('', '不设（按模型默认）'),
        ...presets,
        if (parsedWindow != null && parsedWindow > 0 && !presets.any((item) => item.$1 == '$parsedWindow'))
          ('$parsedWindow', formatContextWindow(parsedWindow)),
      ];
      return [
        DocField(
          label: '模型',
          hint: 'model',
          children: [
            AutoText(
              label: '模型',
              value: tomlTop(text, 'model'),
              placeholder: '留空时使用 Codex 的默认模型',
              onCommit: (value) => _save(doc, 'model', value),
            ),
          ],
        ),
        DocField(
          label: '思考强度',
          hint: 'model_reasoning_effort',
          children: [
            Choice(
              label: '思考强度',
              value: tomlTop(text, 'model_reasoning_effort'),
              options: const [
                ('', '不设'),
                ('minimal', 'Minimal'),
                ('low', 'Low'),
                ('medium', 'Medium'),
                ('high', 'High'),
                ('xhigh', 'Extra high'),
              ],
              onChanged: (value) => _save(doc, 'model_reasoning_effort', value),
            ),
          ],
        ),
        DocField(
          label: '默认上下文上限',
          hint: 'model_context_window',
          children: [
            Choice(
              label: '默认上下文上限',
              value: parsedWindow != null && parsedWindow > 0 ? '$parsedWindow' : '',
              options: windowOptions,
              onChanged: (value) => _saveInt(doc, 'model_context_window', value),
            ),
          ],
        ),
      ];
    },
  );
}

/// Codex：審批、沙箱與選用的 profile。
class CodexApprovalPage extends StatelessWidget {
  const CodexApprovalPage({super.key, required this.doc, this.current});

  final ConfigDoc doc;
  final Map<String, dynamic>? current;

  @override
  Widget build(BuildContext context) => DocPage(
    doc: doc,
    file: _file,
    builder: (context) {
      final text = doc.file?.content ?? '';
      final profiles = codexProfiles(current);
      return [
        DocField(
          label: '审批',
          hint: 'approval_policy',
          children: [
            Choice(
              label: '审批',
              value: tomlTop(text, 'approval_policy'),
              options: [('', '不设（按需询问）'), for (final entry in codexApprovalLabels.entries) (entry.key, entry.value)],
              onChanged: (value) => _save(doc, 'approval_policy', value),
            ),
          ],
        ),
        DocField(
          label: '沙箱',
          hint: 'sandbox_mode',
          children: [
            Choice(
              label: '沙箱',
              value: tomlTop(text, 'sandbox_mode'),
              options: [('', '不设'), for (final entry in codexSandboxLabels.entries) (entry.key, entry.value)],
              onChanged: (value) => _save(doc, 'sandbox_mode', value),
            ),
          ],
        ),
        if (profiles.isNotEmpty)
          DocField(
            label: 'profile',
            hint: 'profile：选择后使用 config.toml 中对应的 [profiles.名称]',
            children: [
              Choice(
                label: 'profile',
                value: tomlTop(text, 'profile'),
                options: [('', '不选'), for (final name in profiles) (name, name)],
                onChanged: (value) => _save(doc, 'profile', value),
              ),
            ],
          ),
      ];
    },
  );
}

/// 總覽「设置」那幾列與點進去的小頁面。
class CodexPages extends SettingsPages {
  const CodexPages();

  @override
  List<SettingsRow>? rows(ConfigDoc doc, Map<String, dynamic>? current) {
    final file = doc.file;
    if (file == null) return null;
    final rows = codexSummary(file.content, current);
    return [
      (label: '供应者', value: rows.provider, page: 'provider'),
      (label: '模型', value: rows.model, page: 'model'),
      (label: '审批与沙箱', value: rows.approval, page: 'approval'),
    ];
  }

  @override
  Map<String, Widget Function(PageProps props)> get pages => {
    'provider': (props) => CodexProviderPage(
      doc: props.doc,
      api: props.api,
      current: props.current,
      onEditFile: props.onEditFile,
      editFileFrom: props.editFileFrom,
    ),
    'model': (props) => CodexModelPage(doc: props.doc),
    'approval': (props) => CodexApprovalPage(doc: props.doc, current: props.current),
  };
}
