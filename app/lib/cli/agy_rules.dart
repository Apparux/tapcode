// Antigravity 在「管理会话 → 权限」與「设置 → Agent → Antigravity → 权限」共用的權限規則維護介面：
// 讀寫執行機器上 ~/.gemini/antigravity-cli/settings.json 的 permissions.{allow,ask,deny}，
// 支援直接輸入命令前綴自動包成 command(...)，也支援完整 action(target) 與 regex 規則。
import 'package:flutter/widgets.dart';

import '../logic/agent_files.dart';
import '../logic/agent_kinds.dart';
import '../pages/session_pages.dart';
import '../state/config_doc.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/tap_select.dart';
import 'agy_permissions.dart';
import 'claude_rules.dart' show RuleInput, RuleRow, RulesCard, RulesGroup;
import 'pages.dart';

const _fileId = 'settings';
const _fileLabel = 'settings.json';

ConfigDoc _agySettingsDoc(RulesProps props) {
  final agent = props.session.agent;
  return props.docs.get('agent:$agent:$_fileId', () => agentDoc(props.api, agent, _fileId));
}

({String text, bool warn}) _summary(ConfigDoc doc) {
  if (doc.loading) return (text: '正在读取…', warn: false);
  if (doc.loadError != null) return (text: doc.loadError!, warn: true);
  final json = doc.json;
  if (json == null) return (text: 'settings.json 格式有误', warn: true);
  final counts = agyRuleCounts(json);
  return (text: counts.isEmpty ? '暂无权限规则' : counts, warn: false);
}

class AgyRules extends RulesPages {
  const AgyRules();

  @override
  Widget entry(RulesProps props, VoidCallback onOpen) {
    final doc = _agySettingsDoc(props);
    return ListenableBuilder(
      listenable: doc,
      builder: (context, _) {
        final (:text, :warn) = _summary(doc);
        return Entry(icon: TapIcon.shieldCheck, label: '权限', value: text, warn: warn, onTap: onOpen);
      },
    );
  }

  @override
  Widget page(RulesProps props) => _AgySessionRulesPage(props: props);
}

class _AgySessionRulesPage extends StatelessWidget {
  const _AgySessionRulesPage({required this.props});

  final RulesProps props;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final doc = _agySettingsDoc(props);
    return SettingsGate(
      state: props.state,
      builder: (context, data) => ListenableBuilder(
        listenable: doc,
        builder: (context, _) {
          final opened = doc.file;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SaveStatus(doc: doc, file: _fileLabel, gap: 12 * k),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12 * k,
                children: [
                  DocGate(
                    doc: doc,
                    json: true,
                    builder: (context) => AgyPermissionRules(doc: doc),
                  ),
                  Transform.translate(
                    offset: Offset(0, -2 * k),
                    child: DocNote(
                      '',
                      spans: [
                        TextSpan(
                          text: opened?.path ?? '~/.gemini/antigravity-cli/settings.json',
                          style: TapText.mono(11.1429, height: 17.2714, color: c.mutedFg),
                        ),
                        const TextSpan(text: '：全局生效（优先级：拒绝 > 询问 > 允许）。输入纯命令前缀将自动包装为 command(…)，按词前缀匹配同类命令。'),
                      ],
                    ),
                  ),
                  if (opened != null)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TapButton(
                        label: '编辑 $_fileLabel 原文',
                        icon: TapIcon.filePen,
                        iconSize: 14 * k,
                        gap: 6,
                        small: true,
                        onPressed: () => props.onEditFile(
                          AgentFile(
                            id: _fileId,
                            label: _fileLabel,
                            path: opened.path,
                            format: opened.format,
                            note: 'Antigravity CLI 的全局设置与权限规则',
                            exists: opened.exists,
                          ),
                        ),
                      ),
                    ),
                  if (data.running && resumes(props.session.agent))
                    Reconnect(
                      api: props.api,
                      session: props.session,
                      granted: 0,
                      note: '修改 settings.json 中的权限规则对新开的会话立即生效；正在运行的会话如需立刻应用，可重新连接（对话将继续保留）。',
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

/// Antigravity 權限規則清單元件（允許 / 詢問 / 拒絕），共用於 Agent 設定頁與管理會話頁。
class AgyPermissionRules extends StatefulWidget {
  const AgyPermissionRules({super.key, required this.doc});

  final ConfigDoc doc;

  @override
  State<AgyPermissionRules> createState() => _AgyPermissionRulesState();
}

class _AgyPermissionRulesState extends State<AgyPermissionRules> {
  var _kind = RuleKind.allow;
  final _rule = TextEditingController();
  var _problem = '';

  @override
  void initState() {
    super.initState();
    _rule.addListener(() {
      if (_problem.isNotEmpty) {
        setState(() => _problem = '');
      } else {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _rule.dispose();
    super.dispose();
  }

  Future<void> _addRule() async {
    final normalized = normalizeAgyRule(_rule.text, asCommandIfBare: true);
    if (normalized.isEmpty) return;
    if (!isValidAgyRule(normalized)) {
      setState(() {
        _problem = '规则格式有误：请输入命令前缀（如 git status），或使用 command(…)、read_file(…)、write_file(…)、read_url(…)、mcp(…) 格式。';
      });
      return;
    }
    setState(() => _problem = '');
    if (await widget.doc.writeJson((value) => agyWithRule(value, _kind, normalized)) && mounted) {
      _rule.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final doc = widget.doc;
    return ListenableBuilder(
      listenable: doc,
      builder: (context, _) {
        final settings = doc.json ?? const <String, dynamic>{};
        final saving = doc.saving;
        return RulesCard(
          children: [
            for (final kind in ruleKinds)
              RulesGroup(
                title: kind.label,
                hint: kind.hint,
                color: switch (kind.id) {
                  RuleKind.allow => c.success,
                  RuleKind.deny => c.destructive,
                  RuleKind.ask => null,
                },
                count: agyRulesOf(settings, kind.id).length,
                rows: [
                  for (final entry in agyRulesOf(settings, kind.id))
                    RuleRow(
                      text: entry,
                      removeLabel: '删除${kind.label}规则 $entry',
                      onRemove: saving ? null : () => doc.writeJson((value) => agyWithoutRule(value, kind.id, entry)),
                    ),
                ],
              ),
            Container(
              padding: EdgeInsets.only(top: 10 * k),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  Row(
                    spacing: 6 * k,
                    children: [
                      _AgyKindSelect(value: _kind, onChanged: (kind) => setState(() => _kind = kind)),
                      Expanded(
                        child: RuleInput(
                          controller: _rule,
                          label: '权限规则',
                          placeholder: '如 git status、cargo test 或 command(regex:npm run (build|test))',
                          onSubmitted: _addRule,
                        ),
                      ),
                      TapButton(
                        label: '添加',
                        icon: TapIcon.plus,
                        iconSize: 14 * k,
                        gap: 4,
                        small: true,
                        onPressed: _rule.text.trim().isEmpty || saving ? null : _addRule,
                      ),
                    ],
                  ),
                  Text(
                    '直接输入命令前缀（如 git status）将自动保存为 command(git status)；亦支持 read_file(/path)、write_file(src/)、read_url(domain)、mcp(server/*)。',
                    style: TapText.sans(10.6786, height: 15.8, color: c.mutedFg),
                  ),
                  if (_problem.isNotEmpty) FormError(_problem),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 規則類型：共用的 [TapSelect]，固定 96 寬（「允许」「询问」「拒绝」一樣寬，加入列不跟著跳）。
class _AgyKindSelect extends StatelessWidget {
  const _AgyKindSelect({required this.value, required this.onChanged});

  final RuleKind value;
  final ValueChanged<RuleKind> onChanged;

  @override
  Widget build(BuildContext context) => TapSelect<RuleKind>(
    label: '规则类型',
    value: value,
    options: [for (final kind in ruleKinds) (kind.id, kind.label)],
    width: 96 * cssPx(context),
    onChanged: onChanged,
  );
}
