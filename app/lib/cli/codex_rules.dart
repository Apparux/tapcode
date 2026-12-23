// Codex 在「管理会话 → 权限」的那一頁：它批准過的命令（$CODEX_HOME/rules/default.rules，所有專案都用），一條一列，可以
// 拿掉（改了就存）。Codex 只在開始時讀一次這個檔：拿掉的對之後開的會話有效，正在跑的會話要重新連接。對應
// web/src/cli/codex/rules.tsx。
import 'package:flutter/widgets.dart';

import '../logic/agent_kinds.dart';
import '../pages/session_pages.dart';
import '../state/config_doc.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import 'claude_rules.dart' show RuleRow, RulesCard, RulesGroup;
import 'codex_permissions.dart';
import 'pages.dart';

/// 設定檔清單裡的 ID（後端 harness/codex/cli.rs 的 `files`）與檔名。
const _file = 'rules';
const _label = 'rules/default.rules';

/// 批准過的命令那個檔（會話所屬那台的 CLI 設定，跟總覽共用同一份）。
ConfigDoc _rulesDoc(RulesProps props) {
  final agent = props.session.agent;
  return props.docs.get('agent:$agent:$_file', () => agentDoc(props.api, agent, _file));
}

({String text, bool warn}) _summary(ConfigDoc doc) {
  if (doc.loading) return (text: '正在读取…', warn: false);
  if (doc.loadError != null) return (text: doc.loadError!, warn: true);
  final (:rules, :others) = prefixRules(doc.file?.content ?? '');
  if (rules.isEmpty && others == 0) return (text: '暂无批准过的命令', warn: false);
  return (
    text: [if (rules.isNotEmpty) '批准过的命令 ${rules.length} 条', if (others > 0) '其他规则 $others 条'].join(' · '),
    warn: false,
  );
}

class CodexRules extends RulesPages {
  const CodexRules();

  @override
  Widget entry(RulesProps props, VoidCallback onOpen) {
    final doc = _rulesDoc(props);
    return ListenableBuilder(
      listenable: doc,
      builder: (context, _) {
        final (:text, :warn) = _summary(doc);
        return Entry(icon: TapIcon.shieldCheck, label: '权限', value: text, warn: warn, onTap: onOpen);
      },
    );
  }

  @override
  Widget page(RulesProps props) => _RulesPage(props: props);
}

class _RulesPage extends StatelessWidget {
  const _RulesPage({required this.props});

  final RulesProps props;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final doc = _rulesDoc(props);
    return SettingsGate(
      state: props.state,
      builder: (context, data) => ListenableBuilder(
        listenable: doc,
        builder: (context, _) {
          final (:rules, :others) = prefixRules(doc.file?.content ?? '');
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SaveStatus(doc: doc, file: _label, gap: 12 * k),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12 * k,
                children: [
                  DocGate(
                    doc: doc,
                    // 網頁端把規則清單（自己有外框）放進小分類的卡片裡，照樣畫兩層框。
                    builder: (context) => SettingsSection(
                      note: const DocNote('在 Codex 的终端里选「不再询问」（Yes, and don\'t ask again）批准的命令记在这里，所有项目都用。'),
                      children: [
                        RulesCard(
                          children: [
                            RulesGroup(
                              title: '批准过的命令',
                              color: c.success,
                              count: rules.length,
                              empty: '尚无批准过的命令',
                              rows: [
                                for (final rule in rules)
                                  RuleRow(
                                    text: rule.prefix,
                                    note: rule.decision != 'allow' ? decisions[rule.decision] ?? rule.decision : null,
                                    removeLabel: '删除 ${rule.prefix}',
                                    onRemove: () => doc.write((text) => withoutPrefixRule(text, rule.raw)),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  // `.doc-page > .settings-note` 往上收 2。
                  Transform.translate(
                    offset: Offset(0, -2 * k),
                    child: DocNote(
                      '',
                      spans: [
                        TextSpan(
                          text: doc.file?.path ?? _label,
                          style: TapText.mono(11.1429, height: 17.2714, color: c.mutedFg),
                        ),
                        const TextSpan(text: '：以「命令开头」匹配，删除后新开的会话会重新询问。'),
                        if (others > 0) TextSpan(text: '另有 $others 条其他规则，请在「设置 → Agent → Codex」的设置文件中查看原文。'),
                      ],
                    ),
                  ),
                  if (data.running && resumes(props.session.agent))
                    Reconnect(
                      api: props.api,
                      session: props.session,
                      granted: 0,
                      note: 'Codex 只在开始时读取这些规则：正在运行的会话要重新连接才生效（对话接着，不会丢）。',
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}
