// 設定 → Agent → 某個 CLI 的「Tap-Code 的 hook」那一頁（web/src/AgentHooksPage.tsx）：一個 hook 一列（做什麼、要哪一版、
// Codex 信任了沒有、開關，改了就存），下面列出還沒套用現在設定的執行中會話，可以重新連接。資料與純函式在
// lib/logic/agent_hooks.dart；數字照網頁端量的（app/tool/spec/agent-sub2.mjs 的 claude-hooks、codex-hooks）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/models.dart' show Json, Session;
import '../../logic/agent_hooks.dart';
import '../../logic/agent_launch.dart';
import '../../logic/title.dart' show displayTitle;
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx, TapSwitch;
import '../../ui/icon.dart';
import 'agent_scope.dart';

String _message(Object failure) => failure is ApiError ? failure.message : '$failure';

class AgentHooksPage extends StatefulWidget {
  const AgentHooksPage({super.key, required this.scope});

  final AgentScope scope;

  @override
  State<AgentHooksPage> createState() => _AgentHooksPageState();
}

class _AgentHooksPageState extends State<AgentHooksPage> {
  AgentScope get scope => widget.scope;

  /// 還在讀（總覽沒讀到時這一頁再讀一次；讀完還是沒有就寫「读取失败」）。
  late var _loading = scope.hooks == null;

  /// 開關送出去了、還沒回來。
  var _saving = false;
  var _saved = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (_loading) unawaited(_load());
  }

  Future<void> _load() async {
    await scope.loadHooks();
    if (mounted) setState(() => _loading = false);
  }

  /// 開關一個 hook：之後新開、重新連接的會話照新的設定。後端回更新後的清單。
  Future<void> _toggle(AgentHook hook, bool enabled) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _saved = false;
      _error = null;
    });
    try {
      final next = await scope.api.put<Json>('${scope.path}/hooks/${Uri.encodeComponent(hook.id)}', {
        'enabled': enabled,
      });
      scope.setHooks(next);
      _saved = true;
    } on Object catch (failure) {
      _error = _message(failure);
    }
    if (mounted) setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: scope,
    builder: (context, _) {
      final k = cssPx(context);
      final data = scope.hooks;
      final cli = scope.cli;
      final name = scope.name;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Status(saving: _saving, saved: _saved, error: _error),
          SizedBox(height: 22 * k),
          if (data == null && _loading)
            const SettingsLoading()
          else if (data == null)
            Padding(
              padding: EdgeInsets.symmetric(horizontal: setX * k),
              child: const _Failed('读取失败'),
            )
          else ...[
            SettingsSection(
              note: cli == null || cli.hooksNote.isEmpty ? null : DocNote(cli.hooksNote),
              children: [
                for (final hook in hooksOf(data))
                  _HookRow(
                    key: ValueKey('hook:${hook.id}'),
                    hook: hook,
                    version: versionText(hook, hooksVersion(data), name),
                    trust: cli?.hooksTrust != null && hook.enabled && hook.trusted != null
                        ? (hook.trusted! ? '$name 已信任' : '尚未信任：下次启动时 $name 会询问，可以在对话页上直接信任')
                        : null,
                    onChanged: _saving ? null : (value) => _toggle(hook, value),
                  ),
              ],
            ),
            _DriftSection(scope: scope, hooks: hooksOf(data)),
          ],
        ],
      );
    },
  );
}

/// 頂上一行（`.save-status`）：平常灰字，存的時候轉圈，存好是綠字，存不進去是紅字。一直佔著這一行（至少 22 高）。
class _Status extends StatelessWidget {
  const _Status({required this.saving, required this.saved, required this.error});

  final bool saving;
  final bool saved;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final color = error != null
        ? c.destructive
        : saved
        ? c.success
        : c.mutedFg;
    final text = saving
        ? '正在保存…'
        : error != null
        ? '保存失败：$error'
        : saved
        ? '已保存，之后启动与重新连接的会话使用新的设置'
        : '更改自动保存，用于之后启动与重新连接的会话';
    return Semantics(
      liveRegion: true,
      child: Container(
        constraints: BoxConstraints(minHeight: 22 * k),
        padding: EdgeInsets.symmetric(horizontal: (setX + 1) * k),
        alignment: Alignment.centerLeft,
        child: Row(
          spacing: 6 * k,
          children: [
            if (saving) Spinner(size: 13 * k, color: color),
            Flexible(
              child: Text(text, style: TapText.sans(11.6071, height: 17.4107, color: color)),
            ),
          ],
        ),
      ),
    );
  }
}

/// 讀不到、重新連接失敗的原因（`.agent-note.is-failed`）：危險紅、12.5×縮放、行高 1.5。
class _Failed extends StatelessWidget {
  const _Failed(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      liveRegion: true,
      child: Text.rich(
        TextSpan(
          children: [
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: Padding(
                padding: EdgeInsets.only(right: 6 * k),
                child: TapIconView(TapIcon.circleAlert, size: 14 * k, color: c.destructive),
              ),
            ),
            TextSpan(text: text),
          ],
        ),
        style: TapText.sans(11.6071, height: 17.4107, color: c.destructive),
      ),
    );
  }
}

/// 一個 hook（`label.setting-row.hook-row`）：名稱與事件（等寬、灰）、用途、關掉之後的結果、要哪一版、信任了沒有；右邊
/// 開關，整列都能點。上下 8、左右 14，小字之間隔 2。
class _HookRow extends StatelessWidget {
  const _HookRow({super.key, required this.hook, required this.version, required this.trust, required this.onChanged});

  final AgentHook hook;
  final String version;
  final String? trust;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final change = onChanged;
    Widget small(String text, [Color? color]) => Padding(
      padding: EdgeInsets.only(top: 2 * k),
      child: Text(text, style: TapText.sans(11.1429, height: 17.2714, color: color ?? c.mutedFg)),
    );
    final notes = [
      hook.purpose,
      if (!hook.enabled) hook.without,
      if (version.isNotEmpty) version,
      ?trust,
    ].where((text) => text.isNotEmpty).join('\n');
    return Semantics(
      container: true,
      toggled: hook.enabled,
      enabled: change != null,
      label: hook.title,
      hint: notes,
      onTap: change == null ? null : () => change(!hook.enabled),
      excludeSemantics: true,
      child: DocPressable(
        onTap: change == null ? null : () => change(!hook.enabled),
        enabled: change != null,
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
          child: Row(
            spacing: 16 * k,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.end,
                      spacing: 8 * k,
                      runSpacing: 2 * k,
                      children: [
                        Text(hook.title, style: TapText.sans(13, height: 19.5, color: c.fg)),
                        Padding(
                          padding: EdgeInsets.only(bottom: 0.5 * k),
                          child: Text(hook.event, style: TapText.mono(10.6786, height: 16.0179, color: c.mutedFg)),
                        ),
                      ],
                    ),
                    if (hook.purpose.isNotEmpty) small(hook.purpose),
                    if (!hook.enabled && hook.without.isNotEmpty) small(hook.without),
                    if (version.isNotEmpty) small(version, hook.supported == false ? c.warning : null),
                    if (trust != null) small(trust!, hook.trusted == true ? c.success : null),
                  ],
                ),
              ),
              TapSwitch(on: hook.enabled, enabled: change != null),
            ],
          ),
        ),
      ),
    );
  }
}

/// 執行中、還沒套用現在設定的會話：一個一列，寫少了或多了哪幾個，「重新连接」。
class _DriftSection extends StatefulWidget {
  const _DriftSection({required this.scope, required this.hooks});

  final AgentScope scope;
  final List<AgentHook> hooks;

  @override
  State<_DriftSection> createState() => _DriftSectionState();
}

class _DriftSectionState extends State<_DriftSection> {
  /// 正在送重新連接的那一個會話。
  String? _pending;
  String? _error;

  Future<void> _reconnect(Session session) async {
    setState(() {
      _pending = session.id;
      _error = null;
    });
    try {
      await widget.scope.api.post<Json>('/sessions/${Uri.encodeComponent(session.id)}/reconnect');
    } on Object catch (failure) {
      _error = _message(failure);
    }
    if (mounted) setState(() => _pending = null);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final rows = [
      for (final session in hookSessions(widget.scope.sessions, widget.scope.id))
        (session: session, drift: hookDrift(session.hooks, widget.hooks)),
    ].where((row) => row.drift.missing.isNotEmpty || row.drift.extra.isNotEmpty).toList();
    if (rows.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.only(top: 22 * k),
      child: SettingsSection(
        title: '运行中的会话',
        note: const DocNote('hook 只在启动时加上：重新连接后使用当前的设置，对话接着进行；正在工作的会话在这一轮做完后再重新连接。'),
        children: [
          for (final row in rows)
            Builder(
              key: ValueKey('drift:${row.session.id}'),
              builder: (context) {
                final phase = reconnectPhase(row.session);
                final scheduled =
                    phase == ReconnectPhase.pending || phase == ReconnectPhase.running || phase == ReconnectPhase.held;
                final busy = _pending == row.session.id;
                final detail = [
                  if (row.drift.missing.isNotEmpty) '尚未加上：${row.drift.missing.map((hook) => hook.title).join('、')}',
                  if (row.drift.extra.isNotEmpty) '仍在使用已关闭的：${row.drift.extra.map((hook) => hook.title).join('、')}',
                ].join('；');
                return Padding(
                  padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
                  child: Row(
                    spacing: 16 * k,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 2 * k,
                          children: [
                            Text(displayTitle(row.session), style: TapText.sans(13, height: 19.5, color: c.fg)),
                            Text(detail, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
                          ],
                        ),
                      ),
                      TapButton(
                        label: scheduled ? '已排定' : '重新连接',
                        small: true,
                        spin: busy,
                        icon: busy ? TapIcon.loaderCircle : null,
                        iconSize: 13 * k,
                        onPressed: scheduled || busy ? null : () => _reconnect(row.session),
                      ),
                    ],
                  ),
                );
              },
            ),
          if (_error != null)
            Padding(padding: EdgeInsets.fromLTRB(setX * k, 10 * k, setX * k, 10 * k), child: _Failed(_error!)),
        ],
      ),
    );
  }
}
