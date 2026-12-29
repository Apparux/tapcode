// 團隊「面板」：統籌頁的分頁之一，取代對話捲動區，輸入卡保留；依主題拆成四個分頁以保持介面清晰。
// 由上到下是：固定在上方、不隨內容捲動的一排（左邊分頁概览、质量、效率与资源、成员，右邊
// 時間範圍、更新時間與刷新鈕，各分頁共用）→ 可捲動的這一頁的區塊。每頁的區塊少而大，一個區塊只回答一個問題；窗內沒有資料的區塊不畫，整頁都沒有時寫一行說明。
// 內容最寬 960、左右各 18；主區（扣掉邊距）窄於 760 時兩欄的列改一欄。
//
// 每個區塊是一個小元件、只吃自己那一段資料，各放在自己的 part 檔：
// - team_dashboard_progress.dart：`_Headline`、`_Progress`、`_OpenTasks`（概览）；
// - team_dashboard_quality.dart：`_VerifyTrend`、`_Reviews`、`_Flaky`（质量）；
// - team_dashboard_efficiency.dart、team_dashboard_usage.dart：`_Durations`、`_VerifyTurnaround`、`_Resources`、`_Usage`、
//   `_Quota`（效率与资源；相近的合在同一個區塊，見 [DashboardPart]）；
// - team_dashboard_members.dart：`_Members`（成员）。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/models.dart' show CliState;
import '../../logic/chart_scale.dart' show niceCeiling;
import '../../logic/limits.dart' show Limit, limitTimeShare, resetText;
import '../../logic/team.dart' show TeamPendingParts, TeamSummary, TeamVerifyReport, vacationGroupSemanticsLabel;
import '../../logic/team_dashboard.dart';
import '../../logic/team_dashboard_blocks.dart';
import '../../logic/team_dashboard_overview.dart';
import '../../logic/team_pill.dart' show TeamBatchPhase;
import '../../logic/team_session.dart' show LeaderTab;
import '../../logic/usage.dart' show formatTokens, formatUsd;
import '../../state/team_dashboard.dart';
import '../../state/team_dashboard_usage.dart';
import '../../theme/theme.dart';
import '../../ui/charts/bar_list.dart';
import '../../ui/charts/chart_legend.dart';
import '../../ui/charts/chart_palette.dart';
import '../../ui/charts/chart_table.dart';
import '../../ui/charts/column_chart.dart';
import '../../ui/charts/line_chart.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx, Disclosure, UnderlineTabs;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/menu_focus.dart' show FocusRing;
import '../../ui/metric_cards.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/option_menu.dart' show ChipLook, OptionItem, OptionMenu;
import '../../ui/segmented_switch.dart';
import '../../ui/toast.dart' show showToast;
import '../../ui/ui_scale.dart';
import '../session/inspector_parts.dart' show InspIconButton;
import '../usage_sheet.dart' show UsageSection;
import 'team_lead.dart' show TeamLeadScope;
import 'team_member_avatar.dart';
import 'team_tap.dart';

part 'team_dashboard_efficiency.dart';
part 'team_dashboard_members.dart';
part 'team_dashboard_progress.dart';
part 'team_dashboard_quality.dart';
part 'team_dashboard_usage.dart';

/// 面板內容最寬多少、左右留多少（3.2）。
const double _maxWidth = 960;
const double _sidePad = 18;

/// 兩欄的列在主區窄於這個寬度時改一欄（3.2：右側欄打開時）。
const double dashboardPairBreak = 760;

/// 面板的版面資訊：區塊照它決定一欄或兩欄、手機的寫法。
class DashboardLayout extends InheritedWidget {
  const DashboardLayout({super.key, required this.width, required this.phone, required super.child});

  /// 內容寬（不含左右邊距）。
  final double width;

  /// 手機（觸控、窄）：成員改一人一張小卡，分頁一排可以橫向捲動。
  final bool phone;

  bool get pair => width >= dashboardPairBreak;

  static DashboardLayout of(BuildContext context) {
    final found = context.dependOnInheritedWidgetOfExactType<DashboardLayout>();
    assert(found != null, 'DashboardLayout 只在面板裡用');
    return found!;
  }

  @override
  bool updateShouldNotify(DashboardLayout oldWidget) => width != oldWidget.width || phone != oldWidget.phone;
}

class TeamDashboardView extends StatefulWidget {
  const TeamDashboardView({
    super.key,
    required this.controller,
    required this.pending,
    this.pendingParts,
    this.team,
    this.verify,
    this.onOpenTask,
    this.onOpenPending,
    this.onOpenMember,
    this.onRetryTask,
    this.memberCli,
    this.usageController,
    this.scroll,
    this.memberName,
    this.visible = true,
    this.statsOnly = false,
  });

  final TeamDashboardController controller;

  /// 「待处理」（1.1.4）：由頁面用與狀態列同一個函式算好傳入，彙總接口不回這一項。
  final int pending;

  /// 「需要处理」的來源分項（`TeamLead.pendingParts`）：審批照任務或成員歸、統籌自己的待處理。沒給時全部歸不了類，
  /// 寫成「其他待处理」。
  final TeamPendingParts? pendingParts;

  /// 來自推送的最新團隊摘要（含成員即時 `activity`、`progress`、`agent` 與 `openBatches`）；沒給時概览退回不顯示即時步驟。
  final TeamSummary? team;

  /// 與團隊工作膠囊共用的驗證清單，用於計算當前整合批次的驗證階段。
  final TeamVerifyReport? verify;

  /// 「需要处理」「进行中」的「查看」：換到「团队动态」並定位到該任務的卡片（taskId）。
  final ValueChanged<String>? onOpenTask;

  /// 統籌自己的待處理與歸不了類的差額（不在面板的任務清單裡）：走狀態列「N 待处理」同一個入口（`TeamLead.showPending`）。
  final VoidCallback? onOpenPending;

  /// 成員表點成員名：跳到該成員最新的卡片（sessionId）。
  final ValueChanged<String>? onOpenMember;

  /// 「需要处理」中已暫停任務的行內快捷重試（taskId）；沒給時走 [onOpenTask] 前往查看與恢復。
  final ValueChanged<String>? onRetryTask;

  /// 成員會話這一刻的 CLI 狀態（照會話 ID 查會話清單）：成員表的狀態欄照它寫「正在重新连接」。
  final CliState? Function(String sessionId)? memberCli;

  /// 可選的 Token 與花費控制器；沒給時由本頁自行管理（不跟著 `lastSeq` 重讀）。
  final TeamDashboardUsageController? usageController;

  /// 面板在不在畫面上（切到其他分頁時藏起而不拆掉）：不在時停止讀取與輪詢，用量也不觸發掃描。
  final bool visible;

  /// 面板自己的捲動位置（離開統籌頁之前保留）；沒給時自己建一份。
  final ScrollController? scroll;

  /// 成員的名稱（`assignee` 是會話 ID）：頁面照團隊的成員找；找不到時再照已解析的面板成員表，都沒有時寫「—」。
  final String? Function(String sessionId)? memberName;

  /// 三頁制「统计」分頁模式：收起與「需求」分頁重複的「概览」，只保留「质量」「效率与资源」「成员」，並統一採用切換條樣式。
  final bool statsOnly;

  @override
  State<TeamDashboardView> createState() => _TeamDashboardViewState();
}

class _TeamDashboardViewState extends State<TeamDashboardView> {
  ScrollController? _ownScroll;
  ScrollController get _scroll => widget.scroll ?? (_ownScroll ??= ScrollController());

  /// 概覽展開狀態（保留在面板 State，切分頁與切回對話時保留，直到離開團隊頁或切換團隊才重置）。
  final _expandedRequirements = <String>{};
  final _expandedCrossBatches = <String>{};
  final _expandedBatchTasks = <String>{};
  bool _completedExpanded = false;
  bool _unclassifiedExpanded = false;
  bool _runningExpanded = false;
  bool _needsExpanded = false;

  /// 「成员」分頁狀態快篩（與概覽頂部「实时脉搏条」聯動）。
  DashboardMemberFilter _memberFilter = DashboardMemberFilter.all;

  /// 本地展開／篩選狀態版本號，供面板區塊快取判斷是否需重建。
  int _localRev = 0;

  /// 快取上一次產出的頁首與內容區塊樹：當捲動、高度變化、節流窗內的推送或無關父層重建發生時直接沿用，
  /// 讓 Flutter 短路整棵子樹（零 build、零 layout、零重繪）。
  Object? _renderKey;
  Widget? _cachedHeader;
  Widget? _cachedBody;

  /// 「效率与资源」頂部速覽條與錨點跳轉定位鍵。
  final _effDurationsKey = GlobalKey();
  final _effResourcesKey = GlobalKey();
  final _effSpendKey = GlobalKey();

  /// 手機下拉刷新防抖時刻與 Android ClampingScrollPhysics 累積過捲量。
  int _lastPullRefreshMs = 0;
  double _pullOverscroll = 0;

  /// 面板與用量兩個控制器合在一起聽（不在每次重畫時新建）；控制器換掉時重建。
  Listenable? _listen;
  Listenable get _listenable => _listen ??= Listenable.merge([widget.controller, _usage]);

  /// Token 與花費（2.3）：獨立讀取，不跟隨主面板的 `lastSeq` 推送重讀；只在面板第一次可見時才讀。
  TeamDashboardUsageController? _ownUsage;
  TeamDashboardUsageController get _usage => widget.usageController ?? _ownUsage!;
  bool _usageActivated = false;

  /// 照 `data` 快取品質、效率與成員解析結果，避免每次重畫或跨區塊重複解析同一份 JSON。
  TeamDashboard? _parsedFor;
  DashboardQuality _parsedQuality = const DashboardQuality();
  DashboardEfficiency _parsedEfficiency = const DashboardEfficiency();
  List<DashboardMember> _parsedMembers = const [];
  Map<String, String> _parsedMemberNames = const {};

  /// 成員即時步驟的節流快照（同任務內連續推送最多每 800ms 重繪一次，避免高頻推送造成過度重繪）。
  TeamSummary? _liveTeam;
  int _lastLiveAt = 0;
  Timer? _liveThrottle;
  static const _liveThrottleMs = 800;

  bool _teamStructureChanged(TeamSummary? a, TeamSummary? b) {
    if (a == null || b == null) return a != b;
    if (a.id != b.id || a.members.length != b.members.length || a.openBatches.length != b.openBatches.length) {
      return true;
    }
    for (var i = 0; i < a.members.length; i++) {
      final ma = a.members[i];
      final mb = b.members[i];
      if (ma.sessionId != mb.sessionId || ma.taskId != mb.taskId || ma.liveState != mb.liveState) return true;
    }
    for (var i = 0; i < a.openBatches.length; i++) {
      final ba = a.openBatches[i];
      final bb = b.openBatches[i];
      if (ba.id != bb.id || ba.status != bb.status || ba.updatedAt != bb.updatedAt) return true;
    }
    return false;
  }

  void _syncLiveTeam({bool immediate = false}) {
    final incoming = widget.team;
    if (immediate || incoming == null || _teamStructureChanged(_liveTeam, incoming)) {
      _liveThrottle?.cancel();
      _liveThrottle = null;
      _liveTeam = incoming;
      _lastLiveAt = clock.now().millisecondsSinceEpoch;
      return;
    }
    if (!widget.visible) {
      _liveThrottle?.cancel();
      _liveThrottle = null;
      return;
    }
    if (identical(_liveTeam, incoming)) return;
    final now = clock.now().millisecondsSinceEpoch;
    final elapsed = now - _lastLiveAt;
    if (elapsed >= _liveThrottleMs) {
      _liveThrottle?.cancel();
      _liveThrottle = null;
      _liveTeam = incoming;
      _lastLiveAt = now;
      return;
    }
    _liveThrottle ??= Timer(Duration(milliseconds: _liveThrottleMs - elapsed), () {
      _liveThrottle = null;
      if (!mounted || !widget.visible) return;
      setState(() {
        _liveTeam = widget.team;
        _lastLiveAt = clock.now().millisecondsSinceEpoch;
      });
    });
  }

  /// 產生 `memberCli` 查詢結果的輕量指紋，避免 `SessionScreen` 每次重建傳入新閉包導致面板無謂重建。
  String _cliFingerprint() {
    final lookup = widget.memberCli;
    if (lookup == null) return '';
    final seen = <String>{};
    final buf = StringBuffer();
    void add(String id) {
      if (id.isEmpty || !seen.add(id)) return;
      final cli = lookup(id);
      if (cli == null) return;
      buf
        ..write(id)
        ..write(':')
        ..write(cli.state)
        ..write(':')
        ..write(cli.prompt ?? '')
        ..write(':')
        ..write(cli.reconnecting?.attempt ?? 0)
        ..write('/')
        ..write(cli.reconnecting?.max ?? 0)
        ..write('|');
    }

    if (_liveTeam case final team?) {
      for (final m in team.members) {
        add(m.sessionId);
      }
    }
    for (final m in _parsedMembers) {
      add(m.sessionId);
    }
    return buf.toString();
  }

  /// 將 `TeamPendingParts` 轉為穩定值指紋（父層每次重建皆會建立新 record 實例）。
  String _pendingPartsFingerprint(TeamPendingParts? parts) {
    if (parts == null) return '';
    final buf = StringBuffer()..write(parts.leader);
    if (parts.approvals.isNotEmpty) {
      buf.write('|a:');
      final keys = parts.approvals.keys.toList()..sort();
      for (final k in keys) {
        buf
          ..write(k)
          ..write('=')
          ..write(parts.approvals[k])
          ..write(',');
      }
    }
    if (parts.members.isNotEmpty) {
      buf.write('|m:');
      final keys = parts.members.keys.toList()..sort();
      for (final k in keys) {
        buf
          ..write(k)
          ..write('=')
          ..write(parts.members[k])
          ..write(',');
      }
    }
    return buf.toString();
  }

  void _ensureParsed(TeamDashboard data) {
    if (identical(_parsedFor, data)) return;
    _parsedFor = data;
    _parsedQuality = DashboardQuality.fromJson(data.quality);
    _parsedEfficiency = DashboardEfficiency.fromJson(data.efficiency);
    _parsedMembers = [for (final item in data.members) DashboardMember.fromJson(item)];
    _parsedMemberNames = {
      for (final member in _parsedMembers)
        if (member.sessionId.isNotEmpty && member.displayName.isNotEmpty) member.sessionId: member.displayName,
    };
  }

  void _ensureOwnUsage() {
    if (widget.usageController != null) return;
    _ownUsage = TeamDashboardUsageController(
      api: widget.controller.api,
      teamId: widget.controller.teamId,
      tz: widget.controller.tz,
      initialRange: widget.controller.range,
    );
  }

  void _syncUsageRange() {
    if (!widget.visible) {
      // 面板藏起時只記下時間窗，不觸發掃描請求；回到畫面時再讀。
      _usage.setRange(widget.controller.range, fetch: false);
      return;
    }
    if (!_usageActivated) return;
    _usage.setRange(widget.controller.range);
  }

  /// 首次可見時啟用用量載入（只發一次請求，防止 `setVisible(true)` 同步通知觸發重複呼叫）。
  void _activateUsage() {
    if (!widget.visible || _usageActivated) return;
    _usageActivated = true;
    _usage.setRange(widget.controller.range, fetch: false);
    unawaited(_usage.load());
  }

  /// 由藏起切回可見時同步時間窗並重讀（5 分鐘內已有該窗快取時 `_usage.load()` 直接命中不發請求）。
  void _resumeUsage() {
    if (!widget.visible) return;
    if (!_usageActivated) {
      _activateUsage();
      return;
    }
    _usage.setRange(widget.controller.range, fetch: false);
    unawaited(_usage.load());
  }

  @override
  void initState() {
    super.initState();
    _syncLiveTeam(immediate: true);
    _ensureOwnUsage();
    widget.controller.addListener(_syncUsageRange);
    widget.controller.setVisibleFor(this, widget.visible);
    if (widget.visible) _activateUsage();
  }

  @override
  void didUpdateWidget(TeamDashboardView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.visible) {
      _liveThrottle?.cancel();
      _liveThrottle = null;
    } else if (!oldWidget.visible) {
      _syncLiveTeam(immediate: true);
    } else if (oldWidget.team != widget.team) {
      _syncLiveTeam();
    }
    final swapped = oldWidget.controller != widget.controller || oldWidget.usageController != widget.usageController;
    if (oldWidget.controller.teamId != widget.controller.teamId) {
      _expandedRequirements.clear();
      _expandedCrossBatches.clear();
      _expandedBatchTasks.clear();
      _completedExpanded = false;
      _unclassifiedExpanded = false;
      _runningExpanded = false;
      _needsExpanded = false;
      _memberFilter = DashboardMemberFilter.all;
      _pullOverscroll = 0;
      _localRev++;
      _renderKey = null;
    }
    if (swapped) {
      _listen = null;
      oldWidget.controller.removeListener(_syncUsageRange);
      if (oldWidget.controller != widget.controller) oldWidget.controller.clearVisibleFor(this);
      _ownUsage?.dispose();
      _ownUsage = null;
      _usageActivated = false;
      _ensureOwnUsage();
      widget.controller.addListener(_syncUsageRange);
    }
    widget.controller.setVisibleFor(this, widget.visible);
    if (widget.visible) {
      if (swapped) {
        _activateUsage();
      } else if (!oldWidget.visible) {
        _resumeUsage();
      }
    }
  }

  @override
  void dispose() {
    _liveThrottle?.cancel();
    widget.controller.removeListener(_syncUsageRange);
    widget.controller.clearVisibleFor(this);
    _ownUsage?.dispose();
    _ownScroll?.dispose();
    super.dispose();
  }

  /// 換分頁：照統籌頁的記法記在控制器，回到頁頂（分頁固定在捲動區外）。
  void _selectTab(DashboardTab tab) {
    widget.controller.setTab(tab);
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _openMembersWithFilter(DashboardMemberFilter filter) {
    setState(() {
      _memberFilter = filter;
      _localRev++;
    });
    _selectTab(DashboardTab.members);
  }

  void _jumpToSection(GlobalKey key) {
    final target = key.currentContext;
    if (target == null) return;
    unawaited(
      Scrollable.ensureVisible(
        target,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        alignment: 0.04,
      ),
    );
  }

  bool _handlePullRefresh(ScrollNotification notification, bool phone) {
    if (!phone) return false;
    if (notification.metrics.axis != Axis.vertical) return false;
    if (notification is ScrollStartNotification || notification is ScrollEndNotification) {
      _pullOverscroll = 0;
      return false;
    }
    if (widget.controller.loading) {
      _pullOverscroll = 0;
      return false;
    }
    var pulled = false;
    if (notification is OverscrollNotification) {
      // Android 預設 ClampingScrollPhysics 會在頂部連續發出多個小幅負過捲，累積到門檻即觸發刷新。
      if (notification.overscroll < 0 && notification.metrics.pixels <= 0) {
        _pullOverscroll += -notification.overscroll;
        if (_pullOverscroll >= 48) {
          _pullOverscroll = 0;
          pulled = true;
        }
      } else {
        _pullOverscroll = 0;
      }
    } else if (notification is ScrollUpdateNotification) {
      if (notification.metrics.pixels < -56) {
        _pullOverscroll = 0;
        pulled = true;
      } else if (notification.metrics.pixels > 0) {
        _pullOverscroll = 0;
      }
    }
    if (!pulled) return false;
    final now = clock.now().millisecondsSinceEpoch;
    if (now - _lastPullRefreshMs < 1500) return false;
    _lastPullRefreshMs = now;
    unawaited(widget.controller.load());
    return false;
  }

  /// 計算概覽與分頁列共用的待處理分項與總數（與狀態列同一套算法）。
  ({
    List<OpenTask> open,
    List<OpenTask> needs,
    List<OpenTask> running,
    int leader,
    Map<String, int> pendingMembers,
    int other,
    int pending,
  })
  _computePending(DashboardProgress progress) {
    final parts = widget.pendingParts;
    final open = sortOpenTasks([
      for (final task in progress.open) task.withApprovals(parts?.approvals[task.taskId] ?? 0),
    ]);
    // 「需要处理」另外排序：嚴重卡住 → 等你批准 → 非嚴重卡住 → 已暂停（與需求的急迫度一致）。
    final needs = sortNeedsTasks([
      for (final task in open)
        if (openTaskNeedsAttention(task)) task,
    ]);
    final running = [
      for (final task in open)
        if (!openTaskNeedsAttention(task)) task,
    ];
    final units = openTaskPendingUnits(needs);
    final leader = parts?.leader ?? 0;
    final pendingMembers = parts?.members ?? const <String, int>{};
    final memberUnits = pendingMembers.values.fold(0, (sum, count) => sum + count);
    final other = math.max(0, widget.pending - units - leader - memberUnits);
    final pending = units + leader + memberUnits + other;
    return (
      open: open,
      needs: needs,
      running: running,
      leader: leader,
      pendingMembers: pendingMembers,
      other: other,
      pending: pending,
    );
  }

  void _handleOpenTask(String id) => widget.onOpenTask?.call(id);
  void _handleRetryTask(String id) => widget.onRetryTask?.call(id);
  void _handleOpenPending() => widget.onOpenPending?.call();
  void _handleOpenMember(String id) => widget.onOpenMember?.call(id);
  CliState? _lookupMemberCli(String id) => widget.memberCli?.call(id);

  /// 一個分頁的區塊：窗內沒有資料的區塊不畫。
  List<Widget> _blocks(
    DashboardTab tab,
    TeamDashboard data, {
    required ({
      List<OpenTask> open,
      List<OpenTask> needs,
      List<OpenTask> running,
      int leader,
      Map<String, int> pendingMembers,
      int other,
      int pending,
    })
    pendingState,
  }) {
    final now = clock.now().millisecondsSinceEpoch;
    final tz = data.window.tz ?? clock.now().timeZoneOffset.inMinutes;
    final quality = _parsedQuality;
    final efficiency = _parsedEfficiency;
    final members = _parsedMembers;
    String? name(String? id) => id == null ? null : widget.memberName?.call(id) ?? _parsedMemberNames[id];
    switch (tab) {
      case DashboardTab.overview:
        final progress = data.progress;
        final liveTeam = _liveTeam;
        final p = pendingState;
        final status = overviewStatusSummary(
          progress: progress,
          openTasks: p.open,
          needs: p.needs,
          pendingCount: p.pending,
          pendingParts: widget.pendingParts,
          team: liveTeam,
          dashboardMembers: members,
          verify: widget.verify,
          now: now,
          tz: tz,
          memberCli: widget.memberCli,
        );
        final hasNeeds = p.needs.isNotEmpty || p.pending > 0;
        final reqPlan = overviewRequirementsPlan(progress, openTasks: p.open);
        final hasRequirements = !reqPlan.isEmpty;
        final showRequirements = hasRequirements || status.currentBatch != null || status.activeVerify != null;
        final hasAnyWork = showRequirements || hasNeeds || p.running.isNotEmpty;

        final leaderHasWaiting = overviewLeaderWaitingCount(pendingParts: widget.pendingParts, team: liveTeam) > 0;
        final needsBlock = hasNeeds
            ? DashboardBlock(
                name: 'needs',
                child: _NeedsAttentionSection(
                  needs: p.needs,
                  pending: p.pending,
                  leader: p.leader,
                  leaderHasWaiting: leaderHasWaiting,
                  members: p.pendingMembers,
                  other: p.other,
                  now: now,
                  expanded: _needsExpanded,
                  onToggleExpanded: () => setState(() {
                    _needsExpanded = !_needsExpanded;
                    _localRev++;
                  }),
                  onOpenTask: widget.onOpenTask == null ? null : _handleOpenTask,
                  onOpenPending: widget.onOpenPending == null ? null : _handleOpenPending,
                  onRetryTask: widget.onRetryTask == null ? null : _handleRetryTask,
                  memberName: name,
                ),
              )
            : null;
        final runningBlock = p.running.isNotEmpty
            ? DashboardBlock(
                name: 'running',
                child: _RunningTasksSection(
                  running: p.running,
                  limit: overviewRunningLimit(hasNeeds: hasNeeds),
                  now: now,
                  team: liveTeam,
                  dashboardMembers: members,
                  expanded: _runningExpanded,
                  onToggleExpanded: () => setState(() {
                    _runningExpanded = !_runningExpanded;
                    _localRev++;
                  }),
                  onOpenTask: widget.onOpenTask == null ? null : _handleOpenTask,
                  memberName: name,
                ),
              )
            : null;
        return [
          if (status.memberStrip.totalCount > 0)
            _OverviewPulseBar(strip: status.memberStrip, onSelectFilter: _openMembersWithFilter),
          if (needsBlock != null && runningBlock != null)
            _OverviewTaskPair(needs: needsBlock, running: runningBlock)
          else ...[
            ?needsBlock,
            ?runningBlock,
          ],
          if (showRequirements)
            DashboardBlock(
              name: 'requirements',
              child: _RequirementsSection(
                progress: progress,
                plan: reqPlan,
                openTasks: p.open,
                team: liveTeam,
                verify: widget.verify,
                currentBatch: status.currentBatch,
                activeVerify: status.activeVerify,
                elapsedText: status.elapsedText,
                now: now,
                tz: tz,
                expandedRequirements: _expandedRequirements,
                expandedCrossBatches: _expandedCrossBatches,
                expandedBatchTasks: _expandedBatchTasks,
                completedExpanded: _completedExpanded,
                unclassifiedExpanded: _unclassifiedExpanded,
                onToggleRequirement: (id) => setState(() {
                  if (!_expandedRequirements.remove(id)) _expandedRequirements.add(id);
                  _localRev++;
                }),
                onToggleCrossBatch: (id) => setState(() {
                  if (!_expandedCrossBatches.remove(id)) _expandedCrossBatches.add(id);
                  _localRev++;
                }),
                onToggleBatchTasks: (id) => setState(() {
                  if (!_expandedBatchTasks.remove(id)) _expandedBatchTasks.add(id);
                  _localRev++;
                }),
                onToggleCompleted: () => setState(() {
                  _completedExpanded = !_completedExpanded;
                  _localRev++;
                }),
                onToggleUnclassified: () => setState(() {
                  _unclassifiedExpanded = !_unclassifiedExpanded;
                  _localRev++;
                }),
                onOpenTask: widget.onOpenTask == null ? null : _handleOpenTask,
                memberName: name,
              ),
            ),
          if (!hasAnyWork) const _OverviewEmpty(),
          // 僅對時間窗統計區套用切換載入淡化，上方即時脈搏／待處理／進行中／批次區保持常亮不閃爍。
          AnimatedOpacity(
            opacity: widget.controller.loading ? 0.6 : 1,
            duration: TapMotion.fast,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: [
                _OverviewWindowDivider(label: '${data.window.range.label}统计'),
                DashboardBlock(
                  name: 'headline',
                  child: _Headline(
                    headline: data.headline,
                    range: data.window.range,
                    coverage: (tasks: data.coverageTasks, classified: data.coverageClassified),
                    onOpenQuality: () => _selectTab(DashboardTab.quality),
                    onOpenEfficiency: () => _selectTab(DashboardTab.efficiency),
                    onOpenMembers: () => _openMembersWithFilter(DashboardMemberFilter.all),
                    avgRounds: data.reworkAvgRounds,
                  ),
                ),
              ],
            ),
          ),
        ];
      case DashboardTab.quality:
        final verify = quality.verify.byName.isNotEmpty;
        final rework = quality.rework.hasData;
        final reviews =
            quality.reviews.count > 0 || quality.reviews.items.isNotEmpty || quality.reviews.byBatch.isNotEmpty;
        return [
          if (verify)
            DashboardBlock(
              name: 'verify-trend',
              child: _VerifyTrend(verify: quality.verify, window: data.window, now: now),
            ),
          if (rework)
            DashboardBlock(
              name: 'rework-trend',
              child: _ReworkTrend(
                rework: quality.rework,
                window: data.window,
                now: now,
                coverageClassified: data.coverageClassified,
              ),
            ),
          if (reviews)
            DashboardBlock(
              name: 'reviews',
              child: _Reviews(
                reviews: quality.reviews,
                coverageClassified: data.coverageClassified,
                onOpenTask: widget.onOpenTask == null ? null : _handleOpenTask,
              ),
            ),
          if (quality.flaky.tests.isNotEmpty)
            DashboardBlock(
              name: 'flaky',
              child: _Flaky(flaky: quality.flaky, window: data.window),
            ),
        ];
      case DashboardTab.efficiency:
        final durations =
            efficiency.taskWait.count > 0 ||
            efficiency.taskWork.count > 0 ||
            efficiency.taskWait.p50 != null ||
            efficiency.taskWork.p50 != null;
        final resources = efficiency.resources.isNotEmpty;
        final turnaround = efficiency.verify.isNotEmpty;
        final usageData = _usage.data;
        final usageEmpty = usageData != null && !_usage.loading && _usage.error == null && usageData.byAgent.isEmpty;
        final quota = deduplicateMemberQuotas(members).any((group) => group.exhausted || group.limits.isNotEmpty);
        final usage = !usageEmpty;
        final hasAnyEfficiency = durations || resources || turnaround || usage || quota;
        final tasksDone = data.headline.tasksDone.value?.round();
        return [
          if (hasAnyEfficiency)
            _EfficiencySummaryStrip(
              efficiency: efficiency,
              usage: usageData,
              members: members,
              hasDurations: durations,
              hasResources: resources || turnaround,
              hasSpend: usage || quota,
              onJumpDurations: durations ? () => _jumpToSection(_effDurationsKey) : null,
              onJumpResources: (resources || turnaround) ? () => _jumpToSection(_effResourcesKey) : null,
              onJumpSpend: (usage || quota) ? () => _jumpToSection(_effSpendKey) : null,
            ),
          if (durations)
            KeyedSubtree(
              key: _effDurationsKey,
              child: DashboardBlock(
                name: 'durations',
                child: _Durations(wait: efficiency.taskWait, work: efficiency.taskWork, window: data.window, now: now),
              ),
            ),
          // 兩段都有時合成一張卡；只剩一段時直接用那一段當卡片，不重複標題。名稱照段落的順序。
          if (resources || turnaround)
            KeyedSubtree(
              key: _effResourcesKey,
              child: DashboardBlock(
                name: 'verify-resources',
                child: resources && turnaround
                    ? DashboardGroup(
                        title: '资源与验证排队',
                        icon: TapIcon.server,
                        parts: [
                          _Resources(resources: efficiency.resources, window: data.window, now: now, bare: true),
                          _VerifyTurnaround(items: efficiency.verify, bare: true),
                        ],
                      )
                    : resources
                    ? _Resources(resources: efficiency.resources, window: data.window, now: now)
                    : _VerifyTurnaround(items: efficiency.verify),
              ),
            ),
          if (usage || quota)
            KeyedSubtree(
              key: _effSpendKey,
              child: DashboardBlock(
                name: 'spend',
                child: usage && quota
                    ? DashboardGroup(
                        title: '用量与额度',
                        icon: TapIcon.receipt,
                        parts: [
                          _Usage(controller: _usage, window: data.window, now: now, tasksDone: tasksDone, bare: true),
                          _Quota(members: members, window: data.window, now: now, bare: true),
                        ],
                      )
                    : usage
                    ? _Usage(controller: _usage, window: data.window, now: now, tasksDone: tasksDone)
                    : _Quota(members: members, window: data.window, now: now),
              ),
            ),
        ];
      case DashboardTab.members:
        return [
          if (members.isNotEmpty)
            DashboardBlock(
              name: 'members',
              child: _Members(
                members: members,
                team: widget.team,
                window: data.window,
                now: now,
                onOpenMember: widget.onOpenMember == null ? null : _handleOpenMember,
                memberCli: widget.memberCli == null ? null : _lookupMemberCli,
                filter: _memberFilter,
                onFilterChanged: (next) => setState(() {
                  _memberFilter = next;
                  _localRev++;
                }),
              ),
            ),
        ];
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      // 用量另外讀：讀完時「效率与资源」照它決定要不要畫「Token 与花费」。
      listenable: _listenable,
      builder: (context, _) {
        final theme = TapTheme.of(context);
        final c = theme.colors;
        final k = cssPx(context);
        final touch = UiScale.touchOf(context);
        final mobileScale = UiScale.mobileOf(context);
        final textScaler = MediaQuery.textScalerOf(context);
        final data = controller.data;
        final lead = TeamLeadScope.read(context);
        return LayoutBuilder(
          builder: (context, box) {
            final phone = mobileScale || box.maxWidth < 600;
            final sidePad = phone ? 12.0 : _sidePad;
            final width = math.min(_maxWidth * k, math.max(0.0, box.maxWidth - 2 * sidePad * k));
            if (data != null) _ensureParsed(data);
            final themeKey = (
              theme.dark,
              c.bg,
              c.panelBg,
              c.surface,
              c.border,
              c.fg,
              c.brand,
              c.warning,
              c.destructive,
              c.success,
              theme.look,
            );
            final renderKey = (
              controller.tab,
              controller.range,
              data,
              controller.loading,
              controller.error,
              _liveTeam,
              widget.pending,
              _pendingPartsFingerprint(widget.pendingParts),
              widget.verify,
              _cliFingerprint(),
              _usage.data,
              _usage.loading,
              _usage.error,
              width,
              phone,
              touch,
              lead != null,
              _localRev,
              themeKey,
              k,
              textScaler,
              clock.now().millisecondsSinceEpoch ~/ 60000,
              widget.onOpenTask != null,
              widget.onRetryTask != null,
              widget.onOpenPending != null,
              widget.onOpenMember != null,
              widget.memberName != null,
              widget.statsOnly,
            );

            Widget column(Widget child) => Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: _maxWidth * k),
                child: child,
              ),
            );

            final activeTab = (widget.statsOnly && controller.tab == DashboardTab.overview)
                ? DashboardTab.quality
                : controller.tab;

            if (_renderKey != renderKey || _cachedHeader == null || _cachedBody == null) {
              _renderKey = renderKey;
              final Widget body;
              int headerPending = widget.pending;
              OverviewMemberStrip headerStrip = overviewMemberStrip(team: _liveTeam, memberCli: widget.memberCli);
              if (data == null) {
                body = controller.error != null
                    ? _Blank(error: controller.error, onRetry: controller.load)
                    : const _Blank();
              } else {
                final pendingState = _computePending(data.progress);
                headerPending = pendingState.pending;
                headerStrip = overviewMemberStrip(
                  team: _liveTeam,
                  dashboardMembers: _parsedMembers,
                  openTasks: pendingState.open,
                  pendingParts: widget.pendingParts,
                  memberCli: widget.memberCli,
                );
                final blocks = _blocks(activeTab, data, pendingState: pendingState);
                final contentColumn = Column(
                  key: ValueKey('dashboard-tab-body:${activeTab.name}'),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: (phone ? 8 : 12) * k,
                  children: blocks.isEmpty
                      ? [_TabEmpty(tab: activeTab, range: controller.range, onRange: controller.setRange)]
                      : blocks,
                );
                body = activeTab == DashboardTab.overview
                    ? contentColumn
                    : AnimatedOpacity(
                        opacity: controller.loading ? 0.6 : 1,
                        duration: TapMotion.fast,
                        child: contentColumn,
                      );
              }
              _cachedHeader = column(
                _Header(
                  tab: activeTab,
                  onTab: _selectTab,
                  range: controller.range,
                  onRange: controller.setRange,
                  data: data,
                  loading: controller.loading,
                  error: data == null ? null : controller.error,
                  onReload: () => unawaited(controller.load()),
                  memberCountText: headerStrip.tabCountText,
                  pendingCount: headerPending,
                  statsOnly: widget.statsOnly,
                ),
              );
              _cachedBody = column(body);
            }

            // 分頁與時間範圍合成一排，放在捲動區外面、固定在面板頂部：不跟內容捲走，捲動中點分頁也不會被
            // 捲動吃掉第一下。手機端輸入卡已收起（釋放 +126px），右下角疊輕浮「发消息给统筹」膠囊一鍵切回對話。
            final mainContent = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                RepaintBoundary(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(sidePad * k, 4 * k, sidePad * k, 0),
                    child: _cachedHeader!,
                  ),
                ),
                Expanded(
                  child: RepaintBoundary(
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (n) => _handlePullRefresh(n, phone),
                      child: SingleChildScrollView(
                        key: const ValueKey('dashboard-scroll'),
                        controller: _scroll,
                        physics: phone ? const AlwaysScrollableScrollPhysics() : null,
                        padding: EdgeInsets.fromLTRB(
                          sidePad * k,
                          (phone ? 8 : 12) * k,
                          sidePad * k,
                          (phone && lead != null ? 64 : 24) * k,
                        ),
                        child: _cachedBody!,
                      ),
                    ),
                  ),
                ),
              ],
            );
            return DashboardLayout(
              width: width,
              phone: phone,
              child: DefaultTextStyle(
                style: TapText.sans(12.0714, height: 18.1071, color: c.fg),
                child: phone && lead != null
                    ? Stack(
                        fit: StackFit.expand,
                        children: [
                          mainContent,
                          Positioned(
                            right: 12 * k,
                            bottom: 12 * k,
                            child: RepaintBoundary(
                              child: _DashboardQuickChatPill(
                                onTap: () {
                                  lead.showTab(LeaderTab.chat);
                                  WidgetsBinding.instance.addPostFrameCallback((_) => lead.focus.requestFocus());
                                },
                              ),
                            ),
                          ),
                        ],
                      )
                    : mainContent,
              ),
            );
          },
        );
      },
    );
  }
}

/// 概览完全沒有任務與需求時，空狀態收進 [BentoCard]。
class _OverviewEmpty extends StatelessWidget {
  const _OverviewEmpty();

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return BentoCard(
      key: const ValueKey('dashboard-overview-empty'),
      padding: EdgeInsets.symmetric(horizontal: 16 * k, vertical: 28 * k),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 8 * k,
        children: [
          TapIconView(TapIcon.clipboardList, size: 20 * k, color: c.mutedFg, stroke: 1.5),
          Text(
            '尚未登记需求与批次，也没有进行中的任务',
            textAlign: TextAlign.center,
            style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg),
          ),
        ],
      ),
    );
  }
}

/// 這一頁在所選時間範圍裡沒有任何資料（不畫空的區塊，空狀態收進 [BentoCard]；附一鍵切窗）。
class _TabEmpty extends StatelessWidget {
  const _TabEmpty({required this.tab, this.range, this.onRange});

  final DashboardTab tab;
  final DashboardRange? range;
  final ValueChanged<DashboardRange>? onRange;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final text = switch (tab) {
      DashboardTab.members => '暂无成员数据',
      _ => '所选时间范围内暂无数据',
    };
    final canSwitch = tab != DashboardTab.members && onRange != null;
    return BentoCard(
      key: const ValueKey('dashboard-tab-empty'),
      padding: EdgeInsets.symmetric(horizontal: 16 * k, vertical: 32 * k),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 10 * k,
        children: [
          TapIconView(TapIcon.chartColumn, size: 20 * k, color: c.mutedFg, stroke: 1.5),
          Text(
            text,
            textAlign: TextAlign.center,
            style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg),
          ),
          if (canSwitch)
            Wrap(
              spacing: 8 * k,
              runSpacing: 6 * k,
              alignment: WrapAlignment.center,
              children: [
                if (range != DashboardRange.week)
                  TapButton(label: '切换到近 7 天', small: true, onPressed: () => onRange!(DashboardRange.week)),
                if (range != DashboardRange.month)
                  TapButton(label: '查看近 30 天', small: true, onPressed: () => onRange!(DashboardRange.month)),
              ],
            ),
        ],
      ),
    );
  }
}

/// 手機「面板」分頁右下角的輕浮膠囊：一鍵切回「对话」並聚焦輸入框（不佔底部常駐輸入區高度）。
class _DashboardQuickChatPill extends StatelessWidget {
  const _DashboardQuickChatPill({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusPill,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: '发消息给统筹',
        excludeSemantics: true,
        onTap: onTap,
        child: NoSelectTap(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            key: const ValueKey('dashboard-quick-chat-pill'),
            constraints: BoxConstraints(minHeight: 38 * k),
            padding: EdgeInsets.symmetric(horizontal: 13 * k, vertical: 7 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: mix(c.brand, 0.35, c.border), width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              boxShadow: theme.shadows.shadowFloat,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.messageSquare, size: 14 * k, color: c.brand),
                Text(
                  '发消息给统筹',
                  style: TapText.sans(11.8, height: 16.0, weight: FontWeight.w600, color: c.fg),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 區塊的外框（[UsageSection]）；[bare] 時只畫一行小標與內容，放進合併的區塊（[DashboardGroup]）裡（相近的內容
/// 合在同一個區塊，不再各自一張小卡）。
class DashboardPart extends StatelessWidget {
  const DashboardPart({
    super.key,
    required this.title,
    this.icon,
    this.trailing,
    required this.children,
    this.bare = false,
  });

  final String title;
  final TapIcon? icon;
  final Widget? trailing;
  final List<Widget> children;
  final bool bare;

  @override
  Widget build(BuildContext context) {
    if (!bare) return UsageSection(title: title, icon: icon, trailing: trailing, children: children);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final heading = Semantics(
      header: true,
      child: Text(
        title,
        style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w600, color: c.fg2),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        if (trailing == null)
          heading
        else
          Row(
            spacing: 10 * k,
            children: [
              Expanded(child: heading),
              trailing!,
            ],
          ),
        ...children,
      ],
    );
  }
}

/// 合併的區塊：一張卡片、一個標題，裡面幾段 [DashboardPart]（bare），段與段之間一條接縫。
class DashboardGroup extends StatelessWidget {
  const DashboardGroup({super.key, required this.title, required this.icon, required this.parts});

  final String title;
  final TapIcon icon;
  final List<Widget> parts;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return UsageSection(
      title: title,
      icon: icon,
      children: [
        for (final (index, part) in parts.indexed) ...[
          if (index > 0)
            Container(
              height: k,
              color: c.border,
              margin: EdgeInsets.symmetric(vertical: 4 * k),
            ),
          part,
        ],
      ],
    );
  }
}

/// 一個區塊：自己一層重畫（圖表重畫時不帶著整頁），區塊級的截圖測試照 `dashboard-block:<name>` 找。
class DashboardBlock extends StatelessWidget {
  const DashboardBlock({super.key, required this.name, required this.child});

  final String name;
  final Widget child;

  @override
  Widget build(BuildContext context) => RepaintBoundary(key: ValueKey('dashboard-block:$name'), child: child);
}

/// 卡片右上的「以表格查看」／「以图表查看」切換（4：每張圖都有表格檢視）。
class DashboardViewToggle extends StatelessWidget {
  const DashboardViewToggle({super.key, required this.table, required this.onToggle});

  final bool table;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final label = table ? '以图表查看' : '以表格查看';
    return TeamTap(
      label: label,
      onTap: onToggle,
      radius: TapSizes.radiusSm * k,
      minSize: UiScale.touchOf(context) ? 36 : null,
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 4 * k,
          children: [
            TapIconView(table ? TapIcon.chartColumn : TapIcon.columns3, size: 12 * k, color: c.mutedFg),
            Text(label, style: TapText.sans(11.1429, height: 16.7143, color: c.fg2)),
          ],
        ),
      ),
    );
  }
}

/// 面板頂部固定的一排：左邊分頁（「成员 N/M」，其他分頁有待處理時「概览」旁加琥珀點；放不下時橫向捲動），
/// 右邊時間範圍選單（「近 7 天 ▾」）、電腦上一行小字「更新于 10:42 · 自动更新」與刷新鈕；整排一條底線。
class _Header extends StatelessWidget {
  const _Header({
    required this.tab,
    required this.onTab,
    required this.range,
    required this.onRange,
    required this.data,
    required this.loading,
    required this.error,
    required this.onReload,
    this.memberCountText,
    this.pendingCount = 0,
    this.statsOnly = false,
  });

  final DashboardTab tab;
  final ValueChanged<DashboardTab> onTab;
  final DashboardRange range;
  final ValueChanged<DashboardRange> onRange;
  final TeamDashboard? data;
  final bool loading;
  final String? error;
  final VoidCallback onReload;
  final String? memberCountText;
  final int pendingCount;
  final bool statsOnly;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final phone = DashboardLayout.of(context).phone;
    final touch = UiScale.touchOf(context);
    final tabs = _DashboardTabs(
      key: const ValueKey('dashboard-tabs'),
      value: tab,
      onSelect: onTab,
      minHeight: touch ? 36 : null,
      phone: phone,
      memberCountText: memberCountText,
      overviewPendingCount: !statsOnly && tab != DashboardTab.overview ? pendingCount : 0,
      statsOnly: statsOnly,
    );
    final tz = data?.window.tz ?? clock.now().timeZoneOffset.inMinutes;
    final updated = data == null
        ? null
        : ['更新于 ${_clock(data!.generatedAt, tz: tz)}', if (!phone) '自动更新', if (data!.stale) '数据正在更新'].join(' · ');
    final rangeMenu = OptionMenu(
      key: const ValueKey('dashboard-range'),
      label: '时间范围',
      text: phone ? range.label.replaceFirst('近 ', '') : range.label,
      look: ChipLook.inline,
      compact: true,
      value: range.query,
      options: [
        for (final value in DashboardRange.values) OptionItem(value: value.query, label: value.label),
        if (phone)
          OptionItem(value: '__refresh__', label: loading ? '正在刷新…' : '立即刷新', detail: updated, disabled: loading),
      ],
      onSelect: (query) {
        if (query == '__refresh__') {
          if (!loading) onReload();
          return;
        }
        onRange(DashboardRange.values.firstWhere((value) => value.query == query));
      },
    );
    final refresh = InspIconButton(
      icon: TapIcon.rotateCw,
      label: '刷新',
      small: true,
      size: 14,
      busy: loading,
      onTap: loading ? null : onReload,
    );
    final meta = TapText.sans(
      11.1429,
      height: 16.7143,
      color: c.mutedFg,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [
        Container(
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: c.border)),
          ),
          child: Row(
            crossAxisAlignment: statsOnly ? CrossAxisAlignment.center : CrossAxisAlignment.end,
            spacing: 6 * k,
            children: [
              // 分頁那一部分自己橫向捲動（字大或分頁多時），右緣加輕柔漸隱，時間範圍固定在右邊。
              Expanded(
                child: Stack(
                  children: [
                    SingleChildScrollView(
                      key: const ValueKey('dashboard-tabs-scroll'),
                      scrollDirection: Axis.horizontal,
                      padding: phone ? EdgeInsets.only(right: 30 * k) : EdgeInsets.zero,
                      child: tabs,
                    ),
                    if (phone)
                      Positioned(
                        top: 0,
                        bottom: 0,
                        right: 0,
                        width: 24 * k,
                        child: IgnorePointer(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.centerLeft,
                                end: Alignment.centerRight,
                                colors: [c.sessionBg.withValues(alpha: 0), c.sessionBg],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: EdgeInsets.only(bottom: (statsOnly ? 4 : 2) * k, top: (statsOnly ? 4 : 0) * k),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4 * k,
                  children: [
                    rangeMenu,
                    if (!phone && updated != null) Text(updated, maxLines: 1, style: meta),
                    if (!phone) refresh,
                  ],
                ),
              ),
            ],
          ),
        ),
        if (error != null) FormError('更新失败：${error!}'),
      ],
    );
  }
}

/// 面板次層下劃線分頁（`UnderlineTabs`，選中的線貼著格子的底）：「成员 N/M」與「概览」旁待處理的琥珀點；手機「效率与资源」縮短為「效率」。
class _DashboardTabs extends StatelessWidget {
  const _DashboardTabs({
    super.key,
    required this.value,
    required this.onSelect,
    this.minHeight,
    this.phone = false,
    this.memberCountText,
    this.overviewPendingCount = 0,
    this.statsOnly = false,
  });

  final DashboardTab value;
  final ValueChanged<DashboardTab> onSelect;
  final double? minHeight;
  final bool phone;
  final String? memberCountText;
  final int overviewPendingCount;
  final bool statsOnly;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    bool dot(DashboardTab id) => id == DashboardTab.overview && overviewPendingCount > 0;
    String baseLabel(DashboardTab id) => (phone && id == DashboardTab.efficiency) ? '效率' : id.label;
    String shown(DashboardTab id) =>
        id == DashboardTab.members && memberCountText != null ? '${baseLabel(id)} $memberCountText' : baseLabel(id);
    if (statsOnly) {
      const visibleTabs = [DashboardTab.quality, DashboardTab.efficiency, DashboardTab.members];
      return Padding(
        padding: EdgeInsets.symmetric(vertical: 4 * k),
        child: SegmentedSwitch<DashboardTab>(
          semanticsLabel: '统计的分页',
          value: visibleTabs.contains(value) ? value : DashboardTab.quality,
          onChanged: onSelect,
          items: [
            for (final id in visibleTabs)
              SegmentedSwitchItem<DashboardTab>(
                value: id,
                label: shown(id),
                itemKey: ValueKey('dashboard-tab:${id.name}'),
              ),
          ],
        ),
      );
    }
    return UnderlineTabs<DashboardTab>(
      label: '面板的分页',
      tabs: [for (final id in DashboardTab.values) (id, shown(id))],
      value: value,
      onSelect: onSelect,
      minHeight: minHeight,
      baseline: false,
      tabularFigures: true,
      tabKey: (id) => ValueKey('dashboard-tab:${id.name}'),
      spoken: (id) => dot(id) ? '${id.label}，有 $overviewPendingCount 项待处理' : shown(id),
      trailing: (id) => dot(id)
          ? Container(
              key: const ValueKey('dashboard-tab-overview-dot'),
              width: 6 * k,
              height: 6 * k,
              decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
            )
          : null,
    );
  }
}

/// 還沒有資料：讀取中轉圈，失敗時寫原因與「重试」（收進 [BentoCard]）。
class _Blank extends StatelessWidget {
  const _Blank({this.error, this.onRetry});

  final String? error;
  final Future<void> Function()? onRetry;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return BentoCard(
      padding: EdgeInsets.fromLTRB(14 * k, 32 * k, 14 * k, 28 * k),
      child: Column(
        spacing: 8 * k,
        children: error != null
            ? [
                FormError(error!),
                TapButton(
                  label: '重试',
                  icon: TapIcon.rotateCw,
                  iconSize: 14 * k,
                  gap: 6 * k,
                  small: true,
                  onPressed: () => unawaited(onRetry!()),
                ),
              ]
            : [
                Spinner(size: 18 * k, color: c.mutedFg),
                Text('正在读取面板…', style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
              ],
      ),
    );
  }
}

/// 「10:42」（今天）或「12/07 10:42」（更早），照面板時間窗的時區（分鐘，東正西負；未給時退回裝置時區），
/// 確保與其他時間刻度一致，且跨時區測試與黃金截圖不因執行機器的系統時區而飄移。
String _clock(int ms, {required int tz}) {
  final offset = tz * 60000;
  final at = DateTime.fromMillisecondsSinceEpoch(ms + offset, isUtc: true);
  final now = DateTime.fromMillisecondsSinceEpoch(clock.now().millisecondsSinceEpoch + offset, isUtc: true);
  String two(int n) => n.toString().padLeft(2, '0');
  final time = '${two(at.hour)}:${two(at.minute)}';
  return at.year == now.year && at.month == now.month && at.day == now.day
      ? time
      : '${two(at.month)}/${two(at.day)} $time';
}

/// 5.3 的 CLI 類別色：claude=0、codex=1、agy=2、其他取 [ChartPalette.other]（放在畫面層，避免 logic 層依賴 UI）。
Color _dashboardAgentColor(ChartPalette palette, String agent) {
  final idx = dashboardAgentOrder.indexOf(agent.toLowerCase());
  return idx >= 0 ? palette.category(idx) : palette.other;
}

/// 5.3 的驗證類別色：照 `quality.verify.names` 順序對應類別色（超過 3 項並排小圖一律用主色）。
Color _dashboardVerifyColor(ChartPalette palette, int index, {bool smallMultiples = false}) =>
    smallMultiples ? palette.category(0) : palette.category(index);

/// 可聚焦橫條外框：鍵盤 Tab 聚焦時畫出與 [TrendLineChart] 一致的 [FocusRing]，滑鼠操作不亮框。
class _FocusableRow extends StatefulWidget {
  const _FocusableRow({required this.onFocused, required this.child});

  final ValueChanged<bool> onFocused;
  final Widget child;

  @override
  State<_FocusableRow> createState() => _FocusableRowState();
}

class _FocusableRowState extends State<_FocusableRow> {
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Focus(
      focusNode: _focus,
      onFocusChange: widget.onFocused,
      child: ListenableBuilder(
        listenable: Listenable.merge([_focus, KeyModality.instance.keyboard]),
        builder: (context, child) => FocusRing(
          on: _focus.hasPrimaryFocus && KeyModality.instance.keyboard.value,
          offset: 3,
          unit: k,
          child: child!,
        ),
        child: widget.child,
      ),
    );
  }
}

// ---- 區塊級測試入口（供元件與黃金截圖測試單獨掛載各區塊） ----

@visibleForTesting
Widget dashboardVerifyTrendForTest({
  required DashboardVerifyQuality verify,
  required DashboardWindow window,
  required int now,
}) => _VerifyTrend(verify: verify, window: window, now: now);

@visibleForTesting
Widget dashboardReviewsForTest({required DashboardReviews reviews, required int coverageClassified}) =>
    _Reviews(reviews: reviews, coverageClassified: coverageClassified);

@visibleForTesting
Widget dashboardFlakyForTest({required DashboardFlaky flaky, required DashboardWindow window}) =>
    _Flaky(flaky: flaky, window: window);

@visibleForTesting
Widget dashboardDurationsForTest({
  required DashboardDurationMetric wait,
  required DashboardDurationMetric work,
  required DashboardWindow window,
  required int now,
}) => _Durations(wait: wait, work: work, window: window, now: now);

@visibleForTesting
Widget dashboardVerifyTurnaroundForTest({required List<VerifyDurationItem> items}) => _VerifyTurnaround(items: items);

@visibleForTesting
Widget dashboardResourcesForTest({
  required List<DashboardResource> resources,
  required DashboardWindow window,
  required int now,
}) => _Resources(resources: resources, window: window, now: now);

@visibleForTesting
Widget dashboardUsageForTest({
  TeamDashboardUsageController? controller,
  required DashboardWindow window,
  required int now,
  DashboardUsageReport? data,
  bool? loading,
  String? error,
  VoidCallback? onRetry,
}) => _Usage(
  controller: controller,
  window: window,
  now: now,
  overrideData: data,
  overrideLoading: loading,
  overrideError: error,
  onRetryOverride: onRetry,
);

@visibleForTesting
Widget dashboardQuotaForTest({
  required List<DashboardMember> members,
  required DashboardWindow window,
  required int now,
}) => _Quota(members: members, window: window, now: now);

@visibleForTesting
Widget dashboardMembersForTest({
  required List<DashboardMember> members,
  TeamSummary? team,
  required DashboardWindow window,
  required int now,
  ValueChanged<String>? onOpenMember,
  CliState? Function(String sessionId)? memberCli,
}) =>
    _Members(members: members, team: team, window: window, now: now, onOpenMember: onOpenMember, memberCli: memberCli);
