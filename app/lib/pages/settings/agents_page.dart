// 設定的「Agent」第一層（web/src/AgentSettings.tsx 的 AgentsPage、AgentRow）：一份 CLI 清單（每個 CLI 一列：圖示、名稱與
// 版本、可更新到哪一版，下面一行是登入狀態與用哪一組配置），清單最後是「添加 CLI」「检测本机的 Agent」。屬於最上面選
// 的那台伺服器。
// 點一個 CLI 打開它的總覽（agent_detail.dart）。改了設定、程序或配置之後還在用舊設定的執行中會話列在頂端（ReconnectPrompt），
// 按「重新连接」接著同一段對話用新的設定重開；正在工作的不打斷，做完這一輪才連。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/models.dart' show Session;
import '../../logic/agent_kinds.dart' show isShell;
import '../../logic/agent_launch.dart';
import '../../logic/agent_profiles.dart';
import '../../logic/title.dart' show displayTitle;
import '../../logic/backend_info.dart';
import '../../logic/settings_nav.dart' show agentLabel;
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/controls.dart';
import '../../ui/dashed_border.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import 'add_agent_sheet.dart';
import 'agent_detail.dart';
import 'agent_version.dart' show UpdateBadge;
import 'detect_agents_sheet.dart';
import 'parts.dart';
import 'settings.dart';

class AgentsPage extends StatefulWidget {
  const AgentsPage({super.key, this.initial});

  /// 一打開就推入的 CLI 與它的小頁（「claude/model」，手機上搜尋直達）。
  final String? initial;

  @override
  State<AgentsPage> createState() => _AgentsPageState();
}

class _AgentsPageState extends State<AgentsPage> {
  /// 比對過的是哪一台（本機是空字串）。
  String? _checked;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    if (initial == null) return;
    final [id, ...rest] = initial.split('/');
    final epoch = navEpochOf(context);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(openAgent(context, id, page: rest.firstOrNull, epoch: epoch));
    });
  }

  /// 打開設定 → Agent（或換到另一台伺服器的）：比對正在跑的會話啟動時的 CLI 程序檔，CLI 更新了的會話立即提示重新連接。
  /// 標出來的會話經事件連線送到頁面，這裡不必等結果。
  void _checkPrograms(SettingsController controller) {
    final server = controller.viewed ?? '';
    if (_checked == server || controller.scopedInfo?.can('agentPrograms') != true) return;
    _checked = server;
    unawaited(controller.scopedApi.post<Map<String, dynamic>>('/agents/programs').then((_) {}, onError: (_) {}));
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final info = controller.scopedInfo!;
    _checkPrograms(controller);
    final agents = info.agents.where((agent) => !isShell(agent.id)).toList();
    final api = controller.scopedApi;
    // 舊的後端不能改路徑：只列出找到的程序。
    if (!info.can('agentPaths')) {
      return SettingsSection(
        title: 'CLI 程序',
        children: [
          for (final agent in agents)
            FactRow(
              label: agentLabel(agent.id, agent.name),
              value: agent.available ? agent.executable : '未找到',
              mono: agent.available,
              missing: !agent.available,
            ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (info.can('agentLaunch')) const ReconnectPrompt(),
        SettingsSection(
          title: 'CLI',
          children: [
            for (final agent in agents)
              _AgentRow(
                key: ValueKey('${controller.viewed}:${agent.id}'),
                api: api,
                agent: agent,
                checks: info.can('agentChecks'),
                releases: info.can('agentRelease'),
                onOpen: () => openAgent(context, agent.id),
              ),
          ],
        ),
        if (info.can('agentLaunch'))
          Padding(
            padding: EdgeInsets.fromLTRB(
              (setX + 1) * cssPx(context),
              7 * cssPx(context),
              (setX + 1) * cssPx(context),
              0,
            ),
            child: Text(
              '程序与配置仅用于 Tap-Code 启动的会话，CLI 本身的设置继续生效；环境变量的值加密保存在执行机器上。更改后，新会话与恢复的会话使用新的配置，运行中的会话需重新连接才生效。',
              style: settingsNoteStyle(TapTheme.colorsOf(context)),
            ),
          ),
        // 添加與檢測是動作，與已接入的 CLI 分成兩張卡，清單裡只有 CLI 本身。
        if (info.can('agentAdd') || info.can('agentInstall')) ...[
          SizedBox(height: 22 * cssPx(context)),
          SettingsSection(
            title: '添加与检测',
            children: [
              if (info.can('agentAdd'))
                _AddRow(
                  icon: TapIcon.plus,
                  title: '添加 CLI',
                  note: 'Gemini CLI、OpenCode、Qwen Code…或任意命令',
                  onTap: () async {
                    final added = await showAddAgent(context);
                    if (added != null && context.mounted) unawaited(openAgent(context, added));
                  },
                ),
              if (info.can('agentInstall'))
                _AddRow(
                  icon: TapIcon.scanSearch,
                  title: '检测本机的 Agent',
                  note: '查找执行机器上已安装的 CLI 及其版本',
                  onTap: () async {
                    final picked = await showDetectAgents(context);
                    if (picked != null && context.mounted) unawaited(openAgent(context, picked));
                  },
                ),
            ],
          ),
        ],
      ],
    );
  }
}

/// 清單裡的一個 CLI（AgentRow）：圖示、名稱與版本，下面是登入狀態與用哪一組配置；點了打開它那一頁。
class _AgentRow extends StatefulWidget {
  const _AgentRow({
    super.key,
    required this.api,
    required this.agent,
    required this.checks,
    required this.releases,
    required this.onOpen,
  });

  final Api api;
  final AgentInfo agent;
  final bool checks;
  final bool releases;
  final VoidCallback onOpen;

  @override
  State<_AgentRow> createState() => _AgentRowState();
}

class _AgentRowState extends State<_AgentRow> {
  Map<String, dynamic>? _status;
  Map<String, dynamic>? _release;
  var _loading = false;

  String get _path => '/agents/${Uri.encodeComponent(widget.agent.id)}';

  @override
  void initState() {
    super.initState();
    if (widget.agent.available && widget.checks) {
      _loading = true;
      widget.api
          .get<Map<String, dynamic>>('$_path/status')
          .then(
            (status) {
              if (!mounted) return;
              setState(() {
                _status = status;
                _loading = false;
              });
            },
            onError: (_) {
              if (mounted) setState(() => _loading = false);
            },
          );
    }
    if (widget.agent.available && widget.releases) {
      widget.api.get<Map<String, dynamic>>('$_path/release').then((release) {
        if (!mounted) return;
        setState(() => _release = release);
        // 有新版本：設定第一層 Agent 那一類的摘要寫出來（AgentVersion.tsx 的 useAgentUpdates）。
        if (release['newer'] == true) {
          final controller = SettingsScope.read(context);
          final text = '${agentLabel(widget.agent.id, widget.agent.name)} ${release['latest']}';
          controller.note(() => controller.agentUpdates = {...?controller.agentUpdates, text}.toList());
        }
      }, onError: (_) {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final agent = widget.agent;
    final status = _status;
    final auth = status?['auth'] is Map ? (status!['auth'] as Map) : null;
    final version = status?['version'] as String?;
    // 版本寫在名稱旁邊，這一行只寫登入狀態。
    final state = agent.available ? (auth?['text'] as String? ?? '') : '执行机器上未找到';
    final profiles = agentProfiles(agent.json);
    final chosen = pickProfile(agent.json);
    final parts = [
      state,
      if (profiles.length > 1)
        '${profiles.length} 组配置，当前使用「${chosen?.name ?? '默认'}」'
      else if ((chosen?.endpoint ?? '').isNotEmpty)
        '连接至 ${chosen!.endpoint}',
    ].where((part) => part.isNotEmpty).toList();
    final line = parts.isEmpty ? '已检测到' : parts.join(' · ');
    final warn = (auth != null && auth['ok'] != true) || !agent.available;
    final name = agentLabel(agent.id, agent.name);
    final release = _release;
    return FocusTap(
      onTap: widget.onOpen,
      unit: k,
      ring: RingStyle.inside,
      child: Semantics(
        container: true,
        button: true,
        label: '$name 的设置',
        excludeSemantics: true,
        onTap: widget.onOpen,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onOpen,
          child: Container(
            constraints: const BoxConstraints(minHeight: 48 * 13 / 14),
            padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
            // 圖示、名稱與箭頭隔 16：`.setting-row` 的 gap 16 蓋過 `.agent-row` 的 12（網頁端量到的）。
            child: Row(
              spacing: 16 * k,
              children: [
                Container(
                  width: 34 * k,
                  height: 34 * k,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: c.panelBg,
                    border: Border.all(color: c.border, width: k),
                    borderRadius: BorderRadius.circular(9 * k),
                  ),
                  child: AgentIcon(agent.id, size: 20, name: agent.name),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // 名稱、版本與「可更新到」照基線對齊（`.agent-row strong`：flex、align-items: baseline、隔 6）：小標比
                      // 名稱的字低一點，這一行 20 高（只有名稱時 19.5）。
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        spacing: 6 * k,
                        children: [
                          Flexible(
                            child: Text(
                              name,
                              style: TapText.sans(13, height: 19.5, weight: FontWeight.w500, color: c.fg),
                            ),
                          ),
                          if (version != null)
                            Text(
                              'v$version',
                              style: TapText.sans(
                                10.6786,
                                height: 16.5518,
                                color: c.mutedFg,
                              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                            ),
                          if (release?['newer'] == true) UpdateBadge('可更新到 ${release!['latest']}'),
                        ],
                      ),
                      SizedBox(height: 4 * k),
                      if (_loading)
                        Row(
                          spacing: 4 * k,
                          children: [
                            Spinner(size: 11, color: c.mutedFg),
                            Text('正在检查…', style: agentRowNote(c.mutedFg)),
                          ],
                        )
                      else
                        Text(line, style: agentRowNote(warn ? c.warning : c.mutedFg)),
                    ],
                  ),
                ),
                Transform.translate(
                  offset: Offset(6 * k, 0),
                  child: Opacity(opacity: 0.7, child: TapIconView(TapIcon.chevronRight, size: 16, color: c.mutedFg)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 清單每一列名稱底下的說明（`.agent-row-text > small`）：`.setting-row small` 的 12×縮放、行高 1.55，跟名稱隔 4（gap 2 加
/// margin-top 2）。網頁端那條 `white-space: nowrap` 被 `.setting-row small` 的 `text-wrap: pretty` 蓋掉，放不下時換行
/// （「添加 CLI」的說明是兩行），這裡照樣換行、不截成「…」。
TextStyle agentRowNote(Color color) => TapText.sans(11.1429, height: 17.2714, color: color);

/// 「添加 CLI」「检测本机的 Agent」那兩列：虛線框的品牌色圖示、品牌色的名稱與一行說明。
class _AddRow extends StatelessWidget {
  const _AddRow({required this.icon, required this.title, required this.note, required this.onTap});

  final TapIcon icon;
  final String title;
  final String note;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: onTap,
      unit: k,
      ring: RingStyle.inside,
      child: Semantics(
        container: true,
        button: true,
        label: title,
        excludeSemantics: true,
        onTap: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 48 * 13 / 14),
            padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
            child: Row(
              spacing: 16 * k,
              children: [
                // 虛線框（`.agent-row-icon.is-add`：border-style dashed、沒有底色）。
                CustomPaint(
                  foregroundPainter: DashedBorder(c.border, k, 9 * k),
                  child: Container(
                    width: 34 * k,
                    height: 34 * k,
                    alignment: Alignment.center,
                    child: TapIconView(icon, size: 16, color: c.brand),
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TapText.sans(13, height: 19.5, weight: FontWeight.w500, color: c.brand),
                      ),
                      SizedBox(height: 4 * k),
                      Text(note, style: agentRowNote(c.mutedFg)),
                    ],
                  ),
                ),
                Transform.translate(
                  offset: Offset(6 * k, 0),
                  child: Opacity(opacity: 0.7, child: TapIconView(TapIcon.chevronRight, size: 16, color: c.mutedFg)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 頁面頂端（AgentSettings.tsx 的 ReconnectPrompt，`.reconnect-card`）：還在用舊設定的執行中會話，與它們這一刻的狀態。
/// 「重新连接」把它們全部排定——空著的一兩秒內就換，工作中的做完這一輪再換，只剩背景命令在跑的留給你在會話裡按。
/// 點一個會話打開它（設定收起）。
class ReconnectPrompt extends StatefulWidget {
  const ReconnectPrompt({super.key});

  @override
  State<ReconnectPrompt> createState() => _ReconnectPromptState();
}

class _ReconnectPromptState extends State<ReconnectPrompt> {
  var _busy = false;
  String? _error;

  Future<void> _all(Api api, Set<String> agents) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      for (final agent in agents) {
        await api.post<Map<String, dynamic>>('/agents/${Uri.encodeComponent(agent)}/reconnect');
      }
    } on Object catch (error) {
      _error = '$error';
    }
    if (mounted) setState(() => _busy = false);
  }

  void _open(SettingsController controller, Session session) {
    final close = SettingsLevel.of(context)?.onClose;
    if (close != null) {
      close();
    } else {
      Navigator.of(context).maybePop();
    }
    controller.onOpenSession?.call(session);
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final stale = staleSessions(controller.sessionsFor(controller.viewed));
    if (stale.isEmpty) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    // 還沒排定的（排定了、正在做的不必再按）。
    final waiting = [
      for (final session in stale)
        if (const {
          ReconnectPhase.ready,
          ReconnectPhase.working,
          ReconnectPhase.failed,
        }.contains(reconnectPhase(session)))
          session,
    ];
    final working = waiting.where((session) => reconnectPhase(session) == ReconnectPhase.working).length;
    final reason = switch (staleReason(stale)) {
      StaleReason.version => '旧版本',
      StaleReason.config => '旧的配置',
      StaleReason.both => '旧版本或旧的配置',
    };
    final canOpen = controller.onOpenSession != null;
    return Padding(
      padding: EdgeInsets.only(bottom: 22 * k),
      child: Semantics(
        container: true,
        label: '仍在使用旧配置的会话',
        explicitChildNodes: true,
        child: Container(
          padding: EdgeInsets.symmetric(vertical: 12 * k, horizontal: setX * k),
          decoration: BoxDecoration(
            color: mix(c.brandSoft, 0.70, c.bg),
            border: Border.all(color: mix(c.brand, 0.28, c.border), width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10 * k,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 10 * k,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: 2 * k),
                    child: TapIconView(TapIcon.rotateCw, size: 16 * k, color: c.brand),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 2 * k,
                      children: [
                        Text(
                          '${stale.length} 个会话仍在使用$reason',
                          style: TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: c.fg),
                        ),
                        Text(
                          '重新连接后生效：结束当前的 CLI，以新的版本与配置重新启动并继续同一段对话，对话不会丢失。正在工作的会话不会被打断，这一轮完成后才重新连接。',
                          style: TapText.sans(11.1429, height: 17.2714, color: c.fg2),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              Container(
                decoration: BoxDecoration(
                  color: c.bg,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd * k, k)),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final (index, session) in stale.indexed) ...[
                        if (index > 0) Container(height: k, color: c.border),
                        _StaleRow(
                          session: session,
                          agents: controller.scopedInfo?.agents ?? const [],
                          onTap: canOpen ? () => _open(controller, session) : null,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              if (_error != null) FormError(_error!),
              Row(
                spacing: 10 * k,
                children: [
                  Expanded(
                    child: Text(
                      waiting.isEmpty
                          ? '已全部排定，这一轮完成后重新连接'
                          : working > 0
                          ? '$working 个会话正在工作，将在这一轮完成后重新连接'
                          : '空闲的会话将立即重新连接',
                      style: TapText.sans(11.1429, height: 16.7143, color: c.fg2),
                    ),
                  ),
                  if (waiting.isNotEmpty)
                    TapButton(
                      label: '重新连接',
                      icon: TapIcon.rotateCw,
                      iconSize: 14,
                      small: true,
                      primary: true,
                      busy: _busy,
                      onPressed: _busy
                          ? null
                          : () => _all(controller.scopedApi, {for (final session in waiting) session.agent}),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 清單裡的一個會話（`.reconnect-list button`）：CLI 的圖示、標題、這一刻的狀態、箭頭。
class _StaleRow extends StatelessWidget {
  const _StaleRow({required this.session, required this.agents, required this.onTap});

  final Session session;
  final List<AgentInfo> agents;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final phase = reconnectPhase(session);
    final color = switch (phase) {
      ReconnectPhase.working || ReconnectPhase.pending || ReconnectPhase.running => c.brand,
      ReconnectPhase.held => mix(c.warning, 0.75, c.fg),
      ReconnectPhase.failed => c.destructive,
      _ => c.mutedFg,
    };
    final title = displayTitle(session);
    final state = reconnectStatus(session);
    final row = Container(
      constraints: BoxConstraints(minHeight: 40 * k),
      padding: EdgeInsets.symmetric(vertical: 6 * k, horizontal: 10 * k),
      child: LayoutBuilder(
        builder: (context, box) => Row(
          spacing: 8 * k,
          children: [
            AgentIcon(
              session.agent,
              size: 14 * k,
              name: agents.where((item) => item.id == session.agent).firstOrNull?.name,
            ),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(12.0714, height: 18.1071, color: c.fg),
              ),
            ),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: box.maxWidth * 0.55),
              child: Text(
                state,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(11.1429, height: 16.7143, color: color),
              ),
            ),
            if (onTap != null)
              Opacity(
                opacity: 0.7,
                child: TapIconView(TapIcon.chevronRight, size: 15 * k, color: c.mutedFg),
              ),
          ],
        ),
      ),
    );
    return FocusTap(
      onTap: onTap,
      unit: k,
      ring: RingStyle.inside,
      child: Semantics(
        container: true,
        button: true,
        enabled: onTap != null,
        label: '$title\n$state',
        onTap: onTap,
        excludeSemantics: true,
        child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: row),
      ),
    );
  }
}
