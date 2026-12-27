// 團隊頁「流程」分頁的總覽視圖：
// - 頁首收斂：頂部統計收成單行輕量摘要（對齊狀態列異常數）；「待你决定」改為緊湊琥珀橫條（多件一件一行）；
//   常規結構缺口（依賴未記錄、未標註階段等）收進「数据说明」按鈕，僅真正讀取異常、斷線或讀取失敗顯示頂部橫幅；
// - 空階段降噪：`stages == 'derived'` 且全部需求「方案／开发」皆未記錄時收窄合併兩欄，釋放寬度給「当前任务」與「审查」；
// - 泳道表降噪：電腦端採單一外框泳道表與細分隔線，琥珀僅用於待使用者決定；
// - 展開分支路徑：逐行獨立展開呈現並行分支、下一步與緊湊節點列；
// - 生命週期與排序：元件卸載／換控制器即時停用輪詢；操作中凍結行序、新增需求照 rank 插入、
//   操作結束或刷新自動解除凍結，未凍結重排時保留畫面頂列捲動錨點；有快照時讀取失敗保留舊快照、標出最後同步時間並停用操作。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/team_flow.dart';
import '../../logic/team_pending.dart' show TeamPendingItem;
import '../../logic/team_timeline.dart' show TeamFlowMode, TimelineWait, teamFlowModeFromName;
import '../../state/prefs.dart';
import '../../state/team_flow.dart';
import '../../state/team_timeline.dart';
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/controls.dart' show FieldBox, TapButton, mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/title_tip.dart';
import '../../ui/ui_scale.dart' show UiScale;
import 'team_flow_row.dart';
import 'team_flow_wait_panel.dart';
import 'team_tap.dart';
import 'team_timeline.dart';

class TeamFlowView extends StatefulWidget {
  const TeamFlowView({
    super.key,
    required this.controller,
    required this.visible,
    this.scroll,
    this.prefs,
    this.teamPendingCount,
    this.teamPendingItems,
    this.leaderControlAvailable = true,
    this.onTakeLeaderControl,
    this.onControlDenied,
    this.onOpenTeamPending,
    this.onOpenNode,
    this.onOpenWait,
    this.onLocateWait,
    this.onAskLeader,
    this.onLocate,
    this.onOpenUpdate,
    this.onOpenMember,
    this.timeline,
    this.serverId,
    this.onOpenTask,
    this.onOpenProcess,
    this.onOpenTimelineWait,
    this.onOpenTimelineVerify,
  });

  final TeamFlowController controller;
  final bool visible;
  final ScrollController? scroll;
  final Prefs? prefs;

  /// 時間線控制器；為 null 或後端未回報 `teamTimeline` 時隱藏「按需求／按时间」切換。
  final TeamTimelineController? timeline;

  /// 所屬伺服器 ID，用於依伺服器與團隊記住「按需求／按时间」模式。
  final String? serverId;

  /// 時間線詳情列點擊「查看任务」。
  final ValueChanged<String>? onOpenTask;

  /// 時間線詳情列點擊「查看过程」。
  final void Function(String sessionId, {String? taskId})? onOpenProcess;

  /// 時間線點擊「<成员> 在等你」或等待處理按鈕。
  final ValueChanged<TimelineWait>? onOpenTimelineWait;

  /// 時間線點擊驗證失敗列的「查看日志」（開啟團隊驗證詳情；未傳入時不顯示按鈕）。
  final ValueChanged<String>? onOpenTimelineVerify;

  /// 狀態列同口徑的團隊待處理總數（含看守異常等），用於標明「待你决定」以外的異常數並可跳轉「团队动态」。
  final int? teamPendingCount;

  /// 狀態列同口徑的完整待處理項目清單，用於扣除與流程「待你决定」重複的同一審批或會話等待後計算真實差額。
  final List<TeamPendingItem>? teamPendingItems;

  /// 本裝置目前是否持有統籌輸入權：無輸入權時共同等待選項按鈕明確停用並引導切換控制權。
  final bool leaderControlAvailable;

  /// 點擊「切换到这台」取得統籌輸入權（不離開流程分頁、不強制聚焦對話輸入框）。
  final VoidCallback? onTakeLeaderControl;

  /// 提交共同等待遭後端回 409 缺少統籌輸入權時同步更新會話頁交接狀態。
  final ValueChanged<ApiError>? onControlDenied;

  /// 點擊「另有 N 项异常，见「团队动态」」時開啟與狀態列「N 待处理」相同的入口。
  final VoidCallback? onOpenTeamPending;

  /// 點擊節點或單節點階段格時由上層開啟詳情抽屜（預留給流程詳情模組）。
  final ValueChanged<String>? onOpenNode;

  /// 點擊待使用者處理項或共同等待時由上層開啟處理抽屜（預留給決策處理模組）。
  final ValueChanged<String>? onOpenWait;

  /// 依完整 [FlowWait] 精準定位（優先處理 `approvalId`、`sourceNodeId` 與 `seq`）。
  final ValueChanged<FlowWait>? onLocateWait;

  /// 點擊「向统筹询问此需求」時預填到統籌輸入框（不覆蓋已有草稿、不自動送出）。
  final ValueChanged<String>? onAskLeader;

  /// 依會話 ID 與事件序號定位（向下相容入口，未提供 [onLocateWait] 時作為備援）。
  final void Function(String sessionId, int? seq)? onLocate;

  /// 舊內核時點擊「前往更新」開啟執行內核更新設定頁。
  final VoidCallback? onOpenUpdate;

  /// 點擊負責人名稱時開啟對應成員視圖。
  final ValueChanged<String>? onOpenMember;

  @override
  State<TeamFlowView> createState() => _TeamFlowViewState();
}

class _TeamFlowViewState extends State<TeamFlowView> {
  ScrollController? _ownScroll;
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _rowKeys = <String, GlobalKey>{};
  final _nodeKeys = <String, GlobalKey>{};
  final _decisionPanelKey = GlobalKey(debugLabel: 'team-flow-decision-panel');

  var _attentionOnly = false;
  var _query = '';
  String? _selectedMemberId;
  var _mobileMembersExpanded = false;
  bool? _savedCompact;
  var _mode = TeamFlowMode.byRequirement;
  var _lastTimelineSupported = false;
  var _expanded = <String>{};
  var _endedExpanded = false;
  var _gapNotesExpanded = false;
  var _forceExpandEmptyStages = false;
  String? _activeDecisionWaitId;
  String? _highlightedNodeId;
  Timer? _highlightTimer;

  /// 使用者操作（展開、搜尋、切換篩選）時凍結的需求行序，避免背景快照刷新跳行。
  List<String>? _pinnedOrder;
  Set<String>? _expandedAtFreeze;
  String? _anchorReqId;
  List<String> _lastRenderedReqIds = const [];

  ScrollController get _scroll => widget.scroll ?? (_ownScroll ??= ScrollController());

  bool get _canTimeline => widget.timeline != null && widget.timeline!.supported;
  TeamFlowMode get _effectiveMode => _canTimeline ? _mode : TeamFlowMode.byRequirement;

  @override
  void initState() {
    super.initState();
    _loadPrefs();
    _lastTimelineSupported = _canTimeline;
    _search.addListener(_onSearchChanged);
    _searchFocus.addListener(_onSearchFocusChanged);
    widget.controller.addListener(_onControllerChanged);
    widget.timeline?.addListener(_onTimelineChanged);
    widget.controller.setVisibleFor(this, widget.visible && _effectiveMode == TeamFlowMode.byRequirement);
  }

  @override
  void didUpdateWidget(TeamFlowView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.timeline != widget.timeline) {
      oldWidget.timeline?.removeListener(_onTimelineChanged);
      widget.timeline?.addListener(_onTimelineChanged);
      _lastTimelineSupported = _canTimeline;
    }
    if (oldWidget.controller != widget.controller) {
      // 換控制器時只撤回自己的登記，避免舊控制器持續輪詢或影響其他持有者。
      oldWidget.controller.clearVisibleFor(this);
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _pinnedOrder = null;
      _expandedAtFreeze = null;
      _anchorReqId = null;
      _activeDecisionWaitId = null;
      _selectedMemberId = null;
      _mobileMembersExpanded = false;
      _lastRenderedReqIds = const [];
      _loadPrefs();
    } else if (oldWidget.prefs != widget.prefs || oldWidget.serverId != widget.serverId) {
      _loadPrefs();
    }
    if (!oldWidget.leaderControlAvailable &&
        widget.leaderControlAvailable &&
        widget.controller.waitFeedback?.needsControl == true) {
      widget.controller.clearWaitFeedback();
    }
    // 分頁重新顯示時自動解除先前的行序凍結。
    if (!oldWidget.visible && widget.visible && _pinnedOrder != null) {
      _pinnedOrder = null;
      _expandedAtFreeze = null;
    }
    widget.controller.setVisibleFor(this, widget.visible && _effectiveMode == TeamFlowMode.byRequirement);
  }

  @override
  void dispose() {
    // 元件拆掉時只撤回自己的可見登記；父層重構先建新元件再拆舊元件時不誤關共用控制器。
    widget.controller.clearVisibleFor(this);
    widget.controller.removeListener(_onControllerChanged);
    widget.timeline?.removeListener(_onTimelineChanged);
    _highlightTimer?.cancel();
    _highlightTimer = null;
    _search.removeListener(_onSearchChanged);
    _search.dispose();
    _searchFocus.removeListener(_onSearchFocusChanged);
    _searchFocus.dispose();
    _ownScroll?.dispose();
    super.dispose();
  }

  void _onTimelineChanged() {
    if (!mounted) return;
    final nextSupported = _canTimeline;
    if (nextSupported == _lastTimelineSupported) return;
    _lastTimelineSupported = nextSupported;
    widget.controller.setVisibleFor(this, widget.visible && _effectiveMode == TeamFlowMode.byRequirement);
    setState(() {});
  }

  void _setMode(TeamFlowMode next) {
    if (_mode == next) return;
    setState(() => _mode = next);
    widget.prefs?.setTeamFlowMode(widget.controller.teamId, next.name, serverId: widget.serverId);
    widget.controller.setVisibleFor(this, widget.visible && _effectiveMode == TeamFlowMode.byRequirement);
  }

  void _loadPrefs() {
    final prefs = widget.prefs;
    final teamId = widget.controller.teamId;
    if (prefs == null) return;
    _savedCompact = prefs.teamFlowCompact(teamId);
    _expanded = {...prefs.teamFlowExpanded(teamId)};
    _mode = teamFlowModeFromName(prefs.teamFlowMode(teamId, serverId: widget.serverId));
  }

  /// 捲動閱讀中未凍結而背景重取造成排序變動時，以畫面上最上方可見需求列為錨點修正捲動偏移。
  ({String id, double dy})? _captureTopVisibleAnchor() {
    if (!_scroll.hasClients || _scroll.offset <= 0 || _lastRenderedReqIds.isEmpty) return null;
    final scrollBox = _scroll.position.context.notificationContext?.findRenderObject() as RenderBox?;
    final viewportTop = scrollBox != null && scrollBox.hasSize ? scrollBox.localToGlobal(Offset.zero).dy : 0.0;
    String? bestId;
    double? bestDy;
    for (final id in _lastRenderedReqIds) {
      final box = _rowKeys[id]?.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize || !box.attached) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      final bottom = top + box.size.height;
      if (bottom > viewportTop + 4) {
        bestId = id;
        bestDy = top;
        break;
      }
    }
    return bestId != null && bestDy != null ? (id: bestId, dy: bestDy) : null;
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final snapshot = widget.controller.snapshot;
    if (snapshot != null && _expanded.isNotEmpty) {
      final validIds = {for (final r in snapshot.requirements) r.id};
      if (_expanded.any((id) => !validIds.contains(id))) {
        _expanded = _expanded.intersection(validIds);
        widget.prefs?.setTeamFlowExpanded(widget.controller.teamId, _expanded);
      }
    }
    if (snapshot != null && _activeDecisionWaitId != null) {
      final stillOpen = snapshot.waits.any((w) => w.id == _activeDecisionWaitId && w.state == 'open');
      if (!stillOpen) _activeDecisionWaitId = null;
    }
    if (snapshot != null && _selectedMemberId != null && snapshot.memberById(_selectedMemberId!) == null) {
      _selectedMemberId = null;
    }
    final anchor = (_pinnedOrder == null && snapshot != null) ? _captureTopVisibleAnchor() : null;
    final prevIds = _lastRenderedReqIds;
    setState(() {});
    if (anchor != null && snapshot != null) {
      final nextIds = [
        for (final r in filterFlowRequirements(
          snapshot,
          attentionOnly: _attentionOnly,
          query: _query,
          memberId: _selectedMemberId,
        ))
          r.id,
      ];
      if (!listEquals(prevIds, nextIds)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scroll.hasClients) return;
          final box = _rowKeys[anchor.id]?.currentContext?.findRenderObject() as RenderBox?;
          if (box == null || !box.hasSize || !box.attached) return;
          final afterDy = box.localToGlobal(Offset.zero).dy;
          final delta = afterDy - anchor.dy;
          if (delta.abs() > 0.5) {
            final target = (_scroll.offset + delta).clamp(
              _scroll.position.minScrollExtent,
              _scroll.position.maxScrollExtent,
            );
            _scroll.jumpTo(target);
          }
        });
      }
    }
  }

  void _onSearchChanged() {
    final next = _search.text;
    if (next == _query) return;
    if (next.isNotEmpty) _freezeOrderIfNeeded();
    setState(() {
      _query = next;
      _maybeAutoUnfreeze();
    });
  }

  void _onSearchFocusChanged() {
    if (_searchFocus.hasFocus) {
      _freezeOrderIfNeeded();
    } else if (_pinnedOrder != null) {
      setState(_maybeAutoUnfreeze);
    }
  }

  GlobalKey _keyForReq(String id) => _rowKeys.putIfAbsent(id, () => GlobalKey(debugLabel: 'flow-row:$id'));

  GlobalKey _keyForNode(String id) => _nodeKeys.putIfAbsent(id, () => GlobalKey(debugLabel: 'flow-node:$id'));

  void _freezeOrderIfNeeded() {
    if (_pinnedOrder != null) return;
    final snap = widget.controller.snapshot;
    if (snap == null || snap.requirements.isEmpty) return;
    _pinnedOrder = [for (final r in orderFlowRequirements(snap.requirements)) r.id];
    _expandedAtFreeze = {..._expanded};
  }

  /// 當展開集合回到凍結前、搜尋為空且失焦、篩選關閉時，自動解除行序凍結。
  void _maybeAutoUnfreeze() {
    if (_pinnedOrder == null) return;
    if (_searchFocus.hasFocus || _query.isNotEmpty || _attentionOnly || _selectedMemberId != null) return;
    if (_expandedAtFreeze == null || setEquals(_expanded, _expandedAtFreeze)) {
      _pinnedOrder = null;
      _expandedAtFreeze = null;
    }
  }

  void _toggleMemberFilter(String memberId) {
    final next = _selectedMemberId == memberId ? null : memberId;
    if (next != null) _freezeOrderIfNeeded();
    setState(() {
      _selectedMemberId = next;
      _maybeAutoUnfreeze();
    });
  }

  void _toggleExpand(String reqId) {
    _freezeOrderIfNeeded();
    _anchorReqId = reqId;
    setState(() {
      if (!_expanded.remove(reqId)) {
        _expanded.add(reqId);
      }
      _maybeAutoUnfreeze();
    });
    widget.prefs?.setTeamFlowExpanded(widget.controller.teamId, _expanded);
  }

  void _setCompact(bool compact) {
    final anchor = _anchorReqId ?? (_expanded.isNotEmpty ? _expanded.first : null);
    setState(() => _savedCompact = compact);
    widget.prefs?.setTeamFlowCompact(widget.controller.teamId, compact);
    if (anchor != null) _keepAnchorVisible(anchor);
  }

  void _unfreezeOrder() {
    final anchor = _anchorReqId ?? (_expanded.isNotEmpty ? _expanded.first : null);
    setState(() {
      _pinnedOrder = null;
      _expandedAtFreeze = null;
    });
    if (anchor != null) _keepAnchorVisible(anchor);
  }

  void _refreshAndUnfreeze() {
    setState(() {
      _pinnedOrder = null;
      _expandedAtFreeze = null;
    });
    unawaited(widget.controller.load());
  }

  /// 點擊全域提醒中的受影響需求（含被篩選隱藏的需求）時，清除篩選與搜尋、展開該需求並捲動定位。
  void _jumpToRequirement(String reqId) {
    final snap = widget.controller.snapshot;
    if (snap == null || snap.requirementById(reqId) == null) return;
    final currentlyVisible = filterFlowRequirements(
      snap,
      attentionOnly: _attentionOnly,
      query: _query,
      memberId: _selectedMemberId,
      pinnedOrder: _pinnedOrder,
    ).any((r) => r.id == reqId);
    setState(() {
      if (!currentlyVisible) {
        _attentionOnly = false;
        _query = '';
        _selectedMemberId = null;
        _search.clear();
        _pinnedOrder = null;
        _expandedAtFreeze = null;
      }
      _expanded.add(reqId);
      _anchorReqId = reqId;
    });
    widget.prefs?.setTeamFlowExpanded(widget.controller.teamId, _expanded);
    _keepAnchorVisible(reqId);
  }

  void _keepAnchorVisible(String reqId) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _rowKeys[reqId]?.currentContext;
      if (ctx != null) {
        unawaited(
          Scrollable.ensureVisible(
            ctx,
            duration: const Duration(milliseconds: 180),
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
          ),
        );
      }
    });
  }

  /// 點擊流程內節點連結（同需求依賴、步驟關聯任務、下一步或分支節點）時，展開所屬需求並捲動高亮目標節點；
  /// 同時保留外部傳入的 [TeamFlowView.onOpenNode] 回呼，使真實 App 與元件測試一致可點。
  void _openNode(String nodeId) {
    widget.onOpenNode?.call(nodeId);
    final snap = widget.controller.snapshot;
    if (snap == null) return;
    FlowRequirement? ownerReq;
    for (final r in snap.requirements) {
      if (r.nodeById(nodeId) != null) {
        ownerReq = r;
        break;
      }
    }
    final inUnowned = ownerReq == null && snap.unowned.any((n) => n.id == nodeId);
    if (ownerReq == null && !inUnowned) return;

    _highlightTimer?.cancel();
    if (ownerReq != null) {
      final reqId = ownerReq.id;
      final currentlyVisible = filterFlowRequirements(
        snap,
        attentionOnly: _attentionOnly,
        query: _query,
        memberId: _selectedMemberId,
        pinnedOrder: _pinnedOrder,
      ).any((r) => r.id == reqId);
      setState(() {
        if (!currentlyVisible) {
          _attentionOnly = false;
          _query = '';
          _selectedMemberId = null;
          _search.clear();
          _pinnedOrder = null;
          _expandedAtFreeze = null;
        }
        _expanded.add(reqId);
        _anchorReqId = reqId;
        _highlightedNodeId = nodeId;
      });
      widget.prefs?.setTeamFlowExpanded(widget.controller.teamId, _expanded);
    } else {
      setState(() => _highlightedNodeId = nodeId);
    }
    _highlightTimer = Timer(const Duration(seconds: 2), () {
      if (mounted && _highlightedNodeId == nodeId) {
        setState(() => _highlightedNodeId = null);
      }
    });
    final fallbackReqId = ownerReq?.id;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final nodeCtx = _nodeKeys[nodeId]?.currentContext;
      if (nodeCtx != null) {
        unawaited(
          Scrollable.ensureVisible(
            nodeCtx,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            alignment: 0.28,
          ),
        );
      } else if (fallbackReqId != null) {
        _keepAnchorVisible(fallbackReqId);
      }
    });
  }

  /// 打開或切換共同等待的決策面板；非共同等待（提問卡、審批、看守、受阻）一律只定位原討論，不在流程頁提交。
  void _openWait(String waitId, {bool toggle = false}) {
    widget.onOpenWait?.call(waitId);
    final snap = widget.controller.snapshot;
    if (snap == null) return;
    final wait = snap.waitById(waitId);
    if (wait == null) return;
    if (wait.isShared) {
      final nextId = (toggle && _activeDecisionWaitId == wait.id) ? null : wait.id;
      setState(() => _activeDecisionWaitId = nextId);
      if (nextId != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final ctx = _decisionPanelKey.currentContext;
          if (ctx != null) {
            unawaited(
              Scrollable.ensureVisible(
                ctx,
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                alignment: 0.05,
              ),
            );
          }
        });
      }
      return;
    }
    if (widget.onOpenWait == null) {
      if (widget.onLocateWait != null &&
          (wait.action != null || wait.sourceApprovalId != null || wait.sourceNodeId != null)) {
        widget.onLocateWait!(wait);
      } else if (wait.action?.kind == 'locate' &&
          wait.action?.sessionId != null &&
          wait.action!.sessionId!.isNotEmpty &&
          widget.onLocate != null) {
        widget.onLocate!(wait.action!.sessionId!, wait.action!.seq);
      }
    }
  }

  void _resolveWait(FlowWait wait, FlowWaitOption option) {
    unawaited(widget.controller.resolveWait(wait, option, onControlDenied: widget.onControlDenied));
  }

  void _retryWaitFeedback(FlowSnapshot snapshot, FlowWaitFeedback feedback) {
    final wid = feedback.waitId;
    final oid = feedback.optionId;
    if (wid == null || oid == null) return;
    final wait = snapshot.waitById(wid);
    if (wait == null) return;
    final option = wait.options.where((o) => o.id == oid).firstOrNull;
    if (option == null) return;
    _resolveWait(wait, option);
  }

  bool _orderDrifted(FlowSnapshot snapshot) {
    final pinned = _pinnedOrder;
    if (pinned == null) return false;
    final naturalIds = [for (final r in orderFlowRequirements(snapshot.requirements)) r.id];
    final currentIds = [for (final r in orderFlowRequirements(snapshot.requirements, pinnedOrder: pinned)) r.id];
    return !listEquals(naturalIds, currentIds);
  }

  Widget? _buildModeSwitch() {
    if (!_canTimeline) return null;
    return _FlowModeSwitch(value: _effectiveMode, onSelect: _setMode);
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    if (controller.unsupported) {
      return _UnsupportedFlowView(onOpenUpdate: widget.onOpenUpdate);
    }
    if (_effectiveMode == TeamFlowMode.byTime && widget.timeline != null) {
      return LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 760;
          final k = cssPx(context);
          return SingleChildScrollView(
            key: const ValueKey('team-flow-scroll'),
            controller: _scroll,
            padding: EdgeInsets.fromLTRB(12 * k, 8 * k, 12 * k, 20 * k),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1180),
                child: TeamTimelineView(
                  controller: widget.timeline!,
                  visible: widget.visible,
                  wide: wide,
                  prefs: widget.prefs,
                  serverId: widget.serverId,
                  leadingToolbar: _buildModeSwitch(),
                  onOpenTask: widget.onOpenTask,
                  onOpenProcess: widget.onOpenProcess,
                  onOpenWait: widget.onOpenTimelineWait,
                  onOpenVerify: widget.onOpenTimelineVerify,
                  onOpenMember: widget.onOpenMember,
                ),
              ),
            ),
          );
        },
      );
    }
    if (controller.unauthorized && controller.snapshot == null) {
      return const _FlowMessageState(icon: TapIcon.shieldOff, title: '没有权限查看流程', body: '此网页来源未获允许查看该团队的流程。');
    }
    final snapshot = controller.snapshot;
    if (snapshot == null) {
      if (controller.loading) {
        return const _FlowMessageState(icon: TapIcon.layers, title: '正在读取流程…', body: '正在从执行内核获取当前团队的需求、阶段与等待状态。');
      }
      if (controller.error != null) {
        return _FlowMessageState(
          icon: TapIcon.circleAlert,
          title: '读取流程失败',
          body: controller.error!,
          actionLabel: '重新读取',
          onAction: () => unawaited(controller.load()),
        );
      }
      return const _FlowMessageState(icon: TapIcon.layers, title: '正在准备流程视图…', body: '请稍候。');
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 760;
        final c = TapTheme.colorsOf(context);
        final k = cssPx(context);
        final stats = computeFlowStats(snapshot);
        final activeMembers = flowActiveMembers(snapshot);
        final memberItems = <FlowActiveMemberItem>[
          ...activeMembers,
          if (_selectedMemberId != null && !activeMembers.any((m) => m.memberId == _selectedMemberId))
            if (snapshot.memberById(_selectedMemberId!) case final selectedMember?)
              FlowActiveMemberItem(
                memberId: selectedMember.memberId,
                name: selectedMember.name.isNotEmpty ? selectedMember.name : selectedMember.memberId,
                agent: selectedMember.agent,
                executing: false,
              ),
        ];
        final showMembersBar = memberItems.isNotEmpty && (wide || _mobileMembersExpanded || _selectedMemberId != null);
        final pendingWaits = sortedUserPendingWaits(snapshot);
        final compact = flowDefaultCompact(snapshot, savedCompact: _savedCompact);
        final filtered = filterFlowRequirements(
          snapshot,
          attentionOnly: _attentionOnly,
          query: _query,
          memberId: _selectedMemberId,
          pinnedOrder: _pinnedOrder,
        );
        _lastRenderedReqIds = [for (final r in filtered) r.id];
        final visibleReqIds = {for (final r in filtered) r.id};
        final readErrorGaps = flowReadErrorGapNotes(snapshot);
        final structuralGaps = flowStructuralGapNotes(snapshot);
        final canCollapseEmpty = flowShouldCollapseEmptyStages(snapshot);
        final collapseEmpty = canCollapseEmpty && !_forceExpandEmptyStages;
        final columns = flowDesktopColumns(snapshot, collapseEmptyStages: collapseEmpty);
        final actionsDisabled = controller.actionsDisabled;
        final drifted = _orderDrifted(snapshot);
        final waitFeedback = controller.waitFeedback;
        final activeDecisionWait = _activeDecisionWaitId == null
            ? null
            : pendingWaits.where((w) => w.id == _activeDecisionWaitId && w.isShared).firstOrNull;
        final nowMs = snapshot.asOf > 0 ? snapshot.asOf : clock.now().millisecondsSinceEpoch;
        final showStatusBanner =
            controller.isStaleOrOffline ||
            controller.error != null ||
            snapshot.access.hiddenCount > 0 ||
            readErrorGaps.isNotEmpty;

        return SingleChildScrollView(
          key: const ValueKey('team-flow-scroll'),
          controller: _scroll,
          padding: EdgeInsets.fromLTRB(12 * k, 8 * k, 12 * k, 20 * k),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1180),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  if (showStatusBanner)
                    _FlowStatusBanner(
                      controller: controller,
                      access: snapshot.access,
                      readErrorGaps: readErrorGaps,
                      onRetry: () => unawaited(controller.load()),
                    ),
                  // 三個數字收成一行輕量摘要（手機 1–2 行），扣除重複等待後附可點的團隊異常差額入口。
                  _FlowStatsStrip(
                    snapshot: snapshot,
                    stats: stats,
                    wide: wide,
                    hasActiveMembers: memberItems.isNotEmpty,
                    mobileMembersExpanded: _mobileMembersExpanded || _selectedMemberId != null,
                    onToggleMobileMembers: () => setState(() => _mobileMembersExpanded = !_mobileMembersExpanded),
                    teamPendingCount: widget.teamPendingCount,
                    teamPendingItems: widget.teamPendingItems,
                    onOpenTeamPending: widget.onOpenTeamPending,
                  ),
                  // 方案 5：執行中成員快覽條（電腦常駐於摘要下方；手機預設收在摘要「执行中 N 人」內，點擊才展開）。
                  if (showMembersBar)
                    _FlowActiveMembersBar(
                      items: memberItems,
                      selectedMemberId: _selectedMemberId,
                      onToggleMember: _toggleMemberFilter,
                    ),
                  if (waitFeedback != null)
                    TeamFlowWaitFeedbackBanner(
                      feedback: waitFeedback,
                      onDismiss: controller.clearWaitFeedback,
                      onTakeLeaderControl: widget.onTakeLeaderControl,
                      onRetry: (waitFeedback.canRetry && !actionsDisabled && !controller.isResolvingWait)
                          ? () => _retryWaitFeedback(snapshot, waitFeedback)
                          : null,
                    ),
                  // 全域「待你决定」緊湊琥珀橫條，多件時一件一行，不隨篩選消失（可點跳轉篩選外需求或展開共同等待決策面板）。
                  if (pendingWaits.isNotEmpty)
                    _GlobalPendingAlertsBar(
                      snapshot: snapshot,
                      waits: pendingWaits,
                      visibleReqIds: visibleReqIds,
                      wide: wide,
                      actionsDisabled: actionsDisabled,
                      activeDecisionWaitId: activeDecisionWait?.id,
                      onOpenNode: _openNode,
                      onJumpRequirement: _jumpToRequirement,
                      onToggleSharedWait: (id) => _openWait(id, toggle: true),
                      onOpenWait: widget.onOpenWait,
                      onLocateWait: widget.onLocateWait,
                      onLocate: widget.onLocate,
                    ),
                  if (activeDecisionWait != null)
                    KeyedSubtree(
                      key: _decisionPanelKey,
                      child: TeamFlowDecisionPanel(
                        snapshot: snapshot,
                        wait: activeDecisionWait,
                        nowMs: nowMs,
                        wide: wide,
                        actionsDisabled: actionsDisabled,
                        leaderControlAvailable: widget.leaderControlAvailable,
                        resolving: controller.resolvingWaitId == activeDecisionWait.id,
                        resolvingOptionId: controller.resolvingWaitId == activeDecisionWait.id
                            ? controller.resolvingOptionId
                            : null,
                        feedback: waitFeedback,
                        onClose: () => setState(() => _activeDecisionWaitId = null),
                        onOpenNode: _openNode,
                        onJumpRequirement: _jumpToRequirement,
                        onResolve: _resolveWait,
                        onTakeLeaderControl: widget.onTakeLeaderControl,
                        onLocateWait: widget.onLocateWait,
                        onLocate: widget.onLocate,
                      ),
                    ),
                  _FlowToolbar(
                    leading: _buildModeSwitch(),
                    totalCount: snapshot.requirements.length,
                    attentionCount: stats.attentionRequirements,
                    attentionOnly: _attentionOnly,
                    compact: compact,
                    loading: controller.loading,
                    orderDrifted: drifted,
                    hasStructuralGaps: structuralGaps.isNotEmpty,
                    gapNotesExpanded: _gapNotesExpanded,
                    searchController: _search,
                    searchFocus: _searchFocus,
                    wide: wide,
                    onAttentionChanged: (next) {
                      if (next) _freezeOrderIfNeeded();
                      setState(() {
                        _attentionOnly = next;
                        _maybeAutoUnfreeze();
                      });
                    },
                    onClearSearch: () {
                      _search.clear();
                      setState(() {
                        _query = '';
                        _maybeAutoUnfreeze();
                      });
                    },
                    onCompactChanged: _setCompact,
                    onUnfreezeOrder: _unfreezeOrder,
                    onToggleGapNotes: () => setState(() => _gapNotesExpanded = !_gapNotesExpanded),
                    onRefresh: _refreshAndUnfreeze,
                  ),
                  if (_gapNotesExpanded && structuralGaps.isNotEmpty) _GapNotesDisclosure(notes: structuralGaps),
                  if (snapshot.requirements.isEmpty)
                    const _InlineEmptyCard(title: '尚无开放的需求', body: '有新的需求或批次启动后，将在此按阶段展示进展。')
                  else if (filtered.isEmpty)
                    _InlineEmptyCard(
                      title: '没有符合筛选条件的需求',
                      body: '请调整筛选条件或清除搜索关键词。',
                      actionLabel: '清除筛选',
                      onAction: () {
                        _search.clear();
                        setState(() {
                          _attentionOnly = false;
                          _query = '';
                          _selectedMemberId = null;
                          _maybeAutoUnfreeze();
                        });
                      },
                    )
                  else if (wide)
                    // 方案 3：電腦版改為單一外框泳道表與細分隔線，告別方框套方框。
                    ClipRRect(
                      key: const ValueKey('team-flow-desktop-table'),
                      borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                      child: Container(
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                          border: Border.all(color: c.border, width: k),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _DesktopStageHeader(
                              columns: columns,
                              canToggleEmpty: canCollapseEmpty,
                              collapsedEmpty: collapseEmpty,
                              onToggleEmpty: () => setState(() => _forceExpandEmptyStages = !_forceExpandEmptyStages),
                            ),
                            for (var i = 0; i < filtered.length; i++)
                              KeyedSubtree(
                                key: _keyForReq(filtered[i].id),
                                child: TeamFlowRow(
                                  snapshot: snapshot,
                                  requirement: filtered[i],
                                  columns: columns,
                                  collapseEmptyStages: collapseEmpty,
                                  wide: true,
                                  compact: compact,
                                  expanded: _expanded.contains(filtered[i].id),
                                  actionsDisabled: actionsDisabled,
                                  isLast: i == filtered.length - 1,
                                  onToggleExpand: () => _toggleExpand(filtered[i].id),
                                  nodeKeyFor: _keyForNode,
                                  highlightedNodeId: _highlightedNodeId,
                                  onOpenNode: _openNode,
                                  onOpenWait: _openWait,
                                  onLocateWait: widget.onLocateWait,
                                  onAskLeader: widget.onAskLeader,
                                  onLocate: widget.onLocate,
                                  onOpenMember: widget.onOpenMember,
                                  onJumpRequirement: _jumpToRequirement,
                                ),
                              ),
                          ],
                        ),
                      ),
                    )
                  else
                    for (final req in filtered)
                      KeyedSubtree(
                        key: _keyForReq(req.id),
                        child: TeamFlowRow(
                          snapshot: snapshot,
                          requirement: req,
                          columns: columns,
                          collapseEmptyStages: collapseEmpty,
                          wide: false,
                          compact: compact,
                          expanded: _expanded.contains(req.id),
                          actionsDisabled: actionsDisabled,
                          onToggleExpand: () => _toggleExpand(req.id),
                          nodeKeyFor: _keyForNode,
                          highlightedNodeId: _highlightedNodeId,
                          onOpenNode: _openNode,
                          onOpenWait: _openWait,
                          onLocateWait: widget.onLocateWait,
                          onAskLeader: widget.onAskLeader,
                          onLocate: widget.onLocate,
                          onOpenMember: widget.onOpenMember,
                          onJumpRequirement: _jumpToRequirement,
                        ),
                      ),
                  if (snapshot.unowned.isNotEmpty)
                    _UnownedTasksSection(
                      snapshot: snapshot,
                      nodes: snapshot.unowned,
                      actionsDisabled: actionsDisabled,
                      nodeKeyFor: _keyForNode,
                      highlightedNodeId: _highlightedNodeId,
                      onOpenNode: _openNode,
                      onOpenWait: _openWait,
                      onLocateWait: widget.onLocateWait,
                      onLocate: widget.onLocate,
                      onOpenMember: widget.onOpenMember,
                      onJumpRequirement: _jumpToRequirement,
                    ),
                  if (snapshot.ended.count > 0 || snapshot.ended.requirements.isNotEmpty)
                    _EndedRequirementsSection(
                      snapshot: snapshot,
                      ended: snapshot.ended,
                      expanded: _endedExpanded,
                      onToggle: () => setState(() => _endedExpanded = !_endedExpanded),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _UnsupportedFlowView extends StatelessWidget {
  const _UnsupportedFlowView({this.onOpenUpdate});

  final VoidCallback? onOpenUpdate;

  @override
  Widget build(BuildContext context) {
    return _FlowMessageState(
      key: const ValueKey('team-flow-unsupported'),
      icon: TapIcon.cloudDownload,
      title: '需要更新内核',
      body: '当前连接的执行内核尚未支持团队流程视图。更新执行内核后，即可按需求查看各阶段进展、返工链与待处理事项。',
      actionLabel: onOpenUpdate != null ? '前往更新' : null,
      primaryAction: true,
      onAction: onOpenUpdate,
    );
  }
}

class _FlowMessageState extends StatelessWidget {
  const _FlowMessageState({
    super.key,
    required this.icon,
    required this.title,
    required this.body,
    this.actionLabel,
    this.primaryAction = false,
    this.onAction,
  });

  final TapIcon icon;
  final String title;
  final String body;
  final String? actionLabel;
  final bool primaryAction;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Center(
      child: SingleChildScrollView(
        padding: EdgeInsets.all(20 * k),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Container(
            padding: EdgeInsets.all(20 * k),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              border: Border.all(color: c.border, width: k),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              spacing: 10 * k,
              children: [
                TapIconView(icon, size: 24 * k, color: c.mutedFg),
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: TapText.sans(14.0, weight: FontWeight.w600, color: c.fg),
                ),
                Text(
                  body,
                  textAlign: TextAlign.center,
                  style: TapText.sans(12.0, height: 18.0, color: c.mutedFg),
                ),
                if (actionLabel != null && onAction != null)
                  Padding(
                    padding: EdgeInsets.only(top: 4 * k),
                    child: TapButton(
                      label: actionLabel!,
                      primary: primaryAction,
                      outline: !primaryAction,
                      onPressed: onAction,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 頂部狀態橫幅：
/// 僅於斷線、超過 60 秒未同步、讀取失敗或真正讀取異常缺口時出現；一律採說明灰（不用琥珀）。
class _FlowStatusBanner extends StatelessWidget {
  const _FlowStatusBanner({
    required this.controller,
    required this.access,
    required this.readErrorGaps,
    required this.onRetry,
  });

  final TeamFlowController controller;
  final FlowAccess access;
  final List<String> readErrorGaps;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final hasError = controller.error != null;
    final staleOrOffline = controller.isStaleOrOffline;
    final canRetry = staleOrOffline || hasError || readErrorGaps.isNotEmpty;
    final syncedLabel = _formatHm(controller.lastSyncedAt);

    final parts = <String>[
      if (controller.isOffline) ...[
        '连接已断开，已停用操作',
        if (syncedLabel != null) '最后同步 $syncedLabel',
      ] else if (hasError) ...[
        // 已有快照時讀取失敗固定寫「读取失败 · 最后同步 hh:mm」，不外露後端錯誤原文，也不被超過 60 秒蓋掉。
        '读取失败',
        if (syncedLabel != null) '最后同步 $syncedLabel',
      ] else if (controller.isStale) ...[
        '流程数据超过 60 秒未同步，已停用操作',
        if (syncedLabel != null) '最后同步 $syncedLabel',
      ],
      ...readErrorGaps,
      if (access.hiddenCount > 0) '另有 ${access.hiddenCount} 项因权限限制未显示',
    ];

    return Container(
      key: const ValueKey('team-flow-status-banner'),
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
      decoration: BoxDecoration(
        color: c.muted,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        spacing: 8 * k,
        children: [
          TapIconView(
            controller.isOffline ? TapIcon.wifiOff : (hasError ? TapIcon.circleAlert : TapIcon.info),
            size: 13.5 * k,
            color: c.mutedFg,
          ),
          Expanded(
            child: Text(parts.join(' · '), style: TapText.sans(11.4, height: 16.0, color: c.fg2)),
          ),
          if (canRetry)
            TapButton(label: '重新同步', small: true, outline: true, onPressed: controller.loading ? null : onRetry),
        ],
      ),
    );
  }
}

/// 三個統計數字併成一行輕量摘要（手機自然折為 1–2 行），直接採用伺服器 `summary` 口徑。
class _FlowStatsStrip extends StatelessWidget {
  const _FlowStatsStrip({
    required this.snapshot,
    required this.stats,
    required this.wide,
    required this.hasActiveMembers,
    required this.mobileMembersExpanded,
    required this.onToggleMobileMembers,
    this.teamPendingCount,
    this.teamPendingItems,
    this.onOpenTeamPending,
  });

  final FlowSnapshot snapshot;
  final FlowComputedStats stats;
  final bool wide;
  final bool hasActiveMembers;
  final bool mobileMembersExpanded;
  final VoidCallback onToggleMobileMembers;
  final int? teamPendingCount;
  final List<TeamPendingItem>? teamPendingItems;
  final VoidCallback? onOpenTeamPending;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final otherPending = flowOtherPendingCount(
      snapshot: snapshot,
      stats: stats,
      teamPendingItems: teamPendingItems,
      teamPendingCount: teamPendingCount,
    );
    final pendingSub = _pendingSubText(stats);
    final membersStat = (!wide && hasActiveMembers)
        ? TeamTap(
            key: const ValueKey('flow-stat:members-toggle'),
            label:
                '${mobileMembersExpanded ? '收起' : '展开'}执行中与排队成员（执行中 ${stats.executingMembers} 人'
                '${stats.queuedMembers > 0 ? '，排队 ${stats.queuedMembers} 人' : ''}）',
            onTap: onToggleMobileMembers,
            radius: TapSizes.radiusSm * k,
            child: Container(
              key: const ValueKey('flow-stat:members'),
              padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 1.5 * k),
              decoration: BoxDecoration(
                color: mobileMembersExpanded ? c.brandSoft : c.muted,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                spacing: 4 * k,
                children: [
                  _InlineStat(
                    label: '执行中',
                    value: '${stats.executingMembers} 人',
                    sub: stats.queuedMembers > 0 ? '排队 ${stats.queuedMembers} 人' : null,
                    tone: stats.executingMembers > 0 ? c.brand : c.fg,
                  ),
                  TapIconView(
                    mobileMembersExpanded ? TapIcon.chevronUp : TapIcon.chevronDown,
                    size: 11.5 * k,
                    color: mobileMembersExpanded ? c.brand : c.mutedFg,
                  ),
                ],
              ),
            ),
          )
        : _InlineStat(
            key: const ValueKey('flow-stat:members'),
            label: '执行中成员',
            value: '${stats.executingMembers}',
            sub: stats.queuedMembers > 0 ? '排队 ${stats.queuedMembers} 人' : null,
            tone: stats.executingMembers > 0 ? c.brand : c.fg,
          );

    return Wrap(
      key: const ValueKey('team-flow-stats'),
      spacing: 10 * k,
      runSpacing: 4 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _InlineStat(
          key: const ValueKey('flow-stat:open'),
          label: '开放需求',
          value: '${stats.openRequirements}',
          sub: stats.unownedTasks > 0 ? '未归属 ${stats.unownedTasks}' : null,
          tone: c.fg,
        ),
        _StatDot(color: c.border),
        membersStat,
        _StatDot(color: c.border),
        _InlineStat(
          key: const ValueKey('flow-stat:pending'),
          label: '待你决定',
          value: '${stats.userPendingItems} 件',
          sub: pendingSub,
          tone: stats.userPendingItems > 0 ? c.warning : c.fg,
          amberPill: stats.userPendingItems > 0,
        ),
        if (snapshot.capabilities.blockedReasons && stats.blocked != null) ...[
          _StatDot(color: c.border),
          _InlineStat(
            key: const ValueKey('flow-stat:blocked'),
            label: '受阻',
            value: '${stats.blocked!.explicit} 件',
            sub: _blockedSubText(stats.blocked!),
            tone: stats.blocked!.explicit > 0 ? c.destructive : c.fg,
          ),
        ],
        if (otherPending > 0)
          onOpenTeamPending != null
              ? TeamTap(
                  key: const ValueKey('flow-stat:other-pending'),
                  label: '另有 $otherPending 项异常，前往团队动态查看',
                  onTap: onOpenTeamPending,
                  radius: TapSizes.radiusXs * k,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 1 * k),
                    child: Text(
                      '另有 $otherPending 项异常，见「团队动态」›',
                      style: TapText.sans(11.0, weight: FontWeight.w500, color: c.fg2),
                    ),
                  ),
                )
              : Text(
                  '另有 $otherPending 项异常，见「团队动态」',
                  key: const ValueKey('flow-stat:other-pending'),
                  style: TapText.sans(11.0, color: c.mutedFg),
                ),
      ],
    );
  }
}

class _StatDot extends StatelessWidget {
  const _StatDot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Container(
      width: 3 * k,
      height: 3 * k,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}

class _InlineStat extends StatelessWidget {
  const _InlineStat({
    super.key,
    required this.label,
    required this.value,
    required this.tone,
    this.sub,
    this.amberPill = false,
  });

  final String label;
  final String value;
  final Color tone;
  final String? sub;
  final bool amberPill;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      spacing: 4 * k,
      children: [
        Text(label, style: TapText.sans(11.6, color: amberPill ? c.warning : c.mutedFg)),
        Text(
          value,
          style: TapText.sans(12.6, weight: FontWeight.w700, color: tone),
        ),
        if (sub != null) Text('（$sub）', style: TapText.sans(10.8, color: c.mutedFg)),
      ],
    );
    if (!amberPill) return row;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2 * k),
      decoration: BoxDecoration(color: c.warningSoft, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      child: row,
    );
  }
}

/// 方案 5：頂部「執行中成員快覽條」（風格沿用「面板 → 概览」的像素角色與狀態點）：
/// 只列目前執行中與排隊的成員，點擊按該成員篩選需求，再點取消。
class _FlowActiveMembersBar extends StatelessWidget {
  const _FlowActiveMembersBar({required this.items, required this.selectedMemberId, required this.onToggleMember});

  final List<FlowActiveMemberItem> items;
  final String? selectedMemberId;
  final ValueChanged<String> onToggleMember;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    return Wrap(
      key: const ValueKey('team-flow-active-members'),
      spacing: 6 * k,
      runSpacing: 5 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final item in items)
          () {
            final selected = selectedMemberId == item.memberId;
            final dotColor = selected
                ? c.brand
                : item.executing
                ? c.brand
                : c.mutedFg;
            final fg = selected
                ? c.brand
                : item.executing
                ? c.fg
                : c.mutedFg;
            final bg = selected
                ? c.brandSoft
                : item.executing
                ? c.surface
                : c.muted;
            final border = selected
                ? mix(c.brand, 0.45, c.border)
                : item.executing
                ? c.border
                : const Color(0x00000000);
            final detail = item.detailText();
            final actionHint = selected ? '已选中，点击取消筛选' : '点击按该成员筛选需求';

            return TitleTip(
              message: '${item.name} · $detail · $actionHint',
              child: TeamTap(
                key: ValueKey('flow-member-chip:${item.memberId}'),
                label: '按成员 ${item.name} 筛选需求（$detail，$actionHint）',
                onTap: () => onToggleMember(item.memberId),
                radius: TapSizes.radiusPill,
                child: Container(
                  padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 3 * k),
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                    border: border.a > 0 ? Border.all(color: border, width: k) : null,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    spacing: 5 * k,
                    children: [
                      if (item.agent.isNotEmpty)
                        Opacity(
                          opacity: item.executing || selected ? 1.0 : 0.65,
                          child: Container(
                            width: 16 * k,
                            height: 16 * k,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: selected ? mix(c.brand, 0.14, c.bg) : c.muted,
                              borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                            ),
                            child: AgentIcon(item.agent, size: 11.5 * k),
                          ),
                        ),
                      Container(
                        width: 5 * k,
                        height: 5 * k,
                        decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
                      ),
                      Text(
                        item.chipLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(
                          11.0,
                          height: 15.0,
                          weight: selected || item.executing ? FontWeight.w500 : FontWeight.w400,
                          color: fg,
                        ),
                      ),
                      if (selected) TapIconView(TapIcon.x, size: 10.5 * k, color: c.brand),
                    ],
                  ),
                ),
              ),
            );
          }(),
      ],
    );
  }
}

/// 全域「待你决定」緊湊琥珀橫條（不隨篩選隱藏，多件時一件一行，共同等待計 1 件並可展開決策面板）。
class _GlobalPendingAlertsBar extends StatelessWidget {
  const _GlobalPendingAlertsBar({
    required this.snapshot,
    required this.waits,
    required this.visibleReqIds,
    required this.wide,
    required this.actionsDisabled,
    required this.onOpenNode,
    required this.onJumpRequirement,
    required this.onToggleSharedWait,
    this.activeDecisionWaitId,
    this.onOpenWait,
    this.onLocateWait,
    this.onLocate,
  });

  final FlowSnapshot snapshot;
  final List<FlowWait> waits;
  final Set<String> visibleReqIds;
  final bool wide;
  final bool actionsDisabled;
  final String? activeDecisionWaitId;
  final ValueChanged<String> onOpenNode;
  final ValueChanged<String> onJumpRequirement;
  final ValueChanged<String> onToggleSharedWait;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<FlowWait>? onLocateWait;
  final void Function(String sessionId, int? seq)? onLocate;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final nowMs = snapshot.asOf > 0 ? snapshot.asOf : clock.now().millisecondsSinceEpoch;

    return Container(
      key: const ValueKey('team-flow-alerts'),
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
      decoration: BoxDecoration(
        color: c.warningSoft,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: mix(c.warning, 0.42, c.border), width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 5 * k,
        children: [
          for (var i = 0; i < waits.length; i++) ...[
            if (i > 0) Container(height: k, color: mix(c.warning, 0.25, c.border)),
            _PendingWaitStripRow(
              snapshot: snapshot,
              wait: waits[i],
              nowMs: nowMs,
              visibleReqIds: visibleReqIds,
              wide: wide,
              actionsDisabled: actionsDisabled,
              panelOpen: activeDecisionWaitId == waits[i].id,
              onOpenNode: onOpenNode,
              onJumpRequirement: onJumpRequirement,
              onToggleSharedWait: onToggleSharedWait,
              onOpenWait: onOpenWait,
              onLocateWait: onLocateWait,
              onLocate: onLocate,
            ),
          ],
        ],
      ),
    );
  }
}

class _PendingWaitStripRow extends StatelessWidget {
  const _PendingWaitStripRow({
    required this.snapshot,
    required this.wait,
    required this.nowMs,
    required this.visibleReqIds,
    required this.wide,
    required this.actionsDisabled,
    required this.panelOpen,
    required this.onOpenNode,
    required this.onJumpRequirement,
    required this.onToggleSharedWait,
    this.onOpenWait,
    this.onLocateWait,
    this.onLocate,
  });

  final FlowSnapshot snapshot;
  final FlowWait wait;
  final int nowMs;
  final Set<String> visibleReqIds;
  final bool wide;
  final bool actionsDisabled;
  final bool panelOpen;
  final ValueChanged<String> onOpenNode;
  final ValueChanged<String> onJumpRequirement;
  final ValueChanged<String> onToggleSharedWait;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<FlowWait>? onLocateWait;
  final void Function(String sessionId, int? seq)? onLocate;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final reqIds = wait.directRequirementIds;
    final directTargets = wait.directTargets;
    final potentialTargets = wait.potentialTargets;
    final outsideIds = [
      for (final id in reqIds)
        if (!visibleReqIds.contains(id)) id,
    ];
    final duration = flowWaitDurationText(wait.since, nowMs);
    final canResolve = flowWaitCanResolveOnPage(snapshot, wait);

    VoidCallback? actionCallback;
    var actionLabel = '查看';
    var showActionButton = false;
    if (wait.isShared) {
      showActionButton = true;
      actionLabel = panelOpen ? '收起' : (canResolve ? '选择' : '查看');
      if (!actionsDisabled || panelOpen) {
        actionCallback = () => onToggleSharedWait(wait.id);
      }
    } else {
      showActionButton = onOpenWait != null;
      if (!actionsDisabled) {
        if (onOpenWait != null) {
          actionCallback = () => onOpenWait!(wait.id);
          actionLabel = wait.action?.kind == 'locate' ? '查看' : '处理';
        } else if (onLocateWait != null &&
            (wait.action != null || wait.sourceApprovalId != null || wait.sourceNodeId != null)) {
          actionCallback = () => onLocateWait!(wait);
          actionLabel = '定位';
          showActionButton = true;
        } else if (wait.action?.kind == 'locate' &&
            wait.action?.sessionId != null &&
            wait.action!.sessionId!.isNotEmpty &&
            onLocate != null) {
          actionCallback = () => onLocate!(wait.action!.sessionId!, wait.action!.seq);
          actionLabel = '定位';
          showActionButton = true;
        }
      }
    }

    final optionLabels = [
      for (final opt in wait.options)
        if (opt.label.isNotEmpty) opt.label,
    ];

    final metaTags = Wrap(
      spacing: 5 * k,
      runSpacing: 3 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (wait.hasUnknownImpact)
          const _AlertMetaTag(text: '关联未知')
        else if (wait.isShared)
          for (var i = 0; i < directTargets.length; i++) ...[
            Builder(
              builder: (_) {
                final info = flowWaitTargetInfo(snapshot, directTargets[i]);
                final tap = (!actionsDisabled && !info.outsideSnapshot)
                    ? (info.nodeId != null
                          ? () => onOpenNode(info.nodeId!)
                          : (info.requirementId != null ? () => onJumpRequirement(info.requirementId!) : null))
                    : null;
                return _AlertMetaTag(
                  key: ValueKey(
                    'flow-wait-impact:${wait.id}:${directTargets[i].nodeId ?? directTargets[i].requirementId ?? i}',
                  ),
                  text: '影响 ${info.shortLabel}',
                  onTap: tap,
                );
              },
            ),
          ]
        else
          for (final id in reqIds)
            _AlertMetaTag(
              key: ValueKey('flow-wait-impact:${wait.id}:$id'),
              text: '影响 $id',
              onTap: () => onJumpRequirement(id),
            ),
        if (potentialTargets.isNotEmpty) _AlertMetaTag(text: '另有 ${potentialTargets.length} 项潜在影响'),
        if (outsideIds.isNotEmpty)
          // 「含筛选外需求」用說明灰（不用琥珀），點擊直接跳轉至第一個被篩掉的受影響需求。
          _AlertMetaTag(text: '含筛选外需求', onTap: () => onJumpRequirement(outsideIds.first)),
        if (wait.related.isNotEmpty) _AlertMetaTag(text: '合并 ${wait.related.length} 条提醒'),
        if (optionLabels.isNotEmpty && !panelOpen) _AlertMetaTag(text: '选项：${optionLabels.join(' / ')}'),
        Text(duration, style: TapText.sans(10.6, color: c.mutedFg)),
      ],
    );

    final actionButton = (showActionButton || actionCallback != null)
        ? TapButton(
            key: ValueKey('flow-wait-action:${wait.id}'),
            label: actionLabel,
            small: true,
            primary: wait.isShared && canResolve && !panelOpen && !actionsDisabled,
            outline: !(wait.isShared && canResolve && !panelOpen && !actionsDisabled),
            onPressed: actionCallback,
          )
        : null;

    return KeyedSubtree(
      key: ValueKey('flow-wait:${wait.id}'),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        spacing: 8 * k,
        children: [
          TapIconView(TapIcon.bellRing, size: 13.5 * k, color: c.warning),
          Expanded(
            child: wide
                ? Wrap(
                    spacing: 7 * k,
                    runSpacing: 3 * k,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        wait.displayLabelAt(now: nowMs, blockedReasons: snapshot.capabilities.blockedReasons),
                        style: TapText.sans(11.0, weight: FontWeight.w700, color: c.warning),
                      ),
                      Text(
                        wait.reason.isNotEmpty ? wait.reason : '等待用户决定',
                        style: TapText.sans(11.8, weight: FontWeight.w600, color: c.fg),
                      ),
                      metaTags,
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 3 * k,
                    children: [
                      Row(
                        spacing: 5 * k,
                        children: [
                          Text(
                            wait.displayLabelAt(now: nowMs, blockedReasons: snapshot.capabilities.blockedReasons),
                            style: TapText.sans(10.8, weight: FontWeight.w700, color: c.warning),
                          ),
                          Expanded(
                            child: Text(
                              wait.reason.isNotEmpty ? wait.reason : '等待用户决定',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(11.6, weight: FontWeight.w600, color: c.fg),
                            ),
                          ),
                        ],
                      ),
                      metaTags,
                    ],
                  ),
          ),
          ?actionButton,
        ],
      ),
    );
  }
}

String? _pendingSubText(FlowComputedStats stats) {
  if (stats.userPendingItems <= 0) return null;
  if (stats.userPendingTargets > 0 && stats.userPendingUnknownTargets > 0) {
    return '关联 ${stats.userPendingTargets} 项 · ${stats.userPendingUnknownTargets} 件未知';
  }
  if (stats.userPendingTargets > 0) return '关联 ${stats.userPendingTargets} 项';
  if (stats.userPendingUnknownTargets > 0) return '关联未知';
  return null;
}

String? _blockedSubText(FlowSummaryBlocked blocked) {
  final parts = <String>[
    if (blocked.unclassified > 0) '未分类 ${blocked.unclassified} 件',
    if (blocked.waitingUser > 0) '等待用户 ${blocked.waitingUser} 件已计入待你决定',
  ];
  return parts.isEmpty ? null : parts.join(' · ');
}

class _AlertMetaTag extends StatelessWidget {
  const _AlertMetaTag({super.key, required this.text, this.onTap});

  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final pill = Container(
      padding: EdgeInsets.symmetric(horizontal: 5.5 * k, vertical: 1.5 * k),
      decoration: BoxDecoration(
        color: mix(c.surface, 0.80, c.muted),
        borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
        border: onTap != null ? Border.all(color: c.border, width: k) : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 2.5 * k,
        children: [
          Text(
            text,
            style: TapText.sans(10.4, weight: onTap != null ? FontWeight.w600 : FontWeight.w400, color: c.fg2),
          ),
          if (onTap != null) TapIconView(TapIcon.arrowUpRight, size: 9.5 * k, color: c.mutedFg),
        ],
      ),
    );
    if (onTap == null) return pill;
    return TeamTap(label: '查看$text', onTap: onTap, radius: TapSizes.radiusXs * k, child: pill);
  }
}

/// 方案 1：常規結構缺口的按需展開說明面板（點擊工具列「数据说明」時顯示）。
class _GapNotesDisclosure extends StatelessWidget {
  const _GapNotesDisclosure({required this.notes});

  final List<String> notes;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      key: const ValueKey('team-flow-gap-notes'),
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
      decoration: BoxDecoration(
        color: c.muted,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 1.5 * k),
            child: TapIconView(TapIcon.info, size: 12.5 * k, color: c.mutedFg),
          ),
          Expanded(
            child: Text(notes.join(' · '), style: TapText.sans(11.0, height: 15.5, color: c.mutedFg)),
          ),
        ],
      ),
    );
  }
}

class _FlowToolbar extends StatelessWidget {
  const _FlowToolbar({
    this.leading,
    required this.totalCount,
    required this.attentionCount,
    required this.attentionOnly,
    required this.compact,
    required this.loading,
    required this.orderDrifted,
    required this.hasStructuralGaps,
    required this.gapNotesExpanded,
    required this.searchController,
    required this.searchFocus,
    required this.wide,
    required this.onAttentionChanged,
    required this.onClearSearch,
    required this.onCompactChanged,
    required this.onUnfreezeOrder,
    required this.onToggleGapNotes,
    required this.onRefresh,
  });

  final Widget? leading;
  final int totalCount;
  final int attentionCount;
  final bool attentionOnly;
  final bool compact;
  final bool loading;
  final bool orderDrifted;
  final bool hasStructuralGaps;
  final bool gapNotesExpanded;
  final TextEditingController searchController;
  final FocusNode searchFocus;
  final bool wide;
  final ValueChanged<bool> onAttentionChanged;
  final VoidCallback onClearSearch;
  final ValueChanged<bool> onCompactChanged;
  final VoidCallback onUnfreezeOrder;
  final VoidCallback onToggleGapNotes;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    final searchBox = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: wide ? 240 * k : double.infinity),
      child: Row(
        spacing: 4 * k,
        children: [
          Expanded(
            child: FieldBox(
              key: const ValueKey('team-flow-search'),
              controller: searchController,
              focus: searchFocus,
              placeholder: '搜索需求、任务、步骤或成员',
              height: 30 * k,
            ),
          ),
          if (searchController.text.isNotEmpty)
            TeamTap(
              label: '清除搜索',
              onTap: onClearSearch,
              radius: TapSizes.radiusSm * k,
              minSize: 30 * k,
              child: TapIconView(TapIcon.x, size: 13.5 * k, color: c.mutedFg),
            ),
        ],
      ),
    );

    final controls = Wrap(
      spacing: 6 * k,
      runSpacing: 6 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (leading != null) ...[leading!, Container(width: k, height: 14 * k, color: c.border)],
        TeamChoice(label: '全部 ($totalCount)', selected: !attentionOnly, onTap: () => onAttentionChanged(false)),
        TeamChoice(label: '需要关注 ($attentionCount)', selected: attentionOnly, onTap: () => onAttentionChanged(true)),
        Container(width: k, height: 14 * k, color: c.border),
        TeamChoice(label: '标准', selected: !compact, onTap: () => onCompactChanged(false)),
        TeamChoice(label: '紧凑', selected: compact, onTap: () => onCompactChanged(true)),
        if (orderDrifted)
          TapButton(
            label: '按最新顺序排列',
            icon: TapIcon.chevronsDownUp,
            small: true,
            outline: true,
            onPressed: onUnfreezeOrder,
          ),
        if (hasStructuralGaps)
          TeamChoice(
            key: const ValueKey('team-flow-gap-toggle'),
            label: '数据说明',
            selected: gapNotesExpanded,
            onTap: onToggleGapNotes,
          ),
        TapButton(
          label: '刷新',
          icon: TapIcon.refreshCw,
          small: true,
          outline: true,
          spin: loading,
          onPressed: loading ? null : onRefresh,
        ),
      ],
    );

    if (wide) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        spacing: 10 * k,
        children: [
          Expanded(child: controls),
          searchBox,
        ],
      );
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 6 * k, children: [controls, searchBox]);
  }
}

class _DesktopStageHeader extends StatelessWidget {
  const _DesktopStageHeader({
    required this.columns,
    required this.canToggleEmpty,
    required this.collapsedEmpty,
    required this.onToggleEmpty,
  });

  final List<FlowDesktopColumn> columns;
  final bool canToggleEmpty;
  final bool collapsedEmpty;
  final VoidCallback onToggleEmpty;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      key: const ValueKey('team-flow-desktop-header'),
      padding: EdgeInsets.fromLTRB(11 * k, 7 * k, 10 * k, 7 * k),
      decoration: BoxDecoration(
        color: mix(c.muted, 0.55, c.surface),
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          Expanded(
            flex: flowDesktopReqFlex,
            child: Row(
              spacing: 6 * k,
              children: [
                Text(
                  '需求与当前状态',
                  style: TapText.sans(11.0, weight: FontWeight.w600, color: c.mutedFg),
                ),
                if (canToggleEmpty)
                  TeamTap(
                    key: const ValueKey('team-flow-empty-stage-toggle'),
                    label: collapsedEmpty ? '展开空的方案与开发栏' : '收窄空的方案与开发栏',
                    onTap: onToggleEmpty,
                    radius: TapSizes.radiusXs * k,
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 1 * k),
                      child: Text(collapsedEmpty ? '展开空阶段' : '收窄空阶段', style: TapText.sans(10.2, color: c.mutedFg)),
                    ),
                  ),
              ],
            ),
          ),
          for (final col in columns)
            Expanded(
              flex: col.flex,
              child: Text(
                col.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(11.0, weight: FontWeight.w600, color: c.mutedFg),
              ),
            ),
        ],
      ),
    );
  }
}

class _InlineEmptyCard extends StatelessWidget {
  const _InlineEmptyCard({required this.title, required this.body, this.actionLabel, this.onAction});

  final String title;
  final String body;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.all(16 * k),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Text(
            title,
            style: TapText.sans(12.6, weight: FontWeight.w600, color: c.fg),
          ),
          Text(body, style: TapText.sans(11.6, color: c.mutedFg)),
          if (actionLabel != null && onAction != null)
            Padding(
              padding: EdgeInsets.only(top: 4 * k),
              child: TapButton(label: actionLabel!, small: true, outline: true, onPressed: onAction),
            ),
        ],
      ),
    );
  }
}

class _UnownedTasksSection extends StatelessWidget {
  const _UnownedTasksSection({
    required this.snapshot,
    required this.nodes,
    required this.actionsDisabled,
    this.nodeKeyFor,
    this.highlightedNodeId,
    this.onOpenNode,
    this.onOpenWait,
    this.onLocateWait,
    this.onLocate,
    this.onOpenMember,
    this.onJumpRequirement,
  });

  final FlowSnapshot snapshot;
  final List<FlowNode> nodes;
  final bool actionsDisabled;
  final GlobalKey Function(String nodeId)? nodeKeyFor;
  final String? highlightedNodeId;
  final ValueChanged<String>? onOpenNode;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<FlowWait>? onLocateWait;
  final void Function(String sessionId, int? seq)? onLocate;
  final ValueChanged<String>? onOpenMember;
  final ValueChanged<String>? onJumpRequirement;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      key: const ValueKey('team-flow-unowned'),
      padding: EdgeInsets.all(10 * k),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              TapIconView(TapIcon.clipboardList, size: 13.5 * k, color: c.mutedFg),
              Text(
                '未归属任务（${nodes.length}）',
                style: TapText.sans(12.0, weight: FontWeight.w600, color: c.fg),
              ),
              Container(
                padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
                decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusXs * k)),
                child: Text('不计作需求', style: TapText.sans(10.4, color: c.mutedFg)),
              ),
            ],
          ),
          Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              border: Border.all(color: c.border, width: k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < nodes.length; i++)
                  KeyedSubtree(
                    key: nodeKeyFor?.call(nodes[i].id),
                    child: FlowNodeCard(
                      snapshot: snapshot,
                      node: nodes[i],
                      explicitDeps: snapshot.capabilities.explicitDependencies,
                      actionsDisabled: actionsDisabled,
                      highlighted: highlightedNodeId == nodes[i].id,
                      inList: true,
                      isLast: i == nodes.length - 1,
                      onOpenNode: onOpenNode,
                      onOpenWait: onOpenWait,
                      onLocateWait: onLocateWait,
                      onLocate: onLocate,
                      onOpenMember: onOpenMember,
                      onJumpRequirement: onJumpRequirement,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _EndedRequirementsSection extends StatelessWidget {
  const _EndedRequirementsSection({
    required this.snapshot,
    required this.ended,
    required this.expanded,
    required this.onToggle,
  });

  final FlowSnapshot snapshot;
  final FlowEnded ended;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final count = ended.count > 0 ? ended.count : ended.requirements.length;
    return Container(
      key: const ValueKey('team-flow-ended'),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TeamTap(
            key: const ValueKey('team-flow-ended-toggle'),
            label: '${expanded ? '收起' : '展开'}已结束需求（$count）',
            onTap: onToggle,
            radius: TapSizes.radiusMd * k,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 9 * k),
              child: Row(
                spacing: 6 * k,
                children: [
                  TapIconView(expanded ? TapIcon.chevronDown : TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
                  Text(
                    '已结束需求（$count）',
                    style: TapText.sans(12.0, weight: FontWeight.w600, color: c.fg2),
                  ),
                ],
              ),
            ),
          ),
          if (expanded)
            Container(
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: k),
                ),
              ),
              padding: EdgeInsets.all(10 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * k,
                children: [
                  if (ended.requirements.isEmpty)
                    Text('暂无可展示的已结束需求明细。', style: TapText.sans(11.4, color: c.mutedFg))
                  else ...[
                    if (count > ended.requirements.length)
                      Text(
                        '仅展示最近 ${ended.requirements.length} / $count 项已结束需求',
                        style: TapText.sans(11.0, color: c.mutedFg),
                      ),
                    for (final item in ended.requirements) _EndedRequirementRow(snapshot: snapshot, item: item),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _EndedRequirementRow extends StatelessWidget {
  const _EndedRequirementRow({required this.snapshot, required this.item});

  final FlowSnapshot snapshot;
  final FlowEndedRequirement item;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final cancelled = item.status == 'cancelled';
    final statusColor = cancelled ? c.mutedFg : c.success;
    final statusLabel = cancelled ? '已取消' : '已完成';
    final deliveryParts = <String>[
      for (final m in item.merged)
        '批次 ${m.batchId}${m.mergedCommit != null && m.mergedCommit!.isNotEmpty ? '（合入 ${m.mergedCommit!}）' : ''}',
    ];

    return Container(
      key: ValueKey('flow-ended:${item.id}'),
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
      decoration: BoxDecoration(
        color: mix(c.muted, 0.35, c.bg),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              Text(
                item.id,
                style: TapText.mono(11.0, weight: FontWeight.w600, color: c.mutedFg),
              ),
              Expanded(
                child: Text(
                  item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.0, weight: FontWeight.w500, color: c.fg),
                ),
              ),
              Container(
                padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
                decoration: BoxDecoration(
                  color: mix(statusColor, 0.14, c.bg),
                  borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                ),
                child: Text(
                  statusLabel,
                  style: TapText.sans(10.6, weight: FontWeight.w600, color: statusColor),
                ),
              ),
            ],
          ),
          if (deliveryParts.isNotEmpty || item.counts.tasks > 0)
            Wrap(
              spacing: 8 * k,
              runSpacing: 4 * k,
              children: [
                if (item.counts.tasks > 0)
                  Text(
                    '任务 ${item.counts.tasks}（完成 ${item.counts.done}'
                    '${item.counts.reworks > 0 ? ' · 返工 ${item.counts.reworks} 次' : ''}'
                    '${item.counts.reworkTasks > 0 && item.counts.reworkTasks != item.counts.reworks ? ' · 返工任务 ${item.counts.reworkTasks} 项' : ''}）',
                    style: TapText.sans(11.0, color: c.mutedFg),
                  ),
                if (deliveryParts.isNotEmpty) Text(deliveryParts.join(' · '), style: TapText.sans(11.0, color: c.fg2)),
              ],
            ),
          if (snapshot.capabilities.deliveryRecords && item.milestones != null)
            FlowMilestonesSection(
              requirementId: item.id,
              milestones: item.milestones!,
              deliveries: flowDeliveriesForMilestones(snapshot, item.id, item.milestones!),
              compact: true,
            ),
        ],
      ),
    );
  }
}

/// 流程頁「按需求／按时间」灰色軌道分段切換（外觀同面板卡片切換，品牌色只留給頂部主分頁）。
class _FlowModeSwitch extends StatelessWidget {
  const _FlowModeSwitch({required this.value, required this.onSelect});

  final TeamFlowMode value;
  final ValueChanged<TeamFlowMode> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final inner = innerRadius(TapSizes.radiusMd * k, 2 * k);
    const options = [(TeamFlowMode.byRequirement, '按需求'), (TeamFlowMode.byTime, '按时间')];
    return Semantics(
      label: '流程视图模式',
      explicitChildNodes: true,
      child: Container(
        key: const ValueKey('team-flow-mode-switch'),
        padding: EdgeInsets.all(2 * k),
        decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 2 * k,
          children: [
            for (final (option, text) in options)
              TeamTap(
                key: ValueKey('team-flow-mode:${option.name}'),
                label: text,
                selected: option == value,
                onTap: () => onSelect(option),
                radius: inner,
                minSize: touch ? 36 : null,
                child: Container(
                  padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 2.5 * k),
                  decoration: option == value
                      ? BoxDecoration(
                          color: theme.dark ? c.borderStrong : c.panelBg,
                          borderRadius: BorderRadius.circular(inner),
                          boxShadow: [
                            BoxShadow(
                              color: theme.dark ? const Color(0x33000000) : const Color(0x1a141413),
                              offset: Offset(0, 1 * k),
                              blurRadius: 2 * k,
                            ),
                          ],
                        )
                      : null,
                  child: Text(
                    text,
                    style: TapText.sans(
                      11.1429,
                      height: 16.7143,
                      weight: option == value ? FontWeight.w600 : FontWeight.w500,
                      color: option == value ? c.fg : c.mutedFg,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

String? _formatHm(DateTime? at) {
  if (at == null) return null;
  final h = at.hour.toString().padLeft(2, '0');
  final m = at.minute.toString().padLeft(2, '0');
  return '$h:$m';
}
