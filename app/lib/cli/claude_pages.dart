// Claude Code 在設定 → Agent 裡的小頁面（從總覽點進來）：连线、模型、权限、环境变量、其他。每一頁只管一件事，改了就存回
// settings.json（lib/state/config_doc.dart），頂上寫「已保存 · 撤销」。對應 web/src/cli/claude/pages.tsx；數字照網頁端量的
// （app/tool/spec/agent-sub2.mjs 的 claude-*）。
import 'dart:async' show unawaited;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../logic/agent_config.dart';
import '../logic/agent_native.dart';
import '../logic/agent_profiles.dart' show secretName;
import '../logic/context_detail.dart' show formatContextWindow;
import '../pages/new_draft.dart' show clearDraftCaches;
import '../pages/settings/parts.dart' show SettingsSeg;
import '../pages/team/team_member_options.dart' show clearTeamModelCaches;
import '../state/config_doc.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart';
import '../ui/controls.dart';
import '../ui/cursor_blink.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/tap_select.dart' show tapSelectHeight;
import 'claude_config.dart';
import 'claude_rules.dart' show PermissionRules, RuleInput;
import 'doc_parts.dart';
import '../platform/text_input.dart';
import 'settings_pages.dart';

const _file = 'settings.json';

/// `/model` 認得的別名（網頁端輸入框的建議清單）。
const claudeModels = ['opus', 'sonnet', 'haiku', 'fable', 'opusplan', 'opus[1m]', 'sonnet[1m]'];

void _save(ConfigDoc doc, List<String> path, Object? value) =>
    doc.writeJson((current) => setPath(current, path, value));

/// 分段選擇（三四個選項），選了馬上存：電腦上照字寬、靠左（與下拉選單同一列看起來一樣寬窄）；手機上排在名稱下面時撐滿。
Widget _seg(String label, String value, List<(String, String)> options, ValueChanged<String> onChanged) => Builder(
  builder: (context) {
    final wide = docWide(context);
    final seg = SettingsSeg<String>(label: label, value: value, options: options, stretch: !wide, onChanged: onChanged);
    // 欄位那一欄是撐滿排的：電腦上自己靠左，不然軌道會跟著撐滿。
    return wide ? Align(alignment: Alignment.centerLeft, child: seg) : seg;
  },
);

/// Claude Code：認證（只留一種）、API 地址、代理、歸屬標識。
class ClaudeConnectionPage extends StatefulWidget {
  const ClaudeConnectionPage({super.key, required this.doc});

  final ConfigDoc doc;

  @override
  State<ClaudeConnectionPage> createState() => _ClaudeConnectionPageState();
}

class _ClaudeConnectionPageState extends State<ClaudeConnectionPage> {
  /// 選了另一種、還沒填值時先記著（填好才存，原來的那一種那時才拿掉）。
  ClaudeAuth? _mode;
  ClaudeAuth? _active;

  @override
  Widget build(BuildContext context) {
    final doc = widget.doc;
    return DocPage(
      doc: doc,
      file: _file,
      json: true,
      note: 'Claude Code 一次只使用一种认证，更换后原来的认证将被移除。无图形界面的服务器使用订阅账号时，一般用 claude setup-token 生成长期令牌；中转站一般提供 Auth Token，并需同时填写 API 地址。',
      builder: (context) {
        final settings = doc.json ?? const {};
        final active = claudeAuth(settings);
        // 現在用的那一種變了（存好了、在別處改了）：選的跟著換。
        if (_active != active.mode) {
          _active = active.mode;
          _mode = active.mode;
        }
        final mode = _mode ?? active.mode;
        final item = claudeAuthItem(mode);
        final activeLabel = authName(claudeAuthItem(active.mode).label);
        final pending = mode != active.mode;
        return [
          DocField(
            label: '认证',
            hint: item.path?.join('.') ?? '不在设置里写密钥',
            children: [
              Choice(
                label: '认证方式',
                value: mode.name,
                options: [for (final entry in claudeAuthItems) (entry.id.name, entry.label)],
                onChanged: (value) => setState(() => _mode = ClaudeAuth.values.byName(value)),
              ),
              if (mode == ClaudeAuth.login) ...[
                if (pending)
                  TapButton(
                    label: '改用登录的账号（移除现在的$activeLabel）',
                    small: true,
                    block: true,
                    onPressed: () => doc.writeJson((current) => withClaudeAuth(current, ClaudeAuth.login, '')),
                  ),
              ] else
                AutoText(
                  key: ValueKey(mode),
                  label: '密钥',
                  value: pending ? '' : active.value,
                  placeholder: item.placeholder,
                  // apiKeyHelper 寫的是取金鑰的命令，不是金鑰本身。
                  secret: mode != ClaudeAuth.helper,
                  onCommit: (value) => doc.writeJson((current) => withClaudeAuth(current, mode, value)),
                ),
              if (pending && mode != ClaudeAuth.login && active.mode != ClaudeAuth.login)
                DocHint('填写后，原来的$activeLabel将被移除'),
            ],
          ),
          DocField(
            label: 'API 地址',
            hint: 'env.ANTHROPIC_BASE_URL',
            children: [
              AutoText(
                label: 'API 地址',
                value: getText(settings, ['env', 'ANTHROPIC_BASE_URL']),
                placeholder: '留空则使用官方地址；使用中转站时填写它提供的地址',
                onCommit: (value) => _save(doc, ['env', 'ANTHROPIC_BASE_URL'], value),
              ),
            ],
          ),
          DocField(
            label: '代理',
            hint: 'env.HTTPS_PROXY',
            children: [
              AutoText(
                label: '代理',
                value: getText(settings, ['env', 'HTTPS_PROXY']),
                placeholder: 'http://127.0.0.1:7890',
                onCommit: (value) => _save(doc, ['env', 'HTTPS_PROXY'], value),
              ),
            ],
          ),
          DocField(
            label: '归属标识',
            hint: 'env.$claudeAttribution：部分中转站不接受此请求头，可以关闭',
            children: [
              _seg('归属标识', getText(settings, ['env', claudeAttribution]), const [
                ('', '不设（发送）'),
                ('1', '发送'),
                ('0', '不发送'),
              ], (value) => _save(doc, ['env', claudeAttribution], value)),
            ],
          ),
        ];
      },
    );
  }
}

/// Claude Code：模型、思考強度、總是思考、上下文上限一段，模型對應另一段（接中轉站時才用）。
class ClaudeModelPage extends StatelessWidget {
  const ClaudeModelPage({super.key, required this.doc});

  final ConfigDoc doc;

  @override
  Widget build(BuildContext context) => DocPage(
    doc: doc,
    file: _file,
    json: true,
    builder: (context) {
      final settings = doc.json ?? const {};
      final thinking = getText(settings, ['alwaysThinkingEnabled']);
      Widget mapping((String, String) item) => DocField(
        label: item.$1,
        hint: 'env.${item.$2}',
        children: [
          AutoText(
            label: '${item.$1} 对应',
            value: getText(settings, ['env', item.$2]),
            placeholder: '沿用原名',
            onCommit: (value) => _save(doc, ['env', item.$2], value),
          ),
        ],
      );
      return [
        DocSection(
          children: [
            DocField(
              label: '模型',
              hint: 'model：新会话默认使用，会话中可用 /model 切换',
              children: [
                AutoText(
                  label: '模型',
                  value: getText(settings, ['model']),
                  placeholder: '留空时使用账号的默认模型',
                  onCommit: (value) => _save(doc, ['model'], value),
                ),
              ],
            ),
            DocField(
              label: '思考强度',
              hint: 'effortLevel',
              children: [
                Choice(
                  label: '思考强度',
                  value: getText(settings, ['effortLevel']),
                  options: const [
                    ('', '不设'),
                    ('low', 'Low'),
                    ('medium', 'Medium'),
                    ('high', 'High'),
                    ('xhigh', 'Extra high'),
                  ],
                  onChanged: (value) => _save(doc, ['effortLevel'], value),
                ),
              ],
            ),
            DocField(
              label: '总是思考',
              hint: 'alwaysThinkingEnabled',
              children: [
                _seg(
                  '总是思考',
                  thinking == 'true'
                      ? 'on'
                      : thinking == 'false'
                      ? 'off'
                      : '',
                  const [('', '不设'), ('on', '开'), ('off', '关')],
                  (value) => _save(doc, ['alwaysThinkingEnabled'], value.isEmpty ? null : value == 'on'),
                ),
              ],
            ),
            _claudeContextWindowField(doc, settings),
          ],
        ),
        DocSection(
          title: '模型对应',
          subtitle: '连接中转站或其他供应商时使用',
          children: [for (final item in claudeMappings) mapping(item)],
        ),
      ];
    },
  );
}

Widget _claudeContextWindowField(ConfigDoc doc, Map<String, dynamic> settings) {
  final raw = settings['tapCodeContextWindow'];
  final configured = raw is num ? raw.toInt() : (raw is String ? int.tryParse(raw.trim()) : null);
  final disable1m = getText(settings, ['env', 'CLAUDE_CODE_DISABLE_1M_CONTEXT']).trim() == '1';
  final current = (configured != null && configured > 0) ? configured : (disable1m ? 200000 : null);
  const presets = [('200000', '200K'), ('500000', '500K'), ('1000000', '1M')];
  final options = <(String, String)>[
    ('', '不设（按模型默认）'),
    ...presets,
    if (current != null && !presets.any((item) => item.$1 == '$current')) ('$current', formatContextWindow(current)),
  ];
  return DocField(
    label: '默认上下文上限',
    hint: 'tapCodeContextWindow / env.CLAUDE_CODE_DISABLE_1M_CONTEXT',
    children: [
      Choice(
        label: '默认上下文上限',
        value: current == null ? '' : '$current',
        options: options,
        onChanged: (value) {
          final parsed = int.tryParse(value.trim());
          clearDraftCaches();
          clearTeamModelCaches();
          unawaited(
            doc
                .writeJson((currentJson) {
                  if (parsed == null || parsed <= 0) {
                    var next = setPath(currentJson, ['tapCodeContextWindow'], null);
                    next = setPath(next, ['env', 'CLAUDE_CODE_DISABLE_1M_CONTEXT'], null);
                    return next;
                  }
                  var next = setPath(currentJson, ['tapCodeContextWindow'], parsed);
                  next = setPath(next, ['env', 'CLAUDE_CODE_DISABLE_1M_CONTEXT'], parsed == 200000 ? '1' : null);
                  return next;
                })
                .then((saved) {
                  if (saved) {
                    clearDraftCaches();
                    clearTeamModelCaches();
                  }
                }),
          );
        },
      ),
    ],
  );
}

/// Claude Code：權限模式與允許、詢問、拒絕的規則（全域的，寫在 settings.json）。
class ClaudePermissionsPage extends StatelessWidget {
  const ClaudePermissionsPage({super.key, required this.doc});

  final ConfigDoc doc;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SaveStatus(doc: doc, file: _file, gap: 12 * k),
        DocGate(
          doc: doc,
          json: true,
          builder: (context) {
            final settings = doc.json ?? const {};
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DocFieldCard(
                  children: [
                    DocField(
                      label: '审批模式',
                      hint: 'permissions.defaultMode：新会话以此模式开始',
                      children: [
                        Choice(
                          label: '审批模式',
                          value: getText(settings, ['permissions', 'defaultMode']),
                          options: [
                            ('', '不设（每次询问）'),
                            for (final entry in claudeModeLabels.entries) (entry.key, entry.value),
                          ],
                          onChanged: (value) => _save(doc, ['permissions', 'defaultMode'], value),
                        ),
                      ],
                    ),
                  ],
                ),
                SizedBox(height: 18 * k),
                const DocSectionTitle('规则'),
                PermissionRules(doc: doc),
                SizedBox(height: 7 * k),
                const DocNote('适用于所有项目。仅针对某个项目的规则（在该项目中选择「不再询问」批准的）请在该会话的「管理会话 → 权限」中修改。'),
              ],
            );
          },
        ),
      ],
    );
  }
}

const _envRule = '名称只能包含英文字母、数字与 _，且不能以数字开头';

/// Claude Code：其他環境變數（沒有自己那一頁的），一列一個，改了就存。
class ClaudeEnvPage extends StatefulWidget {
  const ClaudeEnvPage({super.key, required this.doc});

  final ConfigDoc doc;

  @override
  State<ClaudeEnvPage> createState() => _ClaudeEnvPageState();
}

class _ClaudeEnvPageState extends State<ClaudeEnvPage> {
  final _name = TextEditingController();
  final _value = TextEditingController();
  final _paste = TextEditingController();
  var _pasting = false;
  var _problem = '';

  ConfigDoc get doc => widget.doc;

  @override
  void initState() {
    super.initState();
    for (final controller in [_name, _value, _paste]) {
      controller.addListener(() => setState(() {}));
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _value.dispose();
    _paste.dispose();
    super.dispose();
  }

  /// 改名：照原本的位置換掉。
  void _rename(String from, String to) => doc.writeJson((current) {
    final env = current['env'] is Map ? (current['env'] as Map).cast<String, dynamic>() : <String, dynamic>{};
    if (to.isEmpty || to == from) return current;
    if (!envName.hasMatch(to)) throw FormatException('$to：$_envRule');
    if (env.containsKey(to)) throw FormatException('已存在 $to');
    return setPath(
      current,
      ['env'],
      {for (final entry in env.entries) entry.key == from ? to : entry.key: entry.value},
    );
  });

  Future<void> _add() async {
    AutoText.flush();
    final key = _name.text.trim();
    if (key.isEmpty) return;
    if (!envName.hasMatch(key)) {
      setState(() => _problem = _envRule);
      return;
    }
    setState(() => _problem = '');
    final value = _value.text;
    if (await doc.writeJson((current) => setPath(current, ['env', key], value)) && mounted) {
      _name.clear();
      _value.clear();
    }
  }

  Future<void> _addPasted() async {
    final parsed = parseEnv(_paste.text);
    if (parsed.error != null) {
      setState(() => _problem = parsed.error!);
      return;
    }
    setState(() => _problem = '');
    final ok = await doc.writeJson(
      (current) => parsed.env.fold(current, (result, item) => setPath(result, ['env', item.name], item.value)),
    );
    if (ok && mounted) {
      _paste.clear();
      setState(() => _pasting = false);
    }
  }

  Widget _row(BuildContext context, String key, String value) {
    final k = cssPx(context);
    final name = AutoText(label: '环境变量的名称', value: key, onCommit: (next) => _rename(key, next));
    final field = AutoText(
      label: '$key 的值',
      value: value,
      secret: secretName(key),
      onCommit: (next) => doc.writeJson((current) => setPath(current, ['env', key], next)),
    );
    final remove = _IconButton(
      label: '移除 $key',
      onTap: () {
        AutoText.flush();
        doc.writeJson((current) => setPath(current, ['env', key], null));
      },
    );
    // 電腦上一列排開：名稱（2 份、至少 8em）｜值（3 份）｜移除。
    if (docWide(context)) {
      return Row(
        key: ValueKey('env:$key'),
        spacing: 6 * k,
        children: [
          Expanded(
            flex: 2,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 8 * 13),
              child: name,
            ),
          ),
          Expanded(flex: 3, child: field),
          remove,
        ],
      );
    }
    // 手機上名稱一行、值一行，移除在名稱那一行的右邊（與輸入框同高、置中）。
    return Row(
      key: ValueKey('env:$key'),
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6 * k,
      children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 6 * k, children: [name, field]),
        ),
        SizedBox(
          height: tapSelectHeight(context),
          child: Center(child: remove),
        ),
      ],
    );
  }

  /// 加一個（`.rules-add`：放不下就換行，輸入框的基準寬 14em）。
  Widget _addForm(BuildContext context, double width) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final name = RuleInput(controller: _name, label: '新的环境变量名称', placeholder: '名称', onSubmitted: _add);
    final value = RuleInput(controller: _value, label: '新的环境变量的值', placeholder: '值', onSubmitted: _add);
    final add = TapButton(
      label: '添加',
      icon: TapIcon.plus,
      iconSize: 14 * k,
      gap: 4,
      small: true,
      onPressed: _name.text.trim().isEmpty ? null : _add,
    );
    final paste = TapTextButton(label: '批量粘贴', onPressed: () => setState(() => _pasting = !_pasting));
    const basis = 14 * 13.0;
    // 兩個輸入框與「添加」放得下同一行（電腦）：「批量粘贴」換到下一行；放不下（手機）：名稱自己一行。
    final together = width >= basis * 2 + (6 + 6 + 66) * k;
    return Container(
      padding: EdgeInsets.only(top: 10 * k),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: together
            ? [
                Row(
                  spacing: 6 * k,
                  children: [
                    Expanded(child: name),
                    Expanded(child: value),
                    add,
                  ],
                ),
                paste,
              ]
            : [
                Row(children: [Expanded(child: name)]),
                Row(
                  spacing: 6 * k,
                  children: [
                    Expanded(child: value),
                    add,
                    paste,
                  ],
                ),
              ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => DocPage(
    doc: doc,
    file: _file,
    json: true,
    note: '保存在 settings.json 的 env 中，Claude Code 启动时载入，并覆盖启动环境中的同名变量。API 地址、密钥、代理与模型对应请在各自的页面中修改。',
    builder: (context) {
      final c = TapTheme.colorsOf(context);
      final k = cssPx(context);
      final rows = otherEnv(doc.json ?? const {});
      return [
        if (rows.isNotEmpty)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: docWide(context) ? 6 * k : 0,
            children: [
              for (final (index, (key, value)) in rows.indexed) ...[
                // 手機上一個變數占兩行，變數之間畫一條分隔線，才分得出哪個值屬於哪個名稱。
                if (index > 0 && !docWide(context))
                  Padding(
                    padding: EdgeInsets.symmetric(vertical: 10 * k),
                    child: Container(height: k, color: c.border),
                  ),
                _row(context, key, value),
              ],
            ],
          )
        else
          Text('尚无其他环境变量', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
        LayoutBuilder(builder: (context, box) => _addForm(context, box.maxWidth)),
        if (_pasting)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 6 * k,
            children: [
              _PasteBox(controller: _paste),
              TapButton(label: '全部添加', small: true, onPressed: _paste.text.trim().isEmpty ? null : _addPasted),
            ],
          ),
        if (_problem.isNotEmpty) FormError(_problem),
      ];
    },
  );
}

/// 整段貼上的輸入框（`textarea.agent-launch-text`）：4 行、至少 72 高、上下 8 左右 10、等寬字 12.5×縮放、行高 1.6。
class _PasteBox extends StatefulWidget {
  const _PasteBox({required this.controller});

  final TextEditingController controller;

  @override
  State<_PasteBox> createState() => _PasteBoxState();
}

class _PasteBoxState extends State<_PasteBox> {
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
    final style = TapText.mono(11.6071, height: 18.5714, color: c.fg);
    return Semantics(
      label: '批量粘贴环境变量',
      textField: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _focus.requestFocus,
        child: AnimatedContainer(
          duration: TapMotion.fast,
          width: double.infinity,
          constraints: BoxConstraints(minHeight: 72 * k),
          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
          decoration: BoxDecoration(
            color: c.bg,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
            boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * k)],
          ),
          child: CupertinoTextField(
            cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
            controller: widget.controller,
            focusNode: _focus,
            decoration: null,
            padding: EdgeInsets.zero,
            style: style,
            minLines: 4,
            maxLines: null,
            placeholder: 'NAME=value\nOTHER=value',
            placeholderStyle: style.copyWith(color: c.mutedFg),
            cursorColor: c.brand,
            autocorrect: false,
            enableSuggestions: platformEnableSuggestions(),
            textCapitalization: TextCapitalization.none,
            keyboardType: TextInputType.multiline,
          ),
        ),
      ),
    );
  }
}

/// 移除一列（`.icon-button.is-small`）：26 見方、圓角 6、15 的叉；按著時 --muted 的底、--fg 的叉（`.icon-button:active`，
/// 不是 --button-hover-bg：主題可以把兩個設成不同的顏色）。
class _IconButton extends StatefulWidget {
  const _IconButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  State<_IconButton> createState() => _IconButtonState();
}

class _IconButtonState extends State<_IconButton> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusXs * 6 / 5 * k,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        label: widget.label,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _down = true),
          onTapUp: (_) => setState(() => _down = false),
          onTapCancel: () => setState(() => _down = false),
          onTap: widget.onTap,
          child: Container(
            width: 26 * k,
            height: 26 * k,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: _down ? c.muted : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * k),
            ),
            child: TapIconView(TapIcon.x, size: 15 * k, color: _down ? c.fg : c.mutedFg),
          ),
        ),
      ),
    );
  }
}

/// Claude Code：回覆語言、更新頻道、少發請求。
class ClaudeOtherPage extends StatelessWidget {
  const ClaudeOtherPage({super.key, required this.doc});

  final ConfigDoc doc;

  @override
  Widget build(BuildContext context) => DocPage(
    doc: doc,
    file: _file,
    json: true,
    builder: (context) {
      final settings = doc.json ?? const {};
      return [
        DocField(
          label: '回复语言',
          hint: 'language',
          children: [
            AutoText(
              label: '回复语言',
              value: getText(settings, ['language']),
              placeholder: '例如 中文；留空时跟随对话所用的语言',
              onCommit: (value) => _save(doc, ['language'], value),
            ),
          ],
        ),
        DocField(
          label: '更新频道',
          hint: 'autoUpdatesChannel：检查最新版本时按此频道',
          children: [
            Choice(
              label: '更新频道',
              value: getText(settings, ['autoUpdatesChannel']),
              options: const [('', '不设（最新版）'), ('latest', '最新版'), ('stable', '稳定版'), ('rc', '预览版（rc）')],
              onChanged: (value) => _save(doc, ['autoUpdatesChannel'], value),
            ),
          ],
        ),
        DocField(
          label: '少发请求',
          hint: 'env.$claudeTraffic：不发送遥测、错误报告等非必要请求',
          children: [
            _seg('少发请求', getText(settings, ['env', claudeTraffic]), const [
              ('', '不设'),
              ('1', '开'),
              ('0', '关'),
            ], (value) => _save(doc, ['env', claudeTraffic], value)),
          ],
        ),
      ];
    },
  );
}

/// 總覽「设置」那幾列與點進去的小頁面。
class ClaudePages extends SettingsPages {
  const ClaudePages();

  @override
  List<SettingsRow>? rows(ConfigDoc doc, Map<String, dynamic>? current) {
    final json = doc.json;
    if (json == null) return null;
    final rows = claudeSummary(json);
    return [
      (label: '连线', value: rows.connection, page: 'connection'),
      (label: '模型', value: rows.model, page: 'model'),
      (label: '权限', value: rows.permissions, page: 'permissions'),
      (label: '环境变量', value: rows.env, page: 'env'),
      (label: '其他', value: rows.other, page: 'other'),
    ];
  }

  // settings.json 是 JSON：讀不懂時點這一列修。
  @override
  String broken(ConfigDoc doc) => doc.file != null && doc.json == null ? '格式有误' : '';

  @override
  Map<String, Widget Function(PageProps props)> get pages => {
    'connection': (props) => ClaudeConnectionPage(doc: props.doc),
    'model': (props) => ClaudeModelPage(doc: props.doc),
    'permissions': (props) => ClaudePermissionsPage(doc: props.doc),
    'env': (props) => ClaudeEnvPage(doc: props.doc),
    'other': (props) => ClaudeOtherPage(doc: props.doc),
  };
}
