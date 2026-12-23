// 右側欄的「详情」：頂部會話狀態頭卡片，接著「会话信息」置頂、其下為「用量与上下文」（details_usage.dart）。
// 改動、檔案、進度等分別由各自獨立分頁承擔，不再重複佔用詳情頁版面。每一段可收起並記於裝置偏好。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/widgets.dart';

import '../../api/models.dart';
import '../../cli/agy_auto_mode.dart' show AgyAutoStatus;
import '../../cli/index.dart' show cliOf;
import '../../cli/pages.dart' show rulesPagesOf;
import '../../cli/session.dart' show OptionOverride;
import '../../logic/agent_kinds.dart' show hasTranscript, resumes;
import '../../logic/agent_profiles.dart' show agentProfiles, pickProfile;
import '../../logic/context_detail.dart' show contextDetailFor;
import '../../logic/details.dart';
import '../../logic/files.dart' show SessionFiles;
import '../../logic/format.dart' show SessionState, stateLabels;
import '../../logic/git.dart';
import '../../logic/inspector.dart';
import '../../logic/limits.dart' show Pace, agentLimits, currentLimits, limitsOf, mergeLimits;
import '../../logic/session_actions.dart' show resumeCommand;
import '../../logic/title.dart' show displayTitle;
import '../../logic/transcript.dart';
import '../../logic/usage.dart' show formatTokens, formatUsd, timeAgo, totalTokens;
import '../../plugins/host.dart' show cpaQuotaPlugin;
import '../../state/cpa_quota.dart';
import '../../state/prefs.dart';
import '../../state/session_settings.dart';
import '../../state/session_usage.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/controls.dart' show TapTextButton, TouchHitPad, mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/glyph.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart';
import 'composer.dart' show agentName;
import 'details_usage.dart';
import 'status_row.dart' show freshStatusLine;

/// 收起了哪幾段（只記收起的，沒記過的都是打開的）；沒有偏好可存時只記在記憶體裡。
final _memoryFolded = <String>{};

class DetailsPanel extends StatefulWidget {
  const DetailsPanel({
    super.key,
    required this.session,
    required this.timeline,
    required this.git,
    required this.outputs,
    required this.onChanges,
    required this.onFile,
    this.projectPath,
    this.sheet = true,
    this.space,
    this.statusLine,
    this.agyAutoStatus,
    this.windows = const [],
    this.working = false,
    this.more = false,
    this.onJump,
    this.onManage,
    this.onGit,
    this.prefs,
    this.overrides = const OptionOverride(),
    this.sessionContextWindow,
    this.models,
  });

  /// 輸入卡上剛改、CLI 還沒回報的設定（模型、思考强度、审批模式）：先照它寫，紀錄更新後以紀錄為準。
  final OptionOverride overrides;

  /// 單會話自訂上下文上限（覆蓋預設與原生視窗大小）。
  final int? sessionContextWindow;

  /// 該 CLI 的模型目錄（無即時視窗大小時提供模型預設上下文上限）。
  final AgentModels? models;

  /// 讀這個會話的用量（花費、tokens、按模型）；沒有時（測試）這一塊不畫。
  final ServerSpace? space;

  /// CLI 交給 statusLine 的資料（模型、上下文、額度…），比紀錄即時。
  final Json? statusLine;

  /// Antigravity Auto 模式最近一次向後端查得的可用性與實際模式。
  final AgyAutoStatus? agyAutoStatus;

  /// 伺服器記著的額度時間窗（事件連線的 quota）。
  final List<Pace> windows;

  /// CLI 正在工作：最後一輪還沒有收尾列時是進行中。
  final bool working;

  /// 還有更早的紀錄沒讀進來。
  final bool more;

  /// 跳到對話裡的那一輪（長條圖、讀出列的「定位」）。
  final ValueChanged<String>? onJump;

  /// 打開「管理会话」的某一頁（profile、permissions、files）；沒給時那兩列只寫現在的值。
  final ValueChanged<String>? onManage;

  /// 跳到右側欄「Git」分頁（點擊分支列直達）；不是 git 倉庫時為 null。
  final VoidCallback? onGit;
  final Prefs? prefs;

  final Session session;
  final Timeline? timeline;
  final GitStatus? git;

  /// 保留欄位以相容既有呼叫點。
  final SessionFiles? outputs;
  final String? projectPath;
  final bool sheet;
  final ValueChanged<String?> onChanges;
  final ValueChanged<FileTarget> onFile;

  @override
  State<DetailsPanel> createState() => _DetailsPanelState();
}

class _DetailsPanelState extends State<DetailsPanel> {
  SessionUsageFeed? _usage;
  SessionSettingsState? _settings;
  CpaQuotaStore? _cpa;

  /// 用量與「本会话允许」只在有對話紀錄的 CLI 讀。
  bool get _metered => hasTranscript(widget.session.agent);

  void _syncCpa() {
    final space = widget.space;
    final want = space != null && cpaQuotaPlugin.value;
    if (!want) {
      _cpa?.removeListener(_changed);
      _cpa = null;
      return;
    }
    final next = cpaQuotaStoreOf(space.api, widget.session.agent);
    if (!identical(_cpa, next)) {
      _cpa?.removeListener(_changed);
      _cpa = next..addListener(_changed);
    }
    unawaited(_cpa!.load());
  }

  void _onPluginToggle() {
    _syncCpa();
    _changed();
  }

  @override
  void initState() {
    super.initState();
    cpaQuotaPlugin.addListener(_onPluginToggle);
    _syncCpa();
    final space = widget.space;
    if (space != null && _metered) {
      _usage = SessionUsageFeed(space, widget.session.id)..addListener(_changed);
      if (widget.onManage != null) {
        _settings = SessionSettingsState(space.api, widget.session.id)..addListener(_changed);
      }
    }
  }

  @override
  void dispose() {
    cpaQuotaPlugin.removeListener(_onPluginToggle);
    _cpa?.removeListener(_changed);
    _usage?.dispose();
    _settings?.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Set<String> get _folded => widget.prefs?.detailsFolded ?? _memoryFolded;

  void _toggle(String id) {
    final next = {..._folded};
    if (!next.remove(id)) next.add(id);
    setState(() {
      if (widget.prefs case final prefs?) {
        prefs.detailsFolded = next;
      } else {
        _memoryFolded
          ..clear()
          ..addAll(next);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final now = clock.now().millisecondsSinceEpoch;
    final session = widget.session;
    final timeline = widget.timeline;
    final items = timeline?.items ?? const <Item>[];
    final git = widget.git;
    final status = timeline?.status;
    final fresh = freshStatusLine(widget.statusLine, now);
    final cli = cliOf(session.agent);
    // 與輸入卡下方的選項列同一套規則（logic/details.dart 的 cliSettings）：輸入卡上剛改、CLI 還沒回報的優先，再來是一小時內
    // 的 statusLine，最後是對話紀錄。
    final (:model, :effort, :fast, :mode) = cliSettings(
      widget.statusLine,
      status,
      overrides: widget.overrides,
      now: now,
      modeName: (id) => cli?.modeLabel(id) ?? id,
      agent: session.agent,
      agyAutoStatus: widget.agyAutoStatus,
      awaitBackendCheck:
          session.agent == 'agy' && session.status == 'running' && widget.space?.capabilities['agentAutoMode'] == true,
    );
    // 速度：紀錄寫了就照它（Codex 每一輪寫 service_tier）；只在快速時才寫的 CLI（Claude Code）沒寫就是標準。
    final speed = fast || status?.speed != null || ((cli?.reportsSpeed ?? false) && model != null);
    // 用量与上下文。
    final usage = _usage?.report;
    final turns = turnSeries(items, working: widget.working);
    final summary = summarizeTurns(turns);
    final tools = toolStats(items);
    final edits = editTotals(items);
    // 過期的 statusLine 仍沿用它的視窗大小（同一個模型時），用量照紀錄。
    final ctxDetail = contextDetailFor(
      line: fresh,
      status: status,
      staleLine: widget.statusLine,
      sessionContextWindow: widget.sessionContextWindow ?? session.contextWindow,
      models: widget.models,
    );
    final meters = meterList(
      ctxDetail,
      currentLimits(mergeLimits(limitsOf(fresh, status), agentLimits(widget.windows, session.agent)), now),
      now,
    );
    final models = usage == null ? const <ModelShare>[] : modelShares(usage.byModel);
    final tokens = usage == null ? 0 : totalTokens(usage.total);
    final cost = usage?.total.costUsd;
    final contextMeter = meters.where((meter) => meter.key == 'context').firstOrNull;
    final cpaActive = cpaQuotaPlugin.value && (_cpa?.snapshot?.active ?? false);
    final stats = UsageBlocks.shown(
      usage: usage,
      turns: turns,
      meters: meters,
      models: models,
      tools: tools,
      files: edits.files,
      hasCpa: cpaActive,
    );
    final props = <Widget>[
      if (model != null) _Prop(icon: TapIcon.cpu, label: '模型', value: model, pill: MetricTone.neutral),
      if ((effort ?? '').isNotEmpty)
        _Prop(
          icon: TapIcon.brain,
          label: '思考强度',
          value: (effortLabels[effort] ?? '').isNotEmpty ? effortLabels[effort]! : effort!,
          pill: MetricTone.neutral,
        ),
      if (speed)
        _Prop(
          icon: TapIcon.zap,
          label: '速度',
          value: fast ? 'Fast' : 'Standard',
          pill: fast ? MetricTone.brand : MetricTone.neutral,
        ),
      if ((mode ?? '').isNotEmpty)
        _Prop(icon: TapIcon.shieldCheck, label: '审批模式', value: mode!, pill: MetricTone.neutral),
      if ((widget.projectPath ?? '').isNotEmpty)
        _Prop(icon: TapIcon.folder, label: '项目路径', value: widget.projectPath!, copy: widget.projectPath, path: true),
      if (git?.repo == true && git?.branch != null)
        _Prop(
          icon: TapIcon.gitBranch,
          label: '分支',
          value: git!.branch!,
          extra: [if (git.ahead > 0) '领先 ${git.ahead}', if (git.behind > 0) '落后 ${git.behind}'],
          onTap: widget.onGit,
          hint: '查看 Git 历史与分支',
        ),
      if (git?.repo == true && git!.files.isNotEmpty)
        _Prop(
          icon: TapIcon.fileDiff,
          label: '未提交改动',
          value: '${git.files.length}${git.truncated ? '+' : ''} 个文件',
          onTap: () => widget.onChanges(null),
          hint: '查看工作区改动',
        ),
      ?_profileProp(session),
      ?_settingsProp(session),
      _Prop(icon: TapIcon.calendarClock, label: '开始于', value: dayTime(session.createdAt, now)),
      if (session.status == 'running')
        _Prop(
          icon: TapIcon.timer,
          label: '运行时长',
          value: duration(now - session.createdAt < 0 ? 0 : now - session.createdAt),
        ),
      if (session.activity?.lastOutputAt case final at?)
        _Prop(icon: TapIcon.activity, label: '最后活动', value: timeAgo(at, now)),
      if ((session.agentSessionId ?? '').isNotEmpty)
        _Prop(
          icon: TapIcon.hash,
          label: '会话 ID',
          value: shortId(session.agentSessionId!),
          copy: session.agentSessionId,
        ),
      // 在自己的終端裡接著這段對話的命令（跟「管理会话」同一個）：點了複製。
      if (resumeCommand(session) case final command?)
        _Prop(icon: TapIcon.squareTerminal, label: '恢复命令', value: command, copy: command, mono: true),
    ];
    final bottom = widget.sheet ? MediaQuery.viewPaddingOf(context).bottom : 0.0;
    Widget fold(String id, String title, Object? meta, List<Widget> children, {bool first = false}) => _Fold(
      title: title,
      meta: meta,
      open: !_folded.contains(id),
      first: first,
      onToggle: () => _toggle(id),
      children: children,
    );
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(16 * k, 12 * k, 16 * k, bottom > 24 ? bottom : 24 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Head(session: session, model: model, now: now),
          SizedBox(height: 8 * k),
          fold('info', '会话信息', null, [
            BentoCard(
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 2 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (index, prop) in props.indexed) ...[
                    if (index > 0) Container(height: 0.75 * k, color: c.border.withValues(alpha: 0.65)),
                    prop,
                  ],
                ],
              ),
            ),
          ], first: true),
          if (stats)
            fold(
              'usage',
              '用量与上下文',
              [
                cost != null
                    ? formatUsd(cost)
                    : tokens > 0
                    ? '${formatTokens(tokens)} tokens'
                    : '',
                contextMeter != null ? '上下文 ${contextMeter.percent}%' : '',
              ].where((part) => part.isNotEmpty).join(' · '),
              [
                UsageBlocks(
                  usage: usage,
                  turns: turns,
                  summary: summary,
                  more: widget.more,
                  meters: meters,
                  contextDetail: ctxDetail,
                  cpaStore: cpaActive ? _cpa : null,
                  models: models,
                  tools: tools,
                  edits: edits,
                  onJump: widget.onJump ?? (_) {},
                  onChanges: () => widget.onChanges(null),
                ),
              ],
            ),
        ],
      ),
    );
  }

  /// 這個會話用的是設定 → Agent 的哪一組配置（只有一組時不寫）。有好幾組、會話還在跑時可以換：點了打開「管理会话 → 配置」。
  Widget? _profileProp(Session session) {
    final agent = widget.space?.agents.where((item) => item['id'] == session.agent).firstOrNull;
    final list = agentProfiles(agent);
    if (list.isEmpty) return null;
    final current = pickProfile(agent, session.profile);
    final onManage = widget.onManage;
    final switchable = onManage != null && list.length > 1 && session.status == 'running' && resumes(session.agent);
    final name = current?.name ?? '默认';
    return _Prop(
      icon: TapIcon.layers,
      label: '配置',
      value: switchable ? '$name · 换' : name,
      link: switchable ? () => onManage('profile') : null,
      hint: '换一组配置（设置不一样的会重新连接）',
    );
  }

  /// 會話等級的權限與設定（本会话允许的、這個專案的規則與設定檔）：有本會話允許過的規則時寫出幾條；有「权限」頁的 CLI
  /// 打開「权限」，其他的打開專案裡的設定檔。
  Widget? _settingsProp(Session session) {
    final onManage = widget.onManage;
    if (!_metered || onManage == null) return null;
    final granted = _settings?.data?.granted.length ?? 0;
    final rules = rulesPagesOf(session.agent) != null;
    return _Prop(
      icon: TapIcon.slidersHorizontal,
      label: '权限与设置',
      value: granted > 0 ? '本会话允许 $granted 条 · 管理' : '管理',
      link: () => onManage(rules ? 'permissions' : 'files'),
      hint: '这个会话与这个项目的权限规则、设置文件（跟全局的分开）',
    );
  }
}

/// 頂部會話狀態頭（Bento 卡片）：左側圓角 CLI 圖示框，右側標題（超過兩行可點擊展開完整名稱）、模型微膠囊與目前狀態。
class _Head extends StatefulWidget {
  const _Head({required this.session, required this.model, required this.now});

  final Session session;
  final String? model;
  final int now;

  @override
  State<_Head> createState() => _HeadState();
}

class _HeadState extends State<_Head> {
  var _expanded = false;

  @override
  void didUpdateWidget(_Head old) {
    super.didUpdateWidget(old);
    if (old.session.id != widget.session.id) _expanded = false;
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final session = widget.session;
    final status = headStatus(session, widget.now);
    final title = displayTitle(session);
    final titleStyle = TapText.sans(13.4643, height: 18.85, weight: FontWeight.w600, color: c.fg);
    Color lab(Color a, double share, Color b) => mix(a, share, b, space: MixSpace.oklab);
    final (statusBg, statusFg) = status.tone == 'attention'
        ? (lab(c.warning, dark ? 0.20 : 0.13, c.surface), lab(c.warning, dark ? 0.85 : 0.72, c.fg))
        : status.glyph == SessionState.exited || status.glyph == SessionState.interrupted
        ? (c.muted, c.mutedFg)
        : (lab(c.brand, dark ? 0.18 : 0.11, c.surface), lab(c.brand, dark ? 0.85 : 0.82, c.fg));
    return BentoCard(
      padding: EdgeInsets.all(11 * k),
      clip: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10 * k,
        children: [
          Container(
            width: 34 * k,
            height: 34 * k,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: c.bg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            ),
            child: AgentIcon(session.agent, size: 18 * k),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6 * k,
              children: [
                LayoutBuilder(
                  builder: (context, box) {
                    final painter = TextPainter(
                      text: TextSpan(text: title, style: titleStyle),
                      textDirection: TextDirection.ltr,
                      textScaler: MediaQuery.textScalerOf(context),
                      maxLines: 2,
                    )..layout(maxWidth: box.maxWidth);
                    final overflows = painter.didExceedMaxLines;
                    painter.dispose();
                    if (!overflows && !_expanded) {
                      return Semantics(header: true, child: Text(title, style: titleStyle));
                    }
                    void toggle() => setState(() => _expanded = !_expanded);
                    return FocusTap(
                      onTap: toggle,
                      radius: TapSizes.radiusXs * k,
                      unit: k,
                      child: Semantics(
                        header: true,
                        button: true,
                        expanded: _expanded,
                        label: '$title，${_expanded ? '收起完整标题' : '展开完整标题'}',
                        onTap: toggle,
                        excludeSemantics: true,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: toggle,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                title,
                                maxLines: _expanded ? null : 2,
                                overflow: _expanded ? TextOverflow.visible : TextOverflow.ellipsis,
                                style: titleStyle,
                              ),
                              SizedBox(height: 2 * k),
                              Text(
                                _expanded ? '收起' : '展开完整标题',
                                style: TapText.sans(10.6786, height: 15, weight: FontWeight.w500, color: c.brand),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
                Wrap(
                  spacing: 6 * k,
                  runSpacing: 4 * k,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Container(
                      padding: EdgeInsets.symmetric(horizontal: 6.5 * k, vertical: 2 * k),
                      decoration: BoxDecoration(color: statusBg, borderRadius: BorderRadius.circular(10 * k)),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 5 * k,
                        children: [
                          Padding(
                            padding: EdgeInsets.only(top: 3.5 * k),
                            child: Semantics(
                              label: stateLabels[status.glyph],
                              child: StateGlyph(GlyphState.values.byName(status.glyph.name)),
                            ),
                          ),
                          Flexible(
                            child: Text(
                              status.text,
                              maxLines: 2,
                              softWrap: true,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(10.2143, height: 14.5, weight: FontWeight.w500, color: statusFg),
                            ),
                          ),
                        ],
                      ),
                    ),
                    MetricPill(text: widget.model ?? agentName(session.agent), compact: true),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 一段可以收起的區塊（`.details-fold`）：標題列整列可點，左邊箭頭與名稱，右邊是收起時也看得到的摘要。
class _Fold extends StatelessWidget {
  const _Fold({
    required this.title,
    required this.meta,
    required this.open,
    required this.onToggle,
    required this.children,
    this.first = false,
  });

  final String title;

  /// 右邊的摘要：字或元件。
  final Object? meta;
  final bool open;
  final VoidCallback onToggle;
  final List<Widget> children;
  final bool first;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg);
    final meta = this.meta;
    return Container(
      decoration: first
          ? null
          : BoxDecoration(
              border: Border(
                top: BorderSide(color: c.border, width: 1 * k),
              ),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FocusTap(
            onTap: onToggle,
            child: Semantics(
              container: true,
              button: true,
              expanded: open,
              label: meta is String ? '$title，$meta' : title,
              onTap: onToggle,
              excludeSemantics: true,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onToggle,
                child: SizedBox(
                  height: 36,
                  child: Row(
                    children: [
                      Transform.translate(
                        offset: Offset(-3 * k, 0),
                        child: AnimatedRotation(
                          turns: open ? 0.25 : 0,
                          duration: TapMotion.fast,
                          child: TapIconView(TapIcon.chevronRight, size: 14 * k, stroke: 2, color: c.mutedFg),
                        ),
                      ),
                      SizedBox(width: 3 * k),
                      Text(title, style: style),
                      SizedBox(width: 8 * k),
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: meta is String
                              ? Text(meta, maxLines: 1, overflow: TextOverflow.ellipsis, style: style)
                              : meta is Widget
                              ? meta
                              : const SizedBox.shrink(),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (open)
            Padding(
              padding: EdgeInsets.only(bottom: 14 * k),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
            ),
        ],
      ),
    );
  }
}

/// 屬性清單的一列（`.details-prop`）：左邊淡色的圖示與標籤（84×縮放寬），右邊是值（可選微膠囊呈現）；可以複製的值點了就複製。
class _Prop extends StatefulWidget {
  const _Prop({
    required this.icon,
    required this.label,
    required this.value,
    this.copy,
    this.path = false,
    this.mono = false,
    this.extra = const [],
    this.link,
    this.onTap,
    this.hint,
    this.pill,
  });

  /// 值是一段命令（`.details-prop code`）：等寬字、12（觸控縮放後 11.1429）。
  final bool mono;

  /// 值是一顆文字按鈕（`.text-button.details-settings`）：點了打開「管理会话」的那一頁。
  final VoidCallback? link;

  /// 整組值（含額外膠囊）可點擊直達（例如跳到「Git」或「改动」分頁）。
  final VoidCallback? onTap;

  /// 按鈕的說明（無障礙；網頁端的 title）。
  final String? hint;
  final TapIcon icon;
  final String label;
  final String value;

  /// 點了複製的內容。
  final String? copy;

  /// 是路徑：放不下時從前面一段一段省略。
  final bool path;
  final List<String> extra;

  /// 給值包上微膠囊徽章的色調。
  final MetricTone? pill;

  @override
  State<_Prop> createState() => _PropState();
}

class _PropState extends State<_Prop> {
  var _copied = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = widget.mono
        ? TapText.mono(11.1429, height: 16.7143, color: c.fg)
        : TapText.sans(12.0714, height: 18.1, color: c.fg);
    final copy = widget.copy;
    Widget value = widget.path
        ? LayoutBuilder(
            builder: (context, box) {
              // 放不下時從前面一段一段省略，留下最接近的那幾層。
              for (final candidate in pathCandidates(widget.value)) {
                final painter = TextPainter(
                  text: TextSpan(text: candidate, style: style),
                  textDirection: TextDirection.ltr,
                  maxLines: 1,
                )..layout();
                final fits = painter.width <= box.maxWidth - (copy == null ? 0 : 20 * k);
                painter.dispose();
                if (fits) return Text(candidate, maxLines: 1, style: style);
              }
              return Text(
                pathCandidates(widget.value).last,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style,
              );
            },
          )
        : widget.pill != null
        ? Align(
            alignment: Alignment.centerLeft,
            child: MetricPill(text: widget.value, tone: widget.pill!, mono: widget.mono),
          )
        : Text(widget.value, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    if (widget.extra.isNotEmpty) {
      value = Row(
        children: [
          Flexible(child: value),
          for (final text in widget.extra) ...[
            SizedBox(width: 6 * k),
            MetricPill(
              text: text,
              tone: text.startsWith('领先') ? MetricTone.success : MetricTone.warning,
              compact: true,
            ),
          ],
        ],
      );
    }
    if (widget.link case final link?) {
      value = Align(
        alignment: Alignment.centerLeft,
        child: Semantics(
          container: true,
          button: true,
          label: widget.value,
          hint: widget.hint,
          onTap: link,
          excludeSemantics: true,
          child: TapTextButton(label: widget.value, size: 12.0714, onPressed: link),
        ),
      );
    }
    if (widget.onTap case final onTap?) {
      value = TouchHitPad(
        minHeight: 36,
        child: FocusTap(
          onTap: onTap,
          radius: TapSizes.radiusXs * 6 / 5 * k,
          unit: k,
          child: Semantics(
            container: true,
            button: true,
            label: [widget.value, ...widget.extra].join('，'),
            hint: widget.hint,
            onTap: onTap,
            excludeSemantics: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: Row(
                children: [
                  Expanded(child: value),
                  SizedBox(width: 4 * k),
                  TapIconView(TapIcon.chevronRight, size: 13 * k, color: c.mutedFg),
                ],
              ),
            ),
          ),
        ),
      );
    }
    if (copy != null) {
      value = FocusTap(
        onTap: _copy,
        radius: TapSizes.radiusXs * 6 / 5 * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          label: _copied ? '已复制' : '复制 $copy',
          onTap: _copy,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _copy,
            child: Row(
              children: [
                Flexible(child: value),
                SizedBox(width: 6 * k),
                TapIconView(
                  _copied ? TapIcon.check : TapIcon.copy,
                  size: 13 * k,
                  color: _copied ? c.success : c.mutedFg.withValues(alpha: 0.7),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 30 * 13 / 14),
      child: Row(
        children: [
          SizedBox(
            width: 84 * 13 / 14,
            child: Row(
              children: [
                Opacity(
                  opacity: 0.85,
                  child: TapIconView(widget.icon, size: 14 * k, color: c.mutedFg),
                ),
                SizedBox(width: 8 * k),
                Flexible(
                  child: Text(
                    widget.label,
                    maxLines: 1,
                    softWrap: false,
                    style: TapText.sans(11.6071, height: 17.4, color: c.mutedFg),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(width: 8 * k),
          Expanded(child: value),
        ],
      ),
    );
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.copy!));
    if (!mounted) return;
    setState(() => _copied = true);
    Future.delayed(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
  }
}
