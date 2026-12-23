// Antigravity 的設定頁復用共用的設定檔保存、撤銷與原文編輯機制。
import 'package:flutter/widgets.dart';

import '../logic/agent_native.dart';
import '../state/config_doc.dart';
import '../ui/agent_pages.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import 'agy_options.dart';
import 'agy_permissions.dart';
import 'agy_rules.dart' show AgyPermissionRules;
import 'doc_parts.dart';
import 'settings_pages.dart';

void _save(ConfigDoc doc, String key, Object? value) => doc.writeJson(
  (current) => key == 'agentMode' && value == 'manual' ? {...current, key: ''} : setPath(current, [key], value),
);

String _mode(Map<String, dynamic> settings) =>
    settings.containsKey('agentMode') && settings['agentMode'] == '' ? 'manual' : getText(settings, ['agentMode']);

class AgyModelPage extends StatelessWidget {
  const AgyModelPage({super.key, required this.doc});
  final ConfigDoc doc;

  @override
  Widget build(BuildContext context) => DocPage(
    doc: doc,
    file: 'settings.json',
    json: true,
    note: '使用 Antigravity 的模型名称。新会话也可以单独选择模型。',
    builder: (context) => [
      DocField(
        label: '模型',
        hint: 'model',
        children: [
          AutoText(
            label: '模型',
            value: getText(doc.json!, ['model']),
            placeholder: '留空则使用 Antigravity 的默认模型',
            onCommit: (value) => _save(doc, 'model', value),
          ),
        ],
      ),
    ],
  );
}

class AgyPermissionsPage extends StatelessWidget {
  const AgyPermissionsPage({super.key, required this.doc, this.onEditFile});
  final ConfigDoc doc;
  final VoidCallback? onEditFile;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SaveStatus(doc: doc, file: 'settings.json', gap: 12 * k),
        DocGate(
          doc: doc,
          json: true,
          builder: (context) {
            final settings = doc.json ?? const <String, dynamic>{};
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DocFieldCard(
                  children: [
                    DocField(
                      label: '启动模式',
                      hint: 'agentMode',
                      children: [
                        Choice(
                          label: '启动模式',
                          value: _mode(settings),
                          options: [
                            ('', '照 CLI 默认'),
                            for (final entry in agyModeLabels.entries)
                              if (entry.key != 'default') (entry.key, entry.value),
                          ],
                          onChanged: (value) => _save(doc, 'agentMode', value),
                        ),
                      ],
                    ),
                    DocField(
                      label: '工具权限',
                      hint: 'toolPermission',
                      children: [
                        Choice(
                          label: '工具权限',
                          value: getText(settings, ['toolPermission']),
                          options: const [
                            ('', '照 CLI 默认'),
                            ('request-review', '需要时确认'),
                            ('proceed-in-sandbox', '在沙箱中执行'),
                            ('strict', '每次操作均确认'),
                            ('always-proceed', '直接执行'),
                          ],
                          onChanged: (value) => _save(doc, 'toolPermission', value),
                        ),
                        DocNote(
                          getText(settings, ['toolPermission']) == 'always-proceed'
                              ? '直接执行会自动批准命令、网络与 MCP 操作；明确设置的询问和禁止规则仍然生效。'
                              : 'Auto mode 需要终端沙箱及受支持的账号。工具确认优先在对话页显示审批卡片，也可切换至终端操作。',
                        ),
                      ],
                    ),
                  ],
                ),
                SizedBox(height: 18 * k),
                const DocSectionTitle('权限规则'),
                AgyPermissionRules(doc: doc),
                SizedBox(height: 7 * k),
                const DocNote(
                  '写入 ~/.gemini/antigravity-cli/settings.json 的全局规则，所有项目均生效（优先级：拒绝 > 询问 > 允许）。对新开的会话立即生效；正在运行的会话重新连接后应用。',
                ),
                if (onEditFile != null) ...[
                  SizedBox(height: 10 * k),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TapButton(
                      label: '编辑 settings.json 原文',
                      icon: TapIcon.filePen,
                      iconSize: 14 * k,
                      gap: 6,
                      small: true,
                      onPressed: onEditFile,
                    ),
                  ),
                ],
              ],
            );
          },
        ),
      ],
    );
  }
}

class AgyOtherPage extends StatelessWidget {
  const AgyOtherPage({super.key, required this.doc});
  final ConfigDoc doc;

  @override
  Widget build(BuildContext context) => DocPage(
    doc: doc,
    file: 'settings.json',
    json: true,
    builder: (context) => [
      DocField(
        label: '终端通知',
        hint: 'notifications',
        children: [
          Choice(
            label: '终端通知',
            value: getText(doc.json!, ['notifications']),
            options: const [('', '照 CLI 默认'), ('true', '开启'), ('false', '关闭')],
            onChanged: (value) => _save(doc, 'notifications', value.isEmpty ? null : value == 'true'),
          ),
        ],
      ),
    ],
  );
}

class AgyPages extends SettingsPages {
  const AgyPages();

  @override
  String broken(ConfigDoc doc) => doc.file != null && doc.json == null ? '设置文件格式有误' : '';

  @override
  List<SettingsRow>? rows(ConfigDoc doc, Map<String, dynamic>? current) {
    final settings = doc.json;
    if (settings == null) return null;
    final model = getText(settings, ['model']);
    final mode = _mode(settings);
    final permission = getText(settings, ['toolPermission']);
    final counts = agyRuleCounts(settings);
    final notifications = settings['notifications'];
    return [
      (label: '模型', value: model.isEmpty ? 'CLI 默认模型' : model, page: 'model'),
      (
        label: '权限',
        value: [
          if (mode.isNotEmpty) agyModeLabels[mode] ?? mode,
          if (permission.isNotEmpty) permission,
          if (counts.isNotEmpty) counts,
        ].join(' · '),
        page: 'permissions',
      ),
      (
        label: '其他',
        value: notifications == true
            ? '终端通知已开启'
            : notifications == false
            ? '终端通知已关闭'
            : 'CLI 默认设置',
        page: 'other',
      ),
    ];
  }

  @override
  Map<String, Widget Function(PageProps)> get pages => {
    'model': (props) => AgyModelPage(doc: props.doc),
    'permissions': (props) => AgyPermissionsPage(doc: props.doc, onEditFile: props.onEditFile),
    'other': (props) => AgyOtherPage(doc: props.doc),
  };
}
