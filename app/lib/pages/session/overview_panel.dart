// 狀態列「整体状况」點開的一體式雙刻度零跳動浮層：
// 頂部統一標題列（品牌圓點 + CLI 額度 + 說明圖示 + 右側「N 个工作中」膠囊），
// 主體為各時間窗雙刻度進度條（用量填色 + 垂直時間進度游標 `|`）與固定單行底部狀態列（重置前用不完／預計用完＋已花費），
// 底部為貼邊扁平動作列（「查询重置次数」「用量统计」）。
// 數字與速度一直照 widget.windows（由事件串流推送），GET /quota 只補花費；每組時間窗底部固定單行高度，推送與 /quota 返回後都不跳動。
import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import '../../api/models.dart';
import '../../cli/index.dart' show cliOf;
import '../../logic/limits.dart';
import '../../logic/status_overview.dart' show workCounts;
import '../../logic/title.dart' show displayTitle;
import '../../logic/usage.dart';
import '../../plugins/host.dart' show cpaQuotaPlugin;
import '../../state/cpa_quota.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/drop_menu.dart' show LevelHead;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/info_tip.dart';
import '../../ui/key_focus.dart';
import '../../ui/level_motion.dart';
import '../../ui/metric_cards.dart';
import '../../ui/status_popover.dart';
import '../../ui/ui_scale.dart';
import 'composer.dart' show agentName;
import 'cpa_pool_card.dart';
import 'limit_resets.dart';

/// 比這更舊的數字標出是什麼時候的。
const _staleMs = 30 * 60000;

class OverviewPanel extends StatefulWidget {
  const OverviewPanel({
    super.key,
    required this.space,
    required this.agent,
    required this.limits,
    required this.windows,
    required this.sessions,
    required this.costUsd,
    required this.onSelect,
    required this.onUsage,
    this.now,
  });

  final ServerSpace space;

  /// 這個會話的 CLI（只列它自己的額度）；終端與加進來的 CLI 是 null，列各 CLI 伺服器記著的。
  final String? agent;

  /// 這個會話的額度：伺服器記著的，加上它自己回報、伺服器還沒有的。
  final List<Limit> limits;
  final List<Pace> windows;
  final List<Session> sessions;
  final double? costUsd;
  final ValueChanged<String> onSelect;
  final VoidCallback onUsage;

  /// 現在的時刻（還有多久重置、到期日寫「今天」還是幾月幾號）；測試固定，平常照這台裝置的時鐘。
  final DateTime Function()? now;

  @override
  State<OverviewPanel> createState() => _OverviewPanelState();
}

class _OverviewPanelState extends State<OverviewPanel> {
  /// 後端算的速度與花費：數字與速度一直照事件推來的 widget.windows（跟百分比是同一刻的，首幀就有，不會撐高跳動），
  /// GET /quota 讀到的只補花費。
  List<Pace>? get _paces {
    final paces = withSpent(widget.windows, _loaded);
    return paces.isEmpty ? null : paces;
  }

  /// 上一次 GET /quota 的結果。
  List<Pace> _loaded = const [];
  var _loading = false, _again = false;

  /// 花費隨用量變動：百分比或時間窗變了就再讀一次。同時只讀一次，讀取期間又變了的，讀完再補一次。
  void _load() {
    if (_loading) {
      _again = true;
      return;
    }
    _loading = true;
    widget.space.api
        .get<Map<String, dynamic>>('/quota')
        .then((json) {
          final paces = pacesOf(json['windows']);
          if (mounted && !listEquals(_loaded, paces)) setState(() => _loaded = paces);
        })
        .catchError((Object _) {})
        .whenComplete(() {
          _loading = false;
          if (_again && mounted) {
            _again = false;
            _load();
          }
        });
  }

  /// 第二層「重置次数」是哪個 CLI 的；null 是第一層。左上「‹ 整体状况」回到第一層；小框收起再打開也回到第一層。
  String? _resets;

  CpaQuotaStore? _cpa;

  void _syncCpa() {
    final agent = widget.agent;
    final want = cpaQuotaPlugin.value && agent != null;
    if (!want) {
      _cpa?.removeListener(_cpaChanged);
      _cpa = null;
      return;
    }
    final next = cpaQuotaStoreOf(widget.space.api, agent);
    if (!identical(_cpa, next)) {
      _cpa?.removeListener(_cpaChanged);
      _cpa = next..addListener(_cpaChanged);
    }
    unawaited(_cpa!.load());
  }

  void _cpaChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    cpaQuotaPlugin.addListener(_onPluginToggle);
    _syncCpa();
    _load();
  }

  @override
  void didUpdateWidget(OverviewPanel old) {
    super.didUpdateWidget(old);
    if (old.agent != widget.agent || !identical(old.space, widget.space)) {
      _syncCpa();
    }
    List<(String, String, double, int?)> used(List<Pace> windows) => [
      for (final window in windows) (window.agent, window.kind, window.usedPercent, window.resetsAt),
    ];
    if (!identical(old.space, widget.space)) _loaded = const [];
    if (!identical(old.space, widget.space) || !listEquals(used(old.windows), used(widget.windows))) _load();
  }

  void _onPluginToggle() {
    _syncCpa();
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    cpaQuotaPlugin.removeListener(_onPluginToggle);
    _cpa?.removeListener(_cpaChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final resets = _resets;
    final k = cssPx(context);
    // 換層的過場（小框的高度平滑變化、內容滑入），見 ui/level_motion.dart。
    return LevelMotion(
      level: resets ?? '',
      depth: resets == null ? 0 : 1,
      child: resets == null
          ? _first(context)
          : Padding(
              padding: EdgeInsets.all(6 * k),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  LevelHead(
                    back: '整体状况',
                    title: '${agentName(resets)} 重置次数',
                    onBack: () => setState(() => _resets = null),
                  ),
                  // 額度、速度與重置次數問會話所屬的那台（CLI 登入的帳號是那台的）。
                  ResetsPanel(agent: resets, api: widget.space.api, now: widget.now),
                ],
              ),
            ),
    );
  }

  /// 第一層：統一標題列、待處理會話、各 CLI 雙刻度額度區、貼邊動作列。
  Widget _first(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final counts = workCounts(widget.sessions);
    final agent = widget.agent;
    final windows = widget.windows;
    // CLI 的會話只列它自己的額度，用它自己回報的那一份；沒有自己額度的會話列各 CLI 伺服器記著的。
    final agents = [
      for (final name in agent != null ? [agent] : {for (final window in windows) window.agent})
        if ((name == agent && widget.limits.isNotEmpty) || windows.any((window) => window.agent == name)) name,
    ];
    final cost = widget.costUsd;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final hPad = (touch ? 12 : 14) * k;
    final clock = widget.now?.call() ?? DateTime.now();

    List<Limit> limitsFor(String name) => name == agent && widget.limits.isNotEmpty
        ? widget.limits
        : [
            for (final window in windows)
              if (window.agent == name) window,
          ];

    final workingBadge = counts.working > 0
        ? MetricPill(text: '${counts.working} 个工作中', tone: MetricTone.neutral, compact: true)
        : null;

    Widget buildHeaderFor(String name, {Widget? trailing, bool first = true}) {
      final displayName = agentName(name);
      final cli = cliOf(name);
      final items = limitsFor(name);
      final hasSpent = items.any(
        (limit) => _paces?.where((w) => w.agent == name && w.kind == limit.kind).firstOrNull?.spentUsd != null,
      );
      final tip = InfoTip(
        label: '额度的数据从哪来',
        text: '数字来自 $displayName 最新的回报。${hasSpent ? '花费按本机记录与 API 标价估算。' : ''}${cli?.notes.limits ?? ''}',
      );
      if (first) {
        return InfoTipAnchor(
          child: PopUnifiedHeader(dotColor: c.brand, title: '$displayName 额度', info: tip, trailing: trailing),
        );
      }
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const PopDivider(),
          InfoTipAnchor(
            child: PopUnifiedHeader(dotColor: c.brand, title: '$displayName 额度', info: tip, divider: false),
          ),
        ],
      );
    }

    final resetAgents = [
      for (final name in agents)
        if (cliOf(name)?.limitResets ?? false) name,
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (agents.isNotEmpty)
          buildHeaderFor(agents.first, trailing: workingBadge)
        else
          PopUnifiedHeader(title: '整体状况', trailing: workingBadge),
        if (counts.waiting.isNotEmpty) ...[
          Padding(
            padding: EdgeInsets.symmetric(horizontal: (touch ? 6 : 8) * k, vertical: 6 * k),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 2 * k,
              children: [
                for (final session in counts.waiting)
                  _WaitRow(session: session, onTap: () => widget.onSelect(session.id)),
              ],
            ),
          ),
          if (agents.isNotEmpty) const PopDivider(),
        ],
        for (final (index, name) in agents.indexed) ...[
          if (index > 0) buildHeaderFor(name, first: false),
          _LimitsBody(agent: name, limits: limitsFor(name), paces: _paces, clock: clock),
        ],
        if (cpaQuotaPlugin.value && _cpa != null && (_cpa!.snapshot?.active ?? false)) ...[
          if (agents.isNotEmpty) const PopDivider(),
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 10 * k, hPad, 10 * k),
            child: CpaPoolCard(store: _cpa!, compact: true, now: widget.now),
          ),
        ],
        for (final (index, name) in resetAgents.indexed)
          PopAction(
            flush: true,
            icon: TapIcon.rotateCcw,
            label: resetAgents.length > 1 ? '查询 ${agentName(name)} 重置次数' : '查询重置次数',
            first: index == 0,
            more: true,
            onTap: () => setState(() => _resets = name),
          ),
        PopAction(
          flush: true,
          icon: TapIcon.chartColumn,
          label: '用量统计',
          first: resetAgents.isEmpty,
          more: true,
          onTap: widget.onUsage,
          trailing: cost == null ? null : '今天 ${formatUsd(cost)}',
        ),
      ],
    );
  }
}

/// 在等你的一個會話（`.overview-wait`）：「等你」（提醒色）、標題（放不下截掉）、右邊 14 的箭頭。
class _WaitRow extends StatelessWidget {
  const _WaitRow({required this.session, required this.onTap});

  final Session session;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final title = displayTitle(session);
    final k = cssPx(context);
    return FocusTap(
      onTap: onTap,
      unit: k,
      child: Semantics(
        button: true,
        label: '等你 $title',
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: 32 * k),
            padding: EdgeInsets.symmetric(horizontal: 6 * k),
            child: Row(
              spacing: 8 * k,
              children: [
                const MetricPill(text: '等你', tone: MetricTone.warning, compact: true),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.6071, height: 17.4, weight: FontWeight.w500, color: c.fg),
                  ),
                ),
                TapIconView(TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 單一 CLI 的雙刻度額度區塊（無內層框中框）：各時間窗固定三行結構，徹底保證首幀與更新後高度不變。
class _LimitsBody extends StatelessWidget {
  const _LimitsBody({required this.agent, required this.limits, required this.paces, required this.clock});

  final String agent;
  final List<Limit> limits;
  final List<Pace>? paces;
  final DateTime clock;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final now = clock.millisecondsSinceEpoch;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final hPad = (touch ? 12 : 14) * k;
    final vPad = (touch ? 10 : 12) * k;
    final warn = mix(c.warning, 0.75, c.fg);
    final titleStyle = TapText.sans(touch ? 11.4 : 11.8, height: 16.5, weight: FontWeight.w500, color: c.fg);
    final metaStyle = TapText.sans(
      touch ? 10.4 : 10.7,
      height: 15.5,
      color: c.mutedFg,
    ).copyWith(fontFeatures: metricTabular);

    Pace? windowOf(Limit limit) =>
        paces?.where((window) => window.agent == agent && window.kind == limit.kind).firstOrNull;

    final groups = groupByLimitKind(
      limits,
      kindOf: (limit) => limit.kind,
      windowMinutesOf: (limit) => limit.windowMinutes,
    );

    Widget buildLimitBlock(Limit limit, {required bool grouped}) {
      final paceWin = windowOf(limit);
      final used = limit.usedPercent.round();
      final high = used >= 80;
      final resetsAt = limit.resetsAt;
      final timeShare = limitTimeShare(limit, now, pace: paceWin);
      final title = limitWindowTitle(limit, grouped: grouped);
      final resetPart = resetsAt != null && resetsAt != 0
          ? (limit.reset ? '已重置' : resetText(resetsAt, now))
          : (limit.usedPercent >= 100 ? '重置时间未知' : '');

      // 第 3 行左側狀態（固定單行，永不增減行數）：優先採用後端 pace 結論，缺席時以雙刻度比較給出一致的首幀文案。
      final ({Color? dot, String text, Color color}) bottomLeft = () {
        if (limit.reset) {
          return (dot: null, text: '已重置，尚无新的数据', color: c.mutedFg);
        }
        if (limit.usedPercent >= 100) {
          return (dot: c.warning, text: '已用完', color: warn);
        }
        final pace = paceText(paceWin, now);
        if (pace != null) {
          if (pace.warn) {
            return (dot: c.warning, text: pace.text, color: warn);
          }
          return (dot: c.success, text: '低于时间进度（重置前用不完）', color: c.success);
        }
        if (timeShare != null) {
          if (limit.usedPercent <= timeShare * 100 + 0.5) {
            return (dot: c.success, text: '低于时间进度（重置前用不完）', color: c.success);
          }
          return (dot: c.warning, text: '高于时间进度', color: warn);
        }
        if (limit.at != null && now - limit.at! > _staleMs) {
          return (dot: null, text: '${timeAgo(limit.at!, now)}的数据', color: c.mutedFg);
        }
        return (dot: null, text: '按最新回报统计', color: c.mutedFg);
      }();

      // 第 3 行右側（等寬數字）：已花費金額優先，其次為重置時刻。
      final String? bottomRight = () {
        if (limit.reset) return null;
        final spent = paceWin?.spentUsd;
        if (spent != null) {
          return '已花费 ${formatUsd(spent)}${(paceWin?.spentPartial ?? false) ? '+' : ''}';
        }
        if (resetsAt != null && resetsAt != 0) {
          return resetClock(resetsAt, clock);
        }
        return null;
      }();

      return Padding(
        padding: EdgeInsets.symmetric(horizontal: hPad, vertical: vPad),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: (touch ? 6 : 7) * k,
          children: [
            Row(
              spacing: 8 * k,
              children: [
                Expanded(
                  child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: titleStyle),
                ),
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: '$used%',
                        style: TapText.sans(
                          touch ? 11.4 : 11.8,
                          height: 16.5,
                          weight: FontWeight.w600,
                          color: high ? warn : c.fg,
                        ).copyWith(fontFeatures: metricTabular),
                      ),
                      if (resetPart.isNotEmpty)
                        TextSpan(
                          text: ' · $resetPart',
                          style: TapText.sans(
                            touch ? 10.6 : 11.0,
                            height: 16.5,
                            color: c.mutedFg,
                          ).copyWith(fontFeatures: metricTabular),
                        ),
                    ],
                  ),
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
            SegmentedBar(
              segments: [BarSegment(key: limit.kind, value: limit.usedPercent, color: high ? c.warning : c.brand)],
              total: 100,
              height: touch ? 6.0 : 6.5,
              markerRatio: timeShare,
              reserveMarkerSpace: true,
              semanticsLabel: '$title 已用 $used%',
            ),
            Row(
              spacing: 8 * k,
              children: [
                Expanded(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 5 * k,
                    children: [
                      if (bottomLeft.dot != null)
                        Container(
                          width: 5.5 * k,
                          height: 5.5 * k,
                          decoration: BoxDecoration(color: bottomLeft.dot, shape: BoxShape.circle),
                        ),
                      Flexible(
                        child: Text(
                          bottomLeft.text,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: metaStyle.copyWith(color: bottomLeft.color),
                        ),
                      ),
                    ],
                  ),
                ),
                if (bottomRight != null) Text(bottomRight, maxLines: 1, softWrap: false, style: metaStyle),
              ],
            ),
          ],
        ),
      );
    }

    final children = <Widget>[];
    var needDivider = false;
    for (final group in groups) {
      if (needDivider) children.add(const PopDivider());
      if (group.title != null) {
        children.add(
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 10 * k, hPad, 0),
            child: Text(
              group.title!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(11.0, height: 15.5, weight: FontWeight.w600, color: c.mutedFg),
            ),
          ),
        );
      }
      for (final (index, limit) in group.items.indexed) {
        if (index > 0) children.add(const PopDivider());
        children.add(buildLimitBlock(limit, grouped: group.title != null));
      }
      needDivider = true;
    }

    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
  }
}
