// 團隊「需求」分頁（方案一：左需求軌 · 中靠上縱向流程圖 · 右本需求摘要／步驟詳情／方案正文）：
// - 桌面端（寬度充裕時）：左欄常駐需求軌（待處理置頂、進行中、底部折疊已完成與已關閉）、中央靠上縱向流程圖、右欄常駐摘要／詳情／方案正文；
//   視窗變窄（主區小於 850 CSS px，對應全視窗窄於 1120px 或已打開外側檢查器）時，右欄自動轉為自右側推入層；
// - 手機端：頂部單行需求切換條（右側附「另有 N 项待处理 ›」直達跳轉），點擊需求切換條、步驟節點或方案「全屏阅读」一律自右側推入整頁
//   （showPageSheet），不使用底部彈層；處於「方案确认」待決且支援關卡提交時，底部提供跟隨鍵盤上移的固定確認操作欄；
// - 右上切換條支援「按需求｜按时间」：切至「按时间」完整保留既有時間線與織線布面（TeamTimelineView / TeamWeaveView）；
// - 所有中性與語意淡底混色一律採用 MixSpace.srgb，琥珀色僅用於等待使用者決定的區塊，額度耗盡採用冷灰藍色。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../api/api.dart' show ApiError;
import '../../logic/member_color.dart' show memberColor;
import '../../logic/team.dart' show TeamSummary;
import '../../logic/team_flow_diagram.dart';
import '../../logic/team_notice_markdown.dart' show preserveMarkdownSingleNewlines;
import '../../logic/team_timeline.dart' show TeamFlowMode, TimelineWait;
import '../../platform/open_url.dart' show externalUri, openUrl;
import '../../state/prefs.dart';
import '../../state/team_flow.dart' show FlowWaitFeedback, FlowWaitFeedbackTone;
import '../../state/team_flow_diagram.dart';
import '../../state/team_timeline.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show FieldBox, TapButton, TouchHitPad, mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/markdown.dart' show MarkdownCollapsibleRegion, MarkdownView;
import '../../ui/member_avatar.dart' show MemberColorDot;
import '../../ui/no_select_tap.dart';
import '../../ui/page_sheet.dart' show showPageSheet;
import '../../ui/segmented_switch.dart';
import '../../ui/title_tip.dart' show TitleTip;
import '../../ui/ui_scale.dart' show UiScale;
import 'team_timeline.dart';

part 'team_flow_diagram_rail.dart';
part 'team_flow_diagram_canvas.dart';
part 'team_flow_diagram_inspector.dart';

/// 桌面端左側常駐需求軌的預設寬度（CSS px）。
const double kDefaultFlowRailWidth = 214.0;

/// 冷灰藍色（額度耗盡等待重置專用，與琥珀待處理嚴格區分）。
Color _quotaAccent(TapTheme theme) => theme.dark ? const Color(0xFF7CA4C8) : const Color(0xFF3E6B94);

Color _quotaSoftBg(TapTheme theme) =>
    mix(_quotaAccent(theme), theme.dark ? 0.14 : 0.08, theme.colors.panelBg, space: MixSpace.srgb);

Color _quotaBorder(TapTheme theme) =>
    mix(_quotaAccent(theme), theme.dark ? 0.36 : 0.28, theme.colors.border, space: MixSpace.srgb);

Color _resolveDiagramMemberColor(
  TapTheme theme,
  FlowDiagramSnapshot snapshot,
  String? ownerId, {
  TeamSummary? teamSummary,
}) {
  final c = theme.colors;
  if (ownerId == null || ownerId.isEmpty) return c.mutedFg;
  final m = snapshot.memberById[ownerId];
  if (m != null) {
    if (m.left) return c.mutedFg;
    final leader = m.effectiveIsLeader || (teamSummary?.memberBySession(ownerId)?.isAnyLeadershipSeat ?? false);
    final idx = teamSummary?.colorIndexOf(ownerId) ?? snapshot.memberColorIndices[ownerId];
    if (!leader && idx == null) return c.mutedFg;
    return memberColor(colorIndex: idx, isLeader: leader, dark: theme.dark, brandColor: c.brand);
  }
  final teamMember = teamSummary?.memberBySession(ownerId);
  if (teamMember != null) {
    final leader = teamMember.isAnyLeadershipSeat;
    final idx = teamSummary?.colorIndexOf(ownerId);
    if (!leader && idx == null) return c.mutedFg;
    return memberColor(colorIndex: idx, isLeader: leader, dark: theme.dark, brandColor: c.brand);
  }
  return c.mutedFg;
}

bool _isDiagramMemberLeader(FlowDiagramSnapshot snapshot, String? ownerId, {TeamSummary? teamSummary}) {
  if (ownerId == null || ownerId.isEmpty) return false;
  final m = snapshot.memberById[ownerId];
  if (m != null && m.effectiveIsLeader) return true;
  return teamSummary?.memberBySession(ownerId)?.isAnyLeadershipSeat ?? false;
}

class TeamFlowDiagramView extends StatefulWidget {
  const TeamFlowDiagramView({
    super.key,
    required this.controller,
    required this.visible,
    this.mode = TeamFlowMode.byRequirement,
    this.timeline,
    this.teamSummary,
    this.prefs,
    this.serverId,
    this.scroll,
    this.timelineScroll,
    this.leaderControlAvailable = true,
    this.onTakeLeaderControl,
    this.onControlDenied,
    this.onOpenSession,
    this.onOpenMember,
    this.onOpenProcess,
    this.onOpenTask,
    this.onOpenTimelineWait,
    this.onOpenVerify,
    this.onPrefillNewRequirement,
    this.unassignedActiveTaskCount = 0,
    this.onOpenActivity,
    this.onOpenTasksInspector,
    this.utcOffsetMinutes,
  });

  final TeamFlowDiagramController controller;
  final bool visible;
  final TeamFlowMode mode;
  final TeamTimelineController? timeline;
  final TeamSummary? teamSummary;
  final Prefs? prefs;
  final String? serverId;
  final ScrollController? scroll;
  final ScrollController? timelineScroll;
  final bool leaderControlAvailable;
  final VoidCallback? onTakeLeaderControl;
  final ValueChanged<ApiError>? onControlDenied;
  final ValueChanged<String>? onOpenSession;
  final ValueChanged<String>? onOpenMember;
  final void Function(String sessionId, {String? taskId})? onOpenProcess;
  final ValueChanged<String>? onOpenTask;
  final ValueChanged<TimelineWait>? onOpenTimelineWait;
  final ValueChanged<String>? onOpenVerify;
  final VoidCallback? onPrefillNewRequirement;
  final int unassignedActiveTaskCount;
  final VoidCallback? onOpenActivity;
  final VoidCallback? onOpenTasksInspector;

  /// 測試或預覽固定時區偏移（分鐘）；省略時使用系統本地時區。
  final int? utcOffsetMinutes;

  @override
  State<TeamFlowDiagramView> createState() => _TeamFlowDiagramViewState();
}

class _TeamFlowDiagramViewState extends State<TeamFlowDiagramView> {
  ScrollController? _ownScroll;
  ScrollController? _ownTimelineScroll;
  final _railScroll = ScrollController();
  final _rightScroll = ScrollController();
  final _planComment = TextEditingController();
  final _openGateKey = GlobalKey();
  String? _ensuredGateSignature;
  String? _planCommentWaitId;
  String? _selectedReworkCandidateId;
  bool _reworkPickerExpanded = false;
  String? _reworkGateWaitId;
  bool _diagramOpened = false;
  bool _timelineOpened = false;

  ScrollController get _canvasScroll => widget.scroll ?? (_ownScroll ??= ScrollController());
  ScrollController get _timelineScroll => widget.timelineScroll ?? (_ownTimelineScroll ??= ScrollController());

  bool get _canTimeline => widget.timeline != null && widget.timeline!.supported;
  TeamFlowMode get _effectiveMode => _canTimeline ? widget.mode : TeamFlowMode.byRequirement;
  bool get _isByTime => _effectiveMode == TeamFlowMode.byTime && widget.timeline != null;

  @override
  void initState() {
    super.initState();
    _diagramOpened = !_isByTime;
    _timelineOpened = _isByTime;
    final snap = widget.controller.snapshot;
    _planCommentWaitId = snap?.selected?.openPlanGate?.waitId;
    _reworkGateWaitId = snap?.selected?.openReworkGate?.waitId;
    widget.controller.addListener(_onControllerChanged);
    widget.controller.setVisibleFor(this, widget.visible && !_isByTime);
  }

  @override
  void didUpdateWidget(TeamFlowDiagramView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.clearVisibleFor(this);
      oldWidget.controller.removeListener(_onControllerChanged);
      final snap = widget.controller.snapshot;
      _planCommentWaitId = snap?.selected?.openPlanGate?.waitId;
      _reworkGateWaitId = snap?.selected?.openReworkGate?.waitId;
      _planComment.clear();
      _selectedReworkCandidateId = null;
      _reworkPickerExpanded = false;
      _ensuredGateSignature = null;
      _diagramOpened = !_isByTime;
      _timelineOpened = _isByTime;
      widget.controller.addListener(_onControllerChanged);
    } else if (oldWidget.timeline != widget.timeline) {
      _timelineOpened = _isByTime;
    }
    if (!oldWidget.leaderControlAvailable &&
        widget.leaderControlAvailable &&
        widget.controller.waitFeedback?.needsControl == true) {
      widget.controller.clearWaitFeedback();
    }
    widget.controller.setVisibleFor(this, widget.visible && !_isByTime);
  }

  @override
  void dispose() {
    widget.controller.clearVisibleFor(this);
    widget.controller.removeListener(_onControllerChanged);
    _planComment.dispose();
    _railScroll.dispose();
    _rightScroll.dispose();
    _ownScroll?.dispose();
    _ownTimelineScroll?.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final snap = widget.controller.snapshot;
    final planGate = snap?.selected?.openPlanGate;
    if (planGate?.waitId != _planCommentWaitId) {
      _planCommentWaitId = planGate?.waitId;
      _planComment.clear();
    }
    final reworkGate = snap?.selected?.openReworkGate;
    if (reworkGate?.waitId != _reworkGateWaitId) {
      _reworkGateWaitId = reworkGate?.waitId;
      _selectedReworkCandidateId = null;
      _reworkPickerExpanded = false;
    }
    setState(() {});
  }

  void _openMobileRequirementListSheet(FlowDiagramSnapshot snap) {
    showPageSheet<void>(
      context,
      title: '全部需求（${snap.requirements.length} 项进行中）',
      action: widget.onPrefillNewRequirement == null
          ? null
          : (sheetCtx) => _SheetHeaderTextAction(
              label: '+ 新建需求',
              onTap: () {
                Navigator.of(sheetCtx).pop();
                widget.onPrefillNewRequirement!();
              },
            ),
      builder: (sheetCtx) => ListenableBuilder(
        listenable: widget.controller,
        builder: (ctx, _) {
          final liveSnap = widget.controller.snapshot ?? snap;
          return _RequirementRailPane(
            snapshot: liveSnap,
            controller: widget.controller,
            teamSummary: widget.teamSummary,
            fullPage: true,
            unassignedActiveTaskCount: widget.unassignedActiveTaskCount,
            onOpenTasksInspector: widget.onOpenTasksInspector == null
                ? null
                : () {
                    Navigator.of(sheetCtx).pop();
                    widget.onOpenTasksInspector!();
                  },
            utcOffsetMinutes: widget.utcOffsetMinutes,
            onSelectedRequirement: (reqId) {
              Navigator.of(sheetCtx).pop();
              unawaited(widget.controller.selectRequirement(reqId));
            },
          );
        },
      ),
    );
  }

  void _openPushedInspectorSheet({required String title, String? nodeId, bool forcePlanDoc = false}) {
    if (nodeId != null) {
      widget.controller.selectNode(nodeId);
    } else if (forcePlanDoc) {
      widget.controller.selectNode(null);
      widget.controller.setRightTab(FlowRightPaneTab.planDocument);
    }
    showPageSheet<void>(
      context,
      title: title,
      builder: (sheetCtx) => ListenableBuilder(
        listenable: widget.controller,
        builder: (ctx, _) {
          final liveSnap = widget.controller.snapshot;
          if (liveSnap == null || liveSnap.selected == null) {
            return const SizedBox.shrink();
          }
          return _FlowRightInspectorPane(
            snapshot: liveSnap,
            controller: widget.controller,
            teamSummary: widget.teamSummary,
            inSheet: true,
            utcOffsetMinutes: widget.utcOffsetMinutes,
            onOpenSession: (sid) {
              Navigator.of(sheetCtx).pop();
              widget.onOpenSession?.call(sid);
            },
            onOpenVerify: widget.onOpenVerify == null
                ? null
                : (jobId) {
                    Navigator.of(sheetCtx).pop();
                    widget.onOpenVerify!(jobId);
                  },
          );
        },
      ),
    );
  }

  void _scheduleEnsureOpenGateVisible(FlowDiagramSnapshot? snap) {
    final sel = snap?.selected;
    if (sel == null) {
      _ensuredGateSignature = null;
      return;
    }
    final openWait = sel.nodes.where((n) => n.isOpenWait).firstOrNull;
    if (openWait == null) {
      _ensuredGateSignature = null;
      return;
    }
    // 手機端方案確認已固定於底部操作欄，無需強捲畫布。
    if (UiScale.mobileOf(context) && openWait.gateType == 'plan' && widget.controller.gatesSupported) {
      _ensuredGateSignature = '${sel.id}:${openWait.id}';
      return;
    }
    final mqSize = MediaQuery.sizeOf(context);
    final mqPad = MediaQuery.paddingOf(context);
    final sig = '${sel.id}:${openWait.id}:${mqSize.height.round()}:${mqPad.top.round()}:${mqPad.bottom.round()}';
    if (_ensuredGateSignature == sig) return;
    _ensuredGateSignature = sig;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_canvasScroll.hasClients) return;
      final gateCtx = _openGateKey.currentContext;
      if (gateCtx == null) return;
      final gateObj = gateCtx.findRenderObject();
      final scrollObj = _canvasScroll.position.context.storageContext.findRenderObject();
      if (gateObj is! RenderBox || scrollObj is! RenderBox || !gateObj.hasSize || !scrollObj.hasSize) return;
      final gateBottom = gateObj.localToGlobal(Offset(0, gateObj.size.height), ancestor: scrollObj).dy;
      if (gateBottom > scrollObj.size.height - 4.0) {
        final delta = gateBottom - scrollObj.size.height + 14.0;
        final target = (_canvasScroll.offset + delta).clamp(0.0, _canvasScroll.position.maxScrollExtent);
        _canvasScroll.jumpTo(target);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final isByTime = _isByTime;
    if (isByTime) {
      _timelineOpened = true;
    } else {
      _diagramOpened = true;
    }
    final showDiagram = !isByTime || _diagramOpened;
    final showTimeline = widget.timeline != null && (isByTime || _timelineOpened);

    return Stack(
      fit: StackFit.expand,
      children: [
        if (showDiagram)
          Offstage(
            key: const ValueKey('team-flow-pane:diagram'),
            offstage: isByTime,
            child: ExcludeFocus(
              excluding: isByTime,
              child: TickerMode(
                enabled: widget.visible && !isByTime,
                child: _buildRequirementBody(context, active: !isByTime),
              ),
            ),
          ),
        if (showTimeline)
          Offstage(
            key: const ValueKey('team-flow-pane:timeline'),
            offstage: !isByTime,
            child: ExcludeFocus(
              excluding: !isByTime,
              child: TickerMode(
                enabled: widget.visible && isByTime,
                child: _buildTimelineBody(context, active: isByTime),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildTimelineBody(BuildContext context, {required bool active}) {
    final c = TapTheme.colorsOf(context);
    return ColoredBox(
      color: c.sessionBg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 760;
          final k = cssPx(context);
          return SingleChildScrollView(
            key: PageStorageKey<String>('team-flow-timeline-scroll:${widget.controller.teamId}'),
            controller: _timelineScroll,
            padding: EdgeInsets.fromLTRB(12 * k, 8 * k, 12 * k, 20 * k),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1180),
                child: TeamTimelineView(
                  key: ValueKey('team-flow-diagram-timeline:${widget.controller.teamId}'),
                  controller: widget.timeline!,
                  visible: widget.visible && active,
                  wide: wide,
                  prefs: widget.prefs,
                  serverId: widget.serverId,
                  onOpenTask: widget.onOpenTask,
                  onOpenProcess: widget.onOpenProcess,
                  onOpenWait: widget.onOpenTimelineWait,
                  onOpenVerify: widget.onOpenVerify,
                  onOpenMember: widget.onOpenMember,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildRequirementBody(BuildContext context, {required bool active}) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final ctrl = widget.controller;
    final snap = ctrl.snapshot;

    if (snap == null) {
      if (ctrl.loading) {
        return _ScrollableCenteredState(
          child: Padding(
            padding: EdgeInsets.all(24 * k),
            child: Text('正在读取需求流程…', style: TapText.sans(12.5, color: c.mutedFg)),
          ),
        );
      }
      if (ctrl.error != null) {
        return _ScrollableCenteredState(
          child: Padding(
            padding: EdgeInsets.all(24 * k),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 10 * k,
              children: [
                Text(
                  ctrl.error!,
                  style: TapText.sans(13.0, color: c.fg2),
                  textAlign: TextAlign.center,
                ),
                if (!ctrl.unauthorized) TapButton(label: '重试', small: true, onPressed: () => unawaited(ctrl.load())),
              ],
            ),
          ),
        );
      }
      return _EmptyRequirementsView(
        onOpenActivity: widget.onOpenActivity,
        onOpenTasksInspector: widget.onOpenTasksInspector,
      );
    }

    if (snap.requirements.isEmpty && snap.ended.total == 0 && (snap.selected == null || snap.selected!.nodes.isEmpty)) {
      return _EmptyRequirementsView(
        onOpenActivity: widget.onOpenActivity,
        onOpenTasksInspector: widget.onOpenTasksInspector,
      );
    }

    // 若當前需求有待使用者決定的關卡且收合前序步驟後仍超出視口（如超多步驟或矮視窗），首次開啟時自動捲至決定卡完整露出。
    if (active) {
      _scheduleEnsureOpenGateVisible(snap);
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        // 全視窗 >= 1120 CSS px（扣除左側會話欄 ~232px 後主區 >= 850 CSS px）時常駐三欄；窄視窗或手機改為右推層。
        final dockRightColumn = !mobile && constraints.maxWidth >= 850 * k;

        return ColoredBox(
          color: c.sessionBg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (ctrl.isStaleOrOffline || (ctrl.error != null && ctrl.snapshot != null))
                _StaleOrErrorStrip(controller: ctrl, onReload: () => unawaited(ctrl.load())),
              if (ctrl.waitFeedback case final fb?)
                _GateFeedbackStrip(
                  feedback: fb,
                  onTakeControl: fb.needsControl ? widget.onTakeLeaderControl : null,
                  onDismiss: ctrl.clearWaitFeedback,
                ),
              if (mobile)
                _MobileRequirementSwitchBar(
                  snapshot: snap,
                  onOpenList: () => _openMobileRequirementListSheet(snap),
                  onJumpPending: (reqId) => unawaited(ctrl.selectRequirement(reqId)),
                ),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!mobile)
                      SizedBox(
                        width: kDefaultFlowRailWidth * k,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: mix(c.fg, theme.dark ? 0.015 : 0.012, c.sessionBg, space: MixSpace.srgb),
                            border: Border(
                              right: BorderSide(color: c.border, width: k),
                            ),
                          ),
                          child: _RequirementRailPane(
                            snapshot: snap,
                            controller: ctrl,
                            teamSummary: widget.teamSummary,
                            scrollController: _railScroll,
                            fullPage: false,
                            unassignedActiveTaskCount: widget.unassignedActiveTaskCount,
                            onOpenTasksInspector: widget.onOpenTasksInspector,
                            utcOffsetMinutes: widget.utcOffsetMinutes,
                            onPrefillNew: widget.onPrefillNewRequirement,
                            onSelectedRequirement: (reqId) => unawaited(ctrl.selectRequirement(reqId)),
                          ),
                        ),
                      ),
                    Expanded(
                      child: _FlowDiagramCanvasPane(
                        snapshot: snap,
                        controller: ctrl,
                        teamSummary: widget.teamSummary,
                        scrollController: _canvasScroll,
                        openGateKey: _openGateKey,
                        mobile: mobile,
                        dockRightColumn: dockRightColumn,
                        planCommentController: _planComment,
                        leaderControlAvailable: widget.leaderControlAvailable,
                        onTakeLeaderControl: widget.onTakeLeaderControl,
                        onControlDenied: widget.onControlDenied,
                        selectedReworkCandidateId: _selectedReworkCandidateId,
                        reworkPickerExpanded: _reworkPickerExpanded,
                        onToggleReworkPicker: () => setState(() => _reworkPickerExpanded = !_reworkPickerExpanded),
                        onPickReworkCandidate: (cid) => setState(() => _selectedReworkCandidateId = cid),
                        utcOffsetMinutes: widget.utcOffsetMinutes,
                        onSelectNode: (nid, title) {
                          if (dockRightColumn) {
                            ctrl.selectNode(ctrl.selectedNodeId == nid ? null : nid);
                          } else {
                            _openPushedInspectorSheet(title: title, nodeId: nid);
                          }
                        },
                        onOpenFullPlanDoc: (docName) =>
                            _openPushedInspectorSheet(title: '方案正文 · $docName', forcePlanDoc: true),
                        onOpenNarrowSummary: () => _openPushedInspectorSheet(
                          title: snap.selected?.openPlanGate?.document != null ? '方案与需求摘要' : '本需求摘要',
                        ),
                        onOpenVerify: widget.onOpenVerify,
                      ),
                    ),
                    if (dockRightColumn && snap.selected != null)
                      SizedBox(
                        width: 304 * k,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: mix(c.fg, theme.dark ? 0.015 : 0.01, c.sessionBg, space: MixSpace.srgb),
                            border: Border(
                              left: BorderSide(color: c.border, width: k),
                            ),
                          ),
                          child: _FlowRightInspectorPane(
                            snapshot: snap,
                            controller: ctrl,
                            teamSummary: widget.teamSummary,
                            scrollController: _rightScroll,
                            inSheet: false,
                            utcOffsetMinutes: widget.utcOffsetMinutes,
                            onOpenSession: widget.onOpenSession,
                            onOpenVerify: widget.onOpenVerify,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 手機端在「方案確認」待決期間取代底部輸入卡的固定決定操作欄（外層包 `KeyboardLift` 隨鍵盤整體上移）。
class TeamFlowMobilePlanGateBar extends StatefulWidget {
  const TeamFlowMobilePlanGateBar({
    super.key,
    required this.controller,
    required this.wait,
    this.leaderControlAvailable = true,
    this.onTakeLeaderControl,
    this.onControlDenied,
  });

  final TeamFlowDiagramController controller;
  final FlowDiagramNode wait;
  final bool leaderControlAvailable;
  final VoidCallback? onTakeLeaderControl;
  final ValueChanged<ApiError>? onControlDenied;

  @override
  State<TeamFlowMobilePlanGateBar> createState() => _TeamFlowMobilePlanGateBarState();
}

class _TeamFlowMobilePlanGateBarState extends State<TeamFlowMobilePlanGateBar> {
  final _comment = TextEditingController();
  final _commentFocus = FocusNode();
  String? _localError;

  @override
  void didUpdateWidget(TeamFlowMobilePlanGateBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.wait.waitId != widget.wait.waitId) {
      _comment.clear();
      _localError = null;
    }
  }

  @override
  void dispose() {
    _commentFocus.dispose();
    _comment.dispose();
    super.dispose();
  }

  FlowDiagramWaitOption _optionAt(int index, String fallbackId, String fallbackLabel) {
    for (final opt in widget.wait.options) {
      if (opt.id == fallbackId) return opt;
    }
    if (index < widget.wait.options.length) return widget.wait.options[index];
    return FlowDiagramWaitOption(id: fallbackId, label: fallbackLabel);
  }

  Future<void> _submit(FlowDiagramWaitOption opt) async {
    final err = TeamFlowDiagramController.validateGateSubmission(
      wait: widget.wait,
      optionId: opt.id,
      comment: _comment.text,
    );
    if (err != null) {
      _commentFocus.requestFocus();
      setState(() => _localError = err);
      return;
    }
    setState(() => _localError = null);
    await widget.controller.resolveGateWait(
      wait: widget.wait,
      option: opt,
      comment: _comment.text,
      onControlDenied: widget.onControlDenied,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final snap = widget.controller.snapshot;
    final asOf = snap?.asOf ?? clock.now().millisecondsSinceEpoch;
    final elapsedMs = flowNodeElapsedMs(widget.wait, asOf: asOf);
    final approveOpt = _optionAt(0, 'o1', '批准方案');
    final returnOpt = _optionAt(1, 'o2', '附意见退回');
    final busy = widget.controller.isResolvingWait;
    final disabled = busy || widget.controller.actionsDisabled || !widget.leaderControlAvailable;

    return Container(
      key: const ValueKey('team-flow-mobile-plan-gate-bar'),
      padding: EdgeInsets.fromLTRB(12 * k, 10 * k, 12 * k, 10 * k),
      decoration: BoxDecoration(
        color: mix(c.warning, theme.dark ? 0.08 : 0.05, c.panelBg, space: MixSpace.srgb),
        border: Border(
          top: BorderSide(
            color: mix(c.warning, 0.42, c.border, space: MixSpace.srgb),
            width: k,
          ),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Row(
            children: [
              Container(
                width: 7 * k,
                height: 7 * k,
                decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
              ),
              SizedBox(width: 6 * k),
              Expanded(
                child: Text(
                  ['方案确认', if (elapsedMs != null) formatFlowWaitElapsed(elapsedMs)].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.2, weight: FontWeight.w600, color: c.warning),
                ),
              ),
              if (!widget.leaderControlAvailable && widget.onTakeLeaderControl != null)
                TapButton(label: '切换到这台', small: true, onPressed: widget.onTakeLeaderControl),
            ],
          ),
          Semantics(
            label: '退回意见',
            textField: true,
            child: FieldBox(
              controller: _comment,
              focus: _commentFocus,
              placeholder: '填写退回意见…',
              lines: 2,
              onChanged: (_) {
                if (_localError != null) setState(() => _localError = null);
              },
            ),
          ),
          if (_localError != null) Text(_localError!, style: TapText.sans(11.5, color: c.destructive)),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _comment,
            builder: (context, commentValue, _) {
              final commentEmpty = TeamFlowDiagramController.normalizeGateComment(commentValue.text).isEmpty;
              return Row(
                spacing: 10 * k,
                children: [
                  Expanded(
                    child: _FlowActionBtn(
                      key: const ValueKey('plan-gate-return-mobile'),
                      label: returnOpt.label,
                      primary: false,
                      disabled: disabled || commentEmpty,
                      busy: busy && widget.controller.resolvingOptionId == returnOpt.id,
                      onTap: () => unawaited(_submit(returnOpt)),
                    ),
                  ),
                  Expanded(
                    child: _FlowActionBtn(
                      key: const ValueKey('plan-gate-approve-mobile'),
                      label: '✓ ${approveOpt.label}',
                      semanticsLabel: approveOpt.label,
                      primary: true,
                      disabled: disabled,
                      busy: busy && widget.controller.resolvingOptionId == approveOpt.id,
                      onTap: () => unawaited(_submit(approveOpt)),
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _ScrollableCenteredState extends StatelessWidget {
  const _ScrollableCenteredState({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return ColoredBox(
      color: c.sessionBg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final minH = constraints.maxHeight.isFinite ? constraints.maxHeight : 0.0;
          return SingleChildScrollView(
            primary: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: minH),
              child: Center(child: child),
            ),
          );
        },
      ),
    );
  }
}

class _EmptyRequirementsView extends StatelessWidget {
  const _EmptyRequirementsView({this.onOpenActivity, this.onOpenTasksInspector});

  final VoidCallback? onOpenActivity;
  final VoidCallback? onOpenTasksInspector;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return _ScrollableCenteredState(
      key: const ValueKey('team-flow-empty-requirements'),
      child: Padding(
        padding: EdgeInsets.all(24 * k),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 14 * k,
          children: [
            Text(
              '暂无需求。未归入需求的任务可在「动态」或任务清单中查看。',
              textAlign: TextAlign.center,
              style: TapText.sans(13.0, height: 19.5, color: c.fg2),
            ),
            Wrap(
              spacing: 10 * k,
              runSpacing: 8 * k,
              alignment: WrapAlignment.center,
              children: [
                TapButton(
                  key: const ValueKey('flow-empty-open-activity'),
                  label: '查看动态',
                  small: true,
                  primary: true,
                  onPressed: onOpenActivity,
                ),
                TapButton(
                  key: const ValueKey('flow-empty-open-tasks'),
                  label: '查看任务',
                  small: true,
                  onPressed: onOpenTasksInspector,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _StaleOrErrorStrip extends StatelessWidget {
  const _StaleOrErrorStrip({required this.controller, required this.onReload});

  final TeamFlowDiagramController controller;
  final VoidCallback onReload;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final msg = controller.isOffline
        ? '连接已断开，重连后自动同步最新进度'
        : controller.error != null
        ? '${controller.error!}（当前显示上次同步记录）'
        : '有新的进度尚未同步';
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 6 * k),
      decoration: BoxDecoration(
        color: mix(c.fg, 0.05, c.panelBg, space: MixSpace.srgb),
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(msg, style: TapText.sans(11.5, color: c.mutedFg)),
          ),
          if (!controller.isOffline) _InlineLinkButton(label: '刷新', onTap: onReload),
        ],
      ),
    );
  }
}

class _GateFeedbackStrip extends StatelessWidget {
  const _GateFeedbackStrip({required this.feedback, this.onTakeControl, required this.onDismiss});

  final FlowWaitFeedback feedback;
  final VoidCallback? onTakeControl;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final accent = switch (feedback.tone) {
      FlowWaitFeedbackTone.success => c.success,
      FlowWaitFeedbackTone.error => c.destructive,
      FlowWaitFeedbackTone.neutral => c.fg2,
    };
    final bg = switch (feedback.tone) {
      FlowWaitFeedbackTone.success => mix(c.success, theme.dark ? 0.14 : 0.08, c.panelBg, space: MixSpace.srgb),
      FlowWaitFeedbackTone.error => mix(c.destructive, theme.dark ? 0.14 : 0.08, c.panelBg, space: MixSpace.srgb),
      FlowWaitFeedbackTone.neutral => mix(c.fg, theme.dark ? 0.07 : 0.04, c.panelBg, space: MixSpace.srgb),
    };
    return Container(
      key: const ValueKey('team-flow-gate-feedback'),
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 6 * k),
      decoration: BoxDecoration(
        color: bg,
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          Expanded(
            child: Text(
              feedback.message,
              style: TapText.sans(11.8, weight: FontWeight.w500, color: accent),
            ),
          ),
          if (onTakeControl != null) _InlineLinkButton(label: '切换到这台', onTap: onTakeControl!),
          _InlineLinkButton(label: '关闭', onTap: onDismiss),
        ],
      ),
    );
  }
}

class _SheetHeaderTextAction extends StatelessWidget {
  const _SheetHeaderTextAction({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return TouchHitPad(
      minWidth: 38,
      minHeight: 38,
      enabled: UiScale.touchOf(context),
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          button: true,
          label: label,
          onTap: onTap,
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
              child: Text(
                label,
                style: TapText.sans(12.2, weight: FontWeight.w600, color: c.brand),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _InlineLinkButton extends StatefulWidget {
  const _InlineLinkButton({
    super.key,
    required this.label,
    required this.onTap,
    this.color,
    this.compactVertical = false,
  });

  final String label;
  final VoidCallback onTap;
  final Color? color;
  final bool compactVertical;

  @override
  State<_InlineLinkButton> createState() => _InlineLinkButtonState();
}

class _InlineLinkButtonState extends State<_InlineLinkButton> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final baseColor = widget.color ?? (c.link == c.brand ? const Color(0xFF2B6CB0) : c.link);
    final dark = TapTheme.of(context).dark;
    final resolvedColor =
        widget.color ?? (c.link == c.brand ? (dark ? const Color(0xFF6FA3D8) : const Color(0xFF2B6CB0)) : c.link);

    return TouchHitPad(
      minWidth: 36,
      minHeight: 32,
      enabled: touch,
      child: FocusTap(
        onTap: widget.onTap,
        radius: 4 * k,
        unit: k,
        child: Semantics(
          button: true,
          label: widget.label,
          onTap: widget.onTap,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: touch ? MouseCursor.defer : SystemMouseCursors.click,
            onEnter: touch ? null : (_) => setState(() => _hover = true),
            onExit: touch ? null : (_) => setState(() => _hover = false),
            child: NoSelectTap(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: widget.compactVertical ? 0 : 2 * k),
                child: Text(
                  widget.label,
                  style: TapText.sans(
                    11.8,
                    height: widget.compactVertical ? 16.0 : null,
                    weight: FontWeight.w500,
                    color: _hover
                        ? mix(c.fg, 0.2, resolvedColor, space: MixSpace.srgb)
                        : (baseColor == c.link ? resolvedColor : baseColor),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FlowActionBtn extends StatefulWidget {
  const _FlowActionBtn({
    super.key,
    required this.label,
    this.semanticsLabel,
    required this.primary,
    this.disabled = false,
    this.busy = false,
    this.compact = false,
    required this.onTap,
  });

  final String label;
  final String? semanticsLabel;
  final bool primary;
  final bool disabled;
  final bool busy;
  final bool compact;
  final VoidCallback onTap;

  @override
  State<_FlowActionBtn> createState() => _FlowActionBtnState();
}

class _FlowActionBtnState extends State<_FlowActionBtn> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final off = widget.disabled || widget.busy;

    final bg = widget.primary
        ? (off
              ? mix(c.fg, theme.dark ? 0.08 : 0.06, c.panelBg, space: MixSpace.srgb)
              : (_hover ? mix(c.fg, 0.12, c.brand, space: MixSpace.srgb) : c.brand))
        : (_hover && !off ? mix(c.fg, theme.dark ? 0.09 : 0.05, c.panelBg, space: MixSpace.srgb) : c.panelBg);
    final fg = widget.primary ? (off ? c.mutedFg : const Color(0xFFFFFFFF)) : (off ? c.mutedFg : c.fg);
    final borderCol = widget.primary && !off
        ? const Color(0x00000000)
        : mix(c.fg, theme.dark ? 0.16 : 0.12, c.border, space: MixSpace.srgb);

    return TouchHitPad(
      minWidth: 44,
      minHeight: 38,
      enabled: touch,
      child: FocusTap(
        onTap: off ? null : widget.onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          enabled: !off,
          label: widget.semanticsLabel ?? widget.label,
          onTap: off ? null : widget.onTap,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: off || touch ? MouseCursor.defer : SystemMouseCursors.click,
            onEnter: touch ? null : (_) => setState(() => _hover = true),
            onExit: touch ? null : (_) => setState(() => _hover = false),
            child: NoSelectTap(
              behavior: HitTestBehavior.opaque,
              onTap: off ? null : widget.onTap,
              child: Container(
                height: (widget.compact ? (touch ? 31 : 27) : (touch ? 36 : 30)) * k,
                padding: EdgeInsets.symmetric(horizontal: (widget.compact ? 10 : 12) * k),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: bg,
                  border: (widget.primary && !off) ? null : Border.all(color: borderCol, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: Text(
                  widget.busy ? '正在提交…' : widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(
                    12.0,
                    weight: FontWeight.w600,
                    color: fg,
                  ).copyWith(leadingDistribution: TextLeadingDistribution.even),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 顯示「成員名 · CLI · 模型」：寬度充裕時完整呈現三項；寬度不足時依序省略 CLI 名稱、模型名稱，
/// 並透過 [TitleTip] 與無障礙語意提供完整資訊。
class _MemberAgentModelText extends StatelessWidget {
  const _MemberAgentModelText({
    required this.ownerName,
    required this.agentLabel,
    this.model,
    required this.style,
    this.omitAgentAlways = false,
    this.includeSemantics = false,
  });

  final String ownerName;
  final String agentLabel;
  final String? model;
  final TextStyle style;
  final bool omitAgentAlways;
  final bool includeSemantics;

  String get fullText =>
      [ownerName, if (agentLabel.isNotEmpty) agentLabel, if (model != null && model!.isNotEmpty) model!].join(' · ');

  String get compactText => [ownerName, if (model != null && model!.isNotEmpty) model!].join(' · ');

  @override
  Widget build(BuildContext context) {
    final full = fullText;
    final compact = compactText;
    return TitleTip(
      message: full,
      child: LayoutBuilder(
        builder: (context, constraints) {
          var shown = omitAgentAlways ? compact : full;
          if (constraints.maxWidth.isFinite) {
            final effectiveStyle = DefaultTextStyle.of(context).style.merge(style);
            final dir = Directionality.of(context);
            final scaler = MediaQuery.textScalerOf(context);
            final avail = math.max(0.0, constraints.maxWidth - 2.0);
            bool exceeds(String s) {
              final tp = TextPainter(
                text: TextSpan(text: s, style: effectiveStyle),
                maxLines: 1,
                ellipsis: '…',
                textDirection: dir,
                textScaler: scaler,
              )..layout(maxWidth: avail);
              final did = tp.didExceedMaxLines;
              tp.dispose();
              return did;
            }

            if (!omitAgentAlways && shown != compact && exceeds(shown)) {
              shown = compact;
            }
            if (shown != ownerName && exceeds(shown)) {
              shown = ownerName;
            }
          }
          final textWidget = Text(shown, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
          if (!includeSemantics || shown == full) return textWidget;
          return Semantics(label: full, excludeSemantics: true, child: textWidget);
        },
      ),
    );
  }
}
