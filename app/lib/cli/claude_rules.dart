// Claude Code 在「管理会话 → 权限」的幾頁：幾處規則合在一起用。對應 web/src/cli/claude/rules.tsx 與 PermissionRules.tsx。
// - 本会话：在 Tap-Code 的審批卡片上選「本会话都允许」交給 CLI 的規則，只在這個程序裡有效；CLI 不讓外面拿掉，要清掉就
//   重新連接（對話接著，不會丟）。
// - 本项目 · 只给自己：.claude/settings.local.json（在這個專案選「不再询问」批准的都記在這裡）。
// - 本项目 · 共享：.claude/settings.json（會提交到 git）。
// - 全局：只寫幾條、寫明在設定 → Agent 管。
// 樣式照 agents.css 的「權限規則」；數字照網頁端手機版量的（app/tool/spec/pages.mjs 的 manage 情境，PAGE=权限）。
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart' show TextCapitalization;
import 'package:flutter/widgets.dart';

import '../logic/agent_kinds.dart';
import '../pages/session_pages.dart';
import '../state/config_doc.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart';
import '../ui/controls.dart';
import '../ui/cursor_blink.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/tap_select.dart';
import 'claude_permissions.dart';
import '../platform/text_input.dart';
import 'pages.dart';

/// 專案裡兩個設定檔（.claude/settings.local.json、.claude/settings.json）：總覽與各頁共用同一份。
ConfigDoc _projectDoc(RulesProps props, String file) => props.docs.get(
  '${props.session.id}:$file',
  () => sessionDoc(props.api, props.session.id, file),
  onSaved: props.state.refresh,
);

/// 一個專案設定檔的規則寫的：有幾條；沒有這個檔、讀不懂時照實寫。
String docSummary(ConfigDoc doc, String label) {
  if (doc.loading) return '正在读取…';
  if (doc.loadError != null) return doc.loadError!;
  final json = doc.json;
  if (json == null) return '$label 格式有误';
  if (!(doc.file?.exists ?? false)) return '暂无规则（尚未创建该文件）';
  final counts = ruleCounts(json);
  return counts.isEmpty ? '暂无规则' : counts;
}

bool _broken(ConfigDoc doc) => doc.loadError != null || (doc.file != null && doc.json == null);

class ClaudeRules extends RulesPages {
  const ClaudeRules();

  @override
  Widget entry(RulesProps props, VoidCallback onOpen) => _RulesEntry(props: props, onOpen: onOpen);

  @override
  Widget page(RulesProps props) => _PermissionsPage(props: props);

  @override
  Map<String, ({String title, Widget Function(RulesProps props) render})> get subpages => {
    'granted': (title: '本会话', render: (props) => _GrantedPage(props: props)),
    'local': (title: '本项目 · 只给自己', render: (props) => _ProjectRulesPage(props: props, page: 'local')),
    'project': (title: '本项目 · 共享', render: (props) => _ProjectRulesPage(props: props, page: 'project')),
  };
}

/// 管理會話總覽「权限」那一列：本會話允許了幾條、這個專案有幾條（讀不懂的照實寫、標成要注意）。
class _RulesEntry extends StatelessWidget {
  const _RulesEntry({required this.props, required this.onOpen});

  final RulesProps props;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final local = _projectDoc(props, 'local');
    final project = _projectDoc(props, 'project');
    return ListenableBuilder(
      listenable: Listenable.merge([local, project, props.state]),
      builder: (context, _) {
        final data = props.state.data;
        RulesSource source(ConfigDoc doc) => (loading: doc.loading, error: doc.loadError, json: doc.json);
        final rules = permissionsSummary(data?.granted.length ?? 0, source(local), source(project));
        return Entry(
          icon: TapIcon.shieldCheck,
          label: '权限',
          value: data != null || props.state.error != null ? rules.text : '正在读取…',
          warn: rules.warn,
          onTap: onOpen,
        );
      },
    );
  }
}

/// 「权限」：幾個地方的規則合在一起用，一列一處，點進去是那一處的規則。
class _PermissionsPage extends StatelessWidget {
  const _PermissionsPage({required this.props});

  final RulesProps props;

  @override
  Widget build(BuildContext context) {
    final local = _projectDoc(props, 'local');
    final project = _projectDoc(props, 'project');
    return SettingsGate(
      state: props.state,
      builder: (context, data) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListenableBuilder(
            listenable: Listenable.merge([local, project]),
            builder: (context, _) => SettingsSection(
              note: const DocNote('几个地方的规则合在一起用；同一个操作同时有允许与拒绝时照拒绝。'),
              children: [
                Entry(
                  label: '本会话',
                  value: data.granted.isNotEmpty
                      ? '允许 ${data.granted.length} 条 · 只在这个会话'
                      : data.running
                      ? '尚无规则'
                      : '会话已经结束',
                  onTap: () => props.open('granted'),
                ),
                Entry(
                  label: '本项目 · 只给自己',
                  value: docSummary(local, '.claude/settings.local.json'),
                  warn: _broken(local),
                  onTap: () => props.open('local'),
                ),
                Entry(
                  label: '本项目 · 共享',
                  value: docSummary(project, '.claude/settings.json'),
                  warn: _broken(project),
                  onTap: () => props.open('project'),
                ),
                _GlobalRules(props: props),
              ],
            ),
          ),
          if (data.running && resumes(props.session.agent))
            Reconnect(api: props.api, session: props.session, granted: data.granted.length),
        ],
      ),
    );
  }
}

/// 全域的權限規則只寫幾條：在設定 → Agent → 這個 CLI → 权限 管（會話所屬那台的 CLI 設定）。
class _GlobalRules extends StatelessWidget {
  const _GlobalRules({required this.props});

  final RulesProps props;

  @override
  Widget build(BuildContext context) {
    final agent = props.session.agent;
    final doc = props.docs.get('agent:$agent:settings', () => agentDoc(props.api, agent, 'settings'));
    return ListenableBuilder(
      listenable: doc,
      builder: (context, _) {
        final settings = doc.file == null ? null : doc.json;
        final counts = settings == null ? '' : ruleCounts(settings);
        return Entry(
          label: '全局',
          value: doc.loading && doc.loadError == null
              ? '正在读取…'
              : settings != null
              ? '${counts.isEmpty ? '暂无规则' : counts} · 在「设置 → Agent → ${agentNameOf(agent)} → 权限」中修改'
              : '无法读取全局设置',
        );
      },
    );
  }
}

/// 規則的一組（`.rules-group`）：標題（允許是綠的、拒絕是紅的）、旁邊一行小字、最右邊幾條；底下一條一列（等寬字、
/// 淡底、右邊移除的叉），沒有時寫「尚无规则」。
class RulesGroup extends StatelessWidget {
  const RulesGroup({
    super.key,
    required this.title,
    this.hint,
    this.color,
    required this.count,
    required this.rows,
    this.empty = '尚无规则',
  });

  final String title;
  final String? hint;
  final Color? color;
  final int count;
  final List<Widget> rows;
  final String empty;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            spacing: 8 * k,
            children: [
              Text(
                title,
                style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w600, color: color ?? c.fg),
              ),
              if (hint != null) Text(hint!, style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
              const Spacer(),
              Text(
                '$count',
                style: TapText.sans(
                  10.6786,
                  height: 16.0179,
                  weight: FontWeight.w600,
                  color: c.mutedFg,
                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ],
          ),
        ),
        SizedBox(height: 6 * k),
        if (rows.isEmpty)
          SettingsEmptyState(empty, inCard: false)
        else
          Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 4 * k, children: rows),
      ],
    );
  }
}

/// 一條規則（`.rules-group li`）：至少 32 高、左 10 右 4、圓角 8、--muted 的底；等寬字（12.5×縮放）可以換行，右邊
/// 26 見方的叉（[onRemove] 是 null 時沒有）；[note] 是等寬字後面的小字（Codex 的「询问」「禁止」）。
class RuleRow extends StatelessWidget {
  const RuleRow({super.key, required this.text, this.note, this.removeLabel, this.onRemove});

  final String text;
  final String? note;
  final String? removeLabel;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      constraints: BoxConstraints(minHeight: 32 * k),
      padding: EdgeInsets.fromLTRB(10 * k, 2 * k, 4 * k, 2 * k),
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
      child: Row(
        spacing: 6 * k,
        children: [
          Expanded(
            child: Text(text, style: TapText.mono(11.6071, height: 17.4107, color: c.fg)),
          ),
          if (note != null) Text(note!, style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
          if (removeLabel != null) _RemoveButton(label: removeLabel!, onTap: onRemove),
        ],
      ),
    );
  }
}

/// 拿掉一條（`.icon-button.is-small`）：26 見方、圓角 6、14 的叉；按著時 --muted 的底、--fg 的叉（`.icon-button:active`，
/// 不是 --button-hover-bg：主題可以把兩個設成不同的顏色）。
class _RemoveButton extends StatefulWidget {
  const _RemoveButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  State<_RemoveButton> createState() => _RemoveButtonState();
}

class _RemoveButtonState extends State<_RemoveButton> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final enabled = widget.onTap != null;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusXs * 6 / 5 * k,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: widget.label,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapUp: (_) => setState(() => _down = false),
          onTapCancel: () => setState(() => _down = false),
          onTap: widget.onTap,
          child: Opacity(
            opacity: enabled ? 1 : 0.45,
            child: Container(
              width: 26 * k,
              height: 26 * k,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: _down ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * k),
              ),
              child: TapIconView(TapIcon.x, size: 14 * k, color: _down ? c.fg : c.mutedFg),
            ),
          ),
        ),
      ),
    );
  }
}

/// 規則的清單（`.rules`）：外框 12、14 的留白，組與組間隔 12。
class RulesCard extends StatelessWidget {
  const RulesCard({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(vertical: 12 * k, horizontal: setX * k),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ).shadowed(theme.shadows.cardShadow, theme.shadows.cardInset, scale: k),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12 * k, children: children),
    );
  }
}

/// 「本会话」：選「本会话都允许」交給 CLI 的規則（拿不掉，重新連接就清掉）。
class _GrantedPage extends StatelessWidget {
  const _GrantedPage({required this.props});

  final RulesProps props;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return SettingsGate(
      state: props.state,
      builder: (context, data) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12 * k,
        children: [
          RulesCard(
            children: [
              RulesGroup(
                title: '允许',
                hint: '只在这个会话',
                color: c.success,
                count: data.granted.length,
                empty: data.running ? '尚无规则' : '会话已结束，不再保留本会话的规则',
                rows: [for (final rule in data.granted) RuleRow(text: rule)],
              ),
            ],
          ),
          // `.doc-page > .settings-note` 往上收 2。
          Transform.translate(
            offset: Offset(0, -2 * k),
            child: const DocNote(
              '在 Tap-Code 的审批卡片上选「本会话都允许」的：只在这个会话的 CLI 里有效，结束或重新连接就没了，CLI 不让从外面一条一条拿掉。在终端里批准的这里看不到。',
            ),
          ),
          if (data.running && resumes(props.session.agent) && data.granted.isNotEmpty)
            Reconnect(api: props.api, session: props.session, granted: data.granted.length),
        ],
      ),
    );
  }
}

/// 「本项目」的一頁：這個檔的權限規則，改了就存。
class _ProjectRulesPage extends StatelessWidget {
  const _ProjectRulesPage({required this.props, required this.page});

  final RulesProps props;

  /// local 或 project。
  final String page;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final doc = _projectDoc(props, page);
    return ListenableBuilder(
      listenable: Listenable.merge([doc, props.state]),
      builder: (context, _) {
        final file = props.state.data?.files.where((item) => item.id == page).firstOrNull;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SaveStatus(doc: doc, file: file?.label ?? '设置文件', gap: 12 * k),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12 * k,
              children: [
                DocGate(
                  doc: doc,
                  json: true,
                  builder: (context) => PermissionRules(doc: doc),
                ),
                // `.doc-page > .settings-note` 往上收 2。
                Transform.translate(
                  offset: Offset(0, -2 * k),
                  child: DocNote(
                    '',
                    spans: [
                      if (file != null)
                        TextSpan(
                          text: file.path,
                          style: TapText.mono(11.1429, height: 17.2714, color: c.mutedFg),
                        ),
                      if (file != null) const TextSpan(text: '：'),
                      TextSpan(text: page == 'local' ? '在这个项目选「不再询问」批准的操作都记在这里，只给自己、不提交 git。' : '会提交到 git，项目里所有人都用。'),
                      if (!(doc.file?.exists ?? false)) const TextSpan(text: ' 还没有这个文件，加第一条的时候新建。'),
                    ],
                  ),
                ),
                if (file != null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TapButton(
                      label: '编辑 ${file.label} 原文',
                      icon: TapIcon.filePen,
                      iconSize: 14 * k,
                      gap: 6,
                      small: true,
                      onPressed: () => props.onEditFile(file),
                    ),
                  ),
              ],
            ),
          ],
        );
      },
    );
  }
}

/// 權限規則的清單（PermissionRules.tsx）：允許、詢問、拒絕一條一列，可以拿掉、可以加；額外的目錄有的時候才列。改一條
/// 就存回那個檔（其他的設定照原樣，別處剛改過就重讀再套一次）。
class PermissionRules extends StatefulWidget {
  const PermissionRules({super.key, required this.doc});

  final ConfigDoc doc;

  @override
  State<PermissionRules> createState() => _PermissionRulesState();
}

class _PermissionRulesState extends State<PermissionRules> {
  var _kind = RuleKind.allow;
  final _rule = TextEditingController();
  final _directory = TextEditingController();

  @override
  void initState() {
    super.initState();
    _rule.addListener(() => setState(() {}));
    _directory.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _rule.dispose();
    _directory.dispose();
    super.dispose();
  }

  Future<void> _addRule() async {
    final text = _rule.text;
    if (text.trim().isEmpty) return;
    if (await widget.doc.writeJson((value) => withRule(value, _kind, text))) _rule.clear();
  }

  Future<void> _addDirectory() async {
    final text = _directory.text;
    if (text.trim().isEmpty) return;
    if (await widget.doc.writeJson((value) => withDirectory(value, text))) _directory.clear();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final doc = widget.doc;
    return ListenableBuilder(
      listenable: doc,
      builder: (context, _) {
        final settings = doc.json ?? const {};
        final directories = directoriesOf(settings);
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
                count: rulesOf(settings, kind.id).length,
                rows: [
                  for (final entry in rulesOf(settings, kind.id))
                    RuleRow(
                      text: entry,
                      removeLabel: '移除${kind.label}的 $entry',
                      onRemove: saving ? null : () => doc.writeJson((value) => withoutRule(value, kind.id, entry)),
                    ),
                ],
              ),
            if (directories.isNotEmpty)
              RulesGroup(
                title: '额外的目录',
                hint: '项目以外也可读写',
                count: directories.length,
                rows: [
                  for (final entry in directories)
                    RuleRow(
                      text: entry,
                      removeLabel: '移除目录 $entry',
                      onRemove: saving ? null : () => doc.writeJson((value) => withoutDirectory(value, entry)),
                    ),
                ],
              ),
            // 加一條（`.rules-add`）：上面一條線、留白 10；第二列（額外的目錄）沒有線。
            Container(
              padding: EdgeInsets.only(top: 10 * k),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12 * k,
                children: [
                  Row(
                    spacing: 6 * k,
                    children: [
                      _KindSelect(value: _kind, onChanged: (kind) => setState(() => _kind = kind)),
                      Expanded(
                        child: RuleInput(
                          controller: _rule,
                          label: '规则',
                          placeholder: '例如 Bash(npm run test:*)、Read(./docs/**)、WebFetch(domain:github.com)',
                          onSubmitted: _addRule,
                        ),
                      ),
                      _AddButton(onPressed: _rule.text.trim().isEmpty || saving ? null : _addRule),
                    ],
                  ),
                  Row(
                    spacing: 6 * k,
                    children: [
                      // 與上一列的種類選單同寬，兩個輸入框的左緣對齊。
                      SizedBox(
                        width: 96 * k,
                        child: Text('额外的目录', style: TapText.sans(11.6071, height: 17.4107, color: c.fg2)),
                      ),
                      Expanded(
                        child: RuleInput(
                          controller: _directory,
                          label: '额外的目录',
                          placeholder: '例如 /data/shared',
                          onSubmitted: _addDirectory,
                        ),
                      ),
                      _AddButton(onPressed: _directory.text.trim().isEmpty || saving ? null : _addDirectory),
                    ],
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 「添加」（`.button.is-small`，前面 14 的加號、間隔 4）。
class _AddButton extends StatelessWidget {
  const _AddButton({required this.onPressed});

  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => TapButton(
    label: '添加',
    icon: TapIcon.plus,
    iconSize: 14 * cssPx(context),
    gap: 4,
    small: true,
    onPressed: onPressed,
  );
}

/// 規則的輸入框（`.rules-add input`）：34 高、左右 10、等寬字（14×縮放），提示照內文字；聚焦時框變品牌色、外面一圈光暈。
class RuleInput extends StatefulWidget {
  const RuleInput({
    super.key,
    required this.controller,
    required this.label,
    required this.placeholder,
    required this.onSubmitted,
  });

  final TextEditingController controller;
  final String label;
  final String placeholder;
  final VoidCallback onSubmitted;

  @override
  State<RuleInput> createState() => _RuleInputState();
}

class _RuleInputState extends State<RuleInput> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final focused = _focus.hasFocus;
    return Semantics(
      label: widget.label,
      textField: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _focus.requestFocus,
        child: TapFieldFrame(
          focused: focused,
          height: tapSelectHeight(context),
          padding: EdgeInsets.symmetric(horizontal: 11 * k),
          child: CupertinoTextField(
            cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
            controller: widget.controller,
            focusNode: _focus,
            decoration: null,
            padding: EdgeInsets.zero,
            style: TapText.mono(13, height: 19.5, color: c.fg),
            placeholder: widget.placeholder,
            placeholderStyle: TapText.mono(13, height: 19.5, color: c.mutedFg),
            cursorColor: c.brand,
            autocorrect: false,
            enableSuggestions: platformEnableSuggestions(),
            textCapitalization: TextCapitalization.none,
            onSubmitted: (_) => widget.onSubmitted(),
          ),
        ),
      ),
    );
  }
}

/// 規則的種類：共用的 [TapSelect]，固定 96 寬（「允许」「询问」「拒绝」一樣寬，加入列不跟著跳）。
class _KindSelect extends StatelessWidget {
  const _KindSelect({required this.value, required this.onChanged});

  final RuleKind value;
  final ValueChanged<RuleKind> onChanged;

  @override
  Widget build(BuildContext context) => TapSelect<RuleKind>(
    label: '规则的种类',
    value: value,
    options: [for (final kind in ruleKinds) (kind.id, kind.label)],
    width: 96 * cssPx(context),
    onChanged: onChanged,
  );
}
