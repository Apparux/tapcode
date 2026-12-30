// 統籌休假、銷假、交接詳情對話框與狀態橫幅。
// - 開始休假對話框（[showLeaderLeaveSheet]）：另開新會話當臨時統籌，重用 TeamMemberOptionBar（CLI、配置、模型、思考強度、
//   審批模式）與 team_vacation_pickers.dart（回歸日期／時間或手動銷假）；交接說明支援「请统筹撰写交接说明」、編輯、清空
//   （最多 4000 字），409 leader_busy 逐條列出阻擋原因並附原統籌會話入口，不自動中斷或批准。
// - 銷假對話框（[showLeaderReturnSheet]）：方向 inbound，支援回程交接說明與「请临时统筹撰写交接说明」，409 leader_busy 逐條
//   列出阻擋原因並附臨時統籌會話入口。
// - 交接詳情對話框（[showLeaderHandoffDetailSheet]）：讀取 GET L/{termId}，呈現階段、交接說明、外掛唯讀壓縮摘要（含未知
//   輪數與截短標記、「背景资料，以当前任务清单为准」）、自動清單分頁與最近一次結果。
// - 狀態橫幅（[TeamLeaderLeaveBanner]）：交接中、候任確認中、代理當值、到期忙碌與全員休假（「当前没有可接任务的成员」）。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../api/api.dart' show ApiError;
import '../../cli/index.dart' show StartOptions, startArgs;
import '../../logic/settings_nav.dart' show agentLabel;
import '../../logic/team.dart';
import '../../state/teams.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/markdown.dart' show MarkdownView;
import '../../ui/sheet.dart';
import '../../ui/toast.dart';
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart';
import '../session/addon_field.dart' show AddonField, FieldAddons, fieldAddonsFor;
import 'team_member_detail.dart' show debugVacationNowLocal, debugVacationNowMs, debugVacationUtcOffset;
import 'team_member_options.dart';
import 'team_tap.dart';
import 'team_vacation_pickers.dart';

/// 取得目前統籌會話的輸入權憑證（團隊頁直接連線統籌時由 SessionScreen 提供，未取得或舊團隊頁為 null）。
typedef LeaderControlContext = ({String? page, String? ownerKey}) Function();

/// 打開「统筹休假」對話框（僅在 `capabilities.teamLeaderLeave == true` 時顯示入口）。
Future<TeamLeaderLeaveStartResult?> showLeaderLeaveSheet(
  BuildContext context, {
  required ServerSpace space,
  required TeamController controller,
  required TeamSummary summary,
  required ValueChanged<String> onOpenSession,
  LeaderControlContext? controlContext,
}) {
  return showSheet<TeamLeaderLeaveStartResult>(
    context,
    title: '统筹休假',
    width: 580,
    builder: (sheetCtx) => _LeaderLeaveSheetBody(
      space: space,
      controller: controller,
      initialSummary: summary,
      onOpenSession: (sid) {
        if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
        onOpenSession(sid);
      },
      controlContext: controlContext,
    ),
  );
}

/// 打開「统筹销假」對話框（方向 `inbound`，支援回程交接說明與 409 忙碌清單）。
Future<TeamLeaderLeaveStartResult?> showLeaderReturnSheet(
  BuildContext context, {
  required TeamController controller,
  required TeamSummary summary,
  required ValueChanged<String> onOpenSession,
  LeaderControlContext? controlContext,
}) {
  return showSheet<TeamLeaderLeaveStartResult>(
    context,
    title: '统筹销假',
    width: 560,
    builder: (sheetCtx) => _LeaderReturnSheetBody(
      controller: controller,
      initialSummary: summary,
      onOpenSession: (sid) {
        if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
        onOpenSession(sid);
      },
      controlContext: controlContext,
    ),
  );
}

/// 打開「交接详情」對話框（讀取 `GET L/{termId}`，呈現階段、壓縮摘要、交接清單與最近一次結果）。
Future<void> showLeaderHandoffDetailSheet(
  BuildContext context, {
  required TeamController controller,
  required String termId,
  required ValueChanged<String> onOpenSession,
}) {
  return showSheet<void>(
    context,
    title: '统筹交接详情',
    width: 580,
    builder: (sheetCtx) => _LeaderHandoffDetailBody(
      controller: controller,
      termId: termId,
      onOpenSession: (sid) {
        if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
        onOpenSession(sid);
      },
    ),
  );
}

/// 統籌頁與團隊頁頂部的統籌休假／交接／全員休假狀態橫幅。
class TeamLeaderLeaveBanner extends StatefulWidget {
  const TeamLeaderLeaveBanner({
    super.key,
    required this.summary,
    this.termDetail,
    this.canLeaderLeave = false,
    this.onOpenReturn,
    this.onOpenDetail,
    this.onOpenSession,
  });

  final TeamSummary summary;
  final TeamLeaderTermDetail? termDetail;
  final bool canLeaderLeave;
  final VoidCallback? onOpenReturn;
  final ValueChanged<String>? onOpenDetail;
  final ValueChanged<String>? onOpenSession;

  @override
  State<TeamLeaderLeaveBanner> createState() => _TeamLeaderLeaveBannerState();
}

class _TeamLeaderLeaveBannerState extends State<TeamLeaderLeaveBanner> {
  /// 正常代理當值期間依任期 ID 記錄展開狀態（預設折疊為緊湊單行小條；交接中或到期未歸自動展開）。
  final _expandedByTermId = <String, bool>{};

  @override
  Widget build(BuildContext context) {
    final summary = widget.summary;
    final termDetail = widget.termDetail;
    final vac = widget.canLeaderLeave ? summary.leaderVacation : null;
    final allOff = widget.canLeaderLeave && summary.allRegularMembersOnVacation;
    if (vac == null && !allOff) return const SizedBox.shrink();

    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final items = <Widget>[];
    var allOffMerged = false;

    if (vac != null) {
      final nowMs = debugVacationNowMs ?? clock.now().millisecondsSinceEpoch;
      final overdue = isLeaderReturnOverdue(summary, detail: termDetail, nowMs: nowMs);
      final deputySid = summary.actingLeader?.sessionId ?? vac.deputySessionId;
      final primarySid = summary.primaryLeader?.sessionId ?? summary.primaryLeaderSessionId;
      final toneColor = overdue || vac.isTransitioning ? c.warning : c.brand;
      final collapsible = vac.isActive && !vac.isTransitioning && !overdue;
      final expanded = !collapsible || (_expandedByTermId[vac.id] ?? false);

      final String headline;
      String? subline;
      if (vac.isHandingOver) {
        headline = '正在交接 · 等待临时统筹确认接任';
        subline = '交接完成前将暂存新的团队通知，不会丢失。';
      } else if (vac.isReturning) {
        headline = '正在交接 · 等待原统筹确认回归';
        subline = '原统筹确认接收回程交接包后将自动恢复当值。';
      } else if (overdue) {
        headline = leaderReturnOverdueBusyText;
        final blockers = overdueReturnBlockers(summary, termDetail);
        if (blockers.isNotEmpty) {
          subline = blockers.map(leaderBlockerText).join('；');
        }
      } else {
        final untilText = vac.until == null
            ? '需手动销假'
            : '${formatVacationReturnTime(vac.until!, nowLocal: debugVacationNowLocal(), utcOffset: debugVacationUtcOffset)} 回归';
        headline = '休假中，由临时统筹代理 · $untilText';
        final actingName = summary.actingLeader?.displayName ?? summary.actingLeaderMember?.displayName;
        if (actingName != null && actingName.isNotEmpty) {
          subline = actingName == '临时统筹' ? '当前由临时统筹当值处理团队协作。' : '当前由「$actingName」（临时统筹）当值处理团队协作。';
        }
      }

      void toggleExpanded() {
        if (!collapsible) return;
        setState(() {
          _expandedByTermId[vac.id] = !expanded;
        });
      }

      if (collapsible && !expanded) {
        allOffMerged = allOff;
        items.add(
          Container(
            key: const ValueKey('leader-leave-banner'),
            decoration: BoxDecoration(
              color: toneColor.withValues(alpha: 0.08),
              border: Border.all(color: toneColor.withValues(alpha: 0.28), width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            ),
            child: TeamTap(
              key: const ValueKey('leader-leave-banner-toggle'),
              label: allOff ? '$headline，$teamAllMembersOnVacationText，已折叠，点击展开' : '$headline，已折叠，点击展开',
              excludeSemantics: true,
              radius: TapSizes.radiusMd * k,
              onTap: toggleExpanded,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 3 * k,
                  children: [
                    Row(
                      spacing: 7 * k,
                      children: [
                        TapIconView(TapIcon.calendarClock, size: 13.5, color: toneColor),
                        Expanded(
                          child: Text(
                            headline,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(11.6, height: 16.0, weight: FontWeight.w500, color: c.fg),
                          ),
                        ),
                        TapIconView(TapIcon.chevronDown, size: 14 * k, color: c.mutedFg),
                      ],
                    ),
                    if (allOff)
                      Row(
                        key: const ValueKey('all-members-vacation-banner'),
                        spacing: 6 * k,
                        children: [
                          TapIconView(TapIcon.triangleAlert, size: 12, color: c.warning),
                          Expanded(
                            child: Text(
                              teamAllMembersOnVacationText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(11.0, height: 15.0, weight: FontWeight.w500, color: c.warning),
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      } else {
        final headerRow = Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 2 * k),
              child: TapIconView(overdue ? TapIcon.triangleAlert : TapIcon.calendarClock, size: 14, color: toneColor),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2 * k,
                children: [
                  Text(
                    headline,
                    style: TapText.sans(12.0, height: 17.0, weight: FontWeight.w600, color: c.fg),
                  ),
                  if (subline != null) Text(subline, style: TapText.sans(11.2, height: 16.0, color: c.fg2)),
                ],
              ),
            ),
            if (collapsible)
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: TapIconView(TapIcon.chevronUp, size: 14 * k, color: c.mutedFg),
              ),
          ],
        );
        items.add(
          Container(
            key: const ValueKey('leader-leave-banner'),
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
            decoration: BoxDecoration(
              color: toneColor.withValues(alpha: 0.10),
              border: Border.all(color: toneColor.withValues(alpha: 0.32), width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                if (collapsible)
                  TeamTap(
                    key: const ValueKey('leader-leave-banner-toggle'),
                    label: [headline, ?subline, '已展开，点击收起'].join('，'),
                    excludeSemantics: true,
                    radius: TapSizes.radiusSm * k,
                    onTap: toggleExpanded,
                    child: headerRow,
                  )
                else
                  headerRow,
                Wrap(
                  spacing: 6 * k,
                  runSpacing: 6 * k,
                  children: [
                    if (vac.isActive && !summary.archived && widget.onOpenReturn != null)
                      TapButton(
                        label: overdue ? '重试销假' : '销假',
                        primary: overdue,
                        small: true,
                        onPressed: widget.onOpenReturn,
                      ),
                    if (widget.onOpenDetail != null && vac.id.isNotEmpty)
                      TapButton(label: '查看交接详情', small: true, onPressed: () => widget.onOpenDetail!(vac.id)),
                    if (overdue && deputySid != null && deputySid.isNotEmpty && widget.onOpenSession != null)
                      TapButton(label: '进入临时统筹会话', small: true, onPressed: () => widget.onOpenSession!(deputySid)),
                    if (vac.isActive &&
                        !overdue &&
                        primarySid != null &&
                        primarySid.isNotEmpty &&
                        widget.onOpenSession != null)
                      TapButton(label: '查看原统筹会话', small: true, onPressed: () => widget.onOpenSession!(primarySid)),
                  ],
                ),
              ],
            ),
          ),
        );
      }
    }

    if (allOff && !allOffMerged) {
      items.add(
        Container(
          key: const ValueKey('all-members-vacation-banner'),
          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
          decoration: BoxDecoration(
            color: c.warning.withValues(alpha: 0.10),
            border: Border.all(color: c.warning.withValues(alpha: 0.30), width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          ),
          child: Row(
            spacing: 7 * k,
            children: [
              TapIconView(TapIcon.calendarClock, size: 13.5, color: c.warning),
              Expanded(
                child: Text(
                  teamAllMembersOnVacationText,
                  style: TapText.sans(11.6, height: 16.5, weight: FontWeight.w500, color: c.warning),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (items.length == 1) return items.first;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 6 * k, children: items);
  }
}

/// 忙碌 409 `leader_busy` 原因清單與原／臨時統籌會話入口卡片（不自動中斷或批准）。
class LeaderBusyBlockersCard extends StatelessWidget {
  const LeaderBusyBlockersCard({
    super.key,
    required this.error,
    required this.sessionLabel,
    this.fallbackSessionId,
    this.onOpenSession,
  });

  final TeamLeaderBusyError error;
  final String sessionLabel;
  final String? fallbackSessionId;
  final ValueChanged<String>? onOpenSession;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final targetSid =
        error.blockers.map((b) => b.sessionId).whereType<String>().where((s) => s.isNotEmpty).firstOrNull ??
        fallbackSessionId;

    return Container(
      key: const ValueKey('leader-busy-blockers'),
      padding: EdgeInsets.all(10 * k),
      decoration: BoxDecoration(
        color: c.destructive.withValues(alpha: 0.08),
        border: Border.all(color: c.destructive.withValues(alpha: 0.35), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              TapIconView(TapIcon.triangleAlert, size: 14, color: c.destructive),
              Expanded(
                child: Text(
                  error.message,
                  style: TapText.sans(12.0, height: 17.0, weight: FontWeight.w600, color: c.destructive),
                ),
              ),
            ],
          ),
          if (error.blockers.isNotEmpty)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 3 * k,
              children: [
                for (final blocker in error.blockers)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 6 * k,
                    children: [
                      Text(
                        '·',
                        style: TapText.sans(11.6, height: 16.5, weight: FontWeight.w700, color: c.destructive),
                      ),
                      Expanded(
                        child: Text(leaderBlockerText(blocker), style: TapText.sans(11.6, height: 16.5, color: c.fg)),
                      ),
                    ],
                  ),
              ],
            ),
          if (targetSid != null && targetSid.isNotEmpty && onOpenSession != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TapButton(label: sessionLabel, small: true, onPressed: () => onOpenSession!(targetSid)),
            ),
        ],
      ),
    );
  }
}

// ── 開始統籌休假對話框 ──

class _LeaderLeaveSheetBody extends StatefulWidget {
  const _LeaderLeaveSheetBody({
    required this.space,
    required this.controller,
    required this.initialSummary,
    required this.onOpenSession,
    this.controlContext,
  });

  final ServerSpace space;
  final TeamController controller;
  final TeamSummary initialSummary;
  final ValueChanged<String> onOpenSession;
  final LeaderControlContext? controlContext;

  @override
  State<_LeaderLeaveSheetBody> createState() => _LeaderLeaveSheetBodyState();
}

class _LeaderLeaveSheetBodyState extends State<_LeaderLeaveSheetBody> {
  late String _agent;
  StartOptions _start = const StartOptions();
  String? _profile;

  VacationDateValue? _returnDate;
  VacationTimeValue _returnTime = (hour: 9, minute: 0);
  var _fromQuota = false;

  final _noteCtrl = TextEditingController();
  final _noteFocus = FocusNode();
  TeamLeaderHandoffDraft? _draft;

  /// 交接說明僅提供手動「转为繁体」與同步預覽，保存原文不自動轉換；實際送達臨時統籌時由後端依該 CLI 設定處理。
  late final FieldAddons _noteAddons = fieldAddonsFor(api: widget.space.api, agent: '');

  /// 使用者目前在輸入框裡看到並編輯的那一版基準文字、草稿 ID 與修訂號。
  /// 僅在同步遠端正文或 PUT 成功時更新；本地有未保存修改時收到遠端新版不覆蓋此修訂號，確保後端能檢出 `stale_revision`。
  var _baseText = '';
  var _lastSeenText = '';
  String? _baseDraftId;
  var _baseDraftRevision = 0;
  var _remoteDraftChanged = false;
  var _draftLoadSerial = 0;

  var _loadingDraft = true;
  var _generatingDraft = false;
  var _savingDraft = false;
  var _quotaBlockedGenerate = false;
  var _previewNote = false;
  TextSelection? _savedNoteSelection;
  String? _savedNoteText;
  String? _clearedNoteBackup;
  Timer? _clearedUndoTimer;
  String? _draftError;

  var _submitting = false;
  TeamLeaderBusyError? _busyError;
  String? _submitError;
  String? _lastTrackedDraftKey;

  // 各寫入意圖的冪等鍵：對話框存活期間同一操作沿用同一 requestId（與伺服器版本號無關），
  // 並記錄發起該操作時的基準版本供重試與 409 stale_revision 重讀對帳；成功、改內容或非暫時性拒絕後重置。
  String? _generateReqId;
  String? _generateReqFp;
  int? _generateOriginEpoch;
  int? _generateOriginDraftRev;
  String? _saveReqId;
  String? _saveReqFp;
  int? _saveOriginEpoch;
  int? _saveOriginDraftRev;
  String? _submitReqId;
  String? _submitReqFp;
  int? _submitOriginEpoch;
  String? _submitOriginTermId;
  String? _submitOriginDraftId;
  int? _submitOriginDraftRev;

  void _clearGenerateReq() {
    _generateReqId = null;
    _generateReqFp = null;
    _generateOriginEpoch = null;
    _generateOriginDraftRev = null;
  }

  void _clearSaveReq() {
    _saveReqId = null;
    _saveReqFp = null;
    _saveOriginEpoch = null;
    _saveOriginDraftRev = null;
  }

  void _clearSubmitReq() {
    _submitReqId = null;
    _submitReqFp = null;
    _submitOriginEpoch = null;
    _submitOriginTermId = null;
    _submitOriginDraftId = null;
    _submitOriginDraftRev = null;
  }

  bool get _noteDirty => _noteCtrl.text != _baseText;

  TeamSummary get _summary => widget.controller.summary ?? widget.initialSummary;
  TeamMember? get _primaryLeader => _summary.primaryLeader;

  List<String> get _agentChoices {
    final ids = <String>[];
    for (final raw in widget.space.agents) {
      final id = raw['id'] as String?;
      final avail = raw['available'] != false;
      if (id != null && id != 'shell' && avail && !ids.contains(id)) ids.add(id);
    }
    if (ids.isEmpty) return const ['claude', 'codex'];
    return ids;
  }

  int _nowMs() => debugVacationNowMs ?? clock.now().millisecondsSinceEpoch;
  DateTime _nowLocal() => vacationUtcToLocal(_nowMs(), utcOffset: debugVacationUtcOffset);

  ({VacationDateValue date, VacationTimeValue time}) _partsFromUtc(int utcMs) {
    final dt = vacationUtcToLocal(utcMs, utcOffset: debugVacationUtcOffset);
    return (date: (year: dt.year, month: dt.month, day: dt.day), time: (hour: dt.hour, minute: dt.minute));
  }

  bool get _isDraftWriting =>
      _generatingDraft ||
      _draft?.isWriting == true ||
      _summary.leaderHandoffDraft?.isOutbound == true && _summary.leaderHandoffDraft?.isWriting == true;

  bool get _primaryQuotaExhausted {
    if (_quotaBlockedGenerate) return true;
    final lead = _primaryLeader;
    if (lead == null) return false;
    return lead.isQuotaExhausted || lead.quota?.exhausted == true;
  }

  @override
  void initState() {
    super.initState();
    final primaryAgent = _primaryLeader?.agent;
    final choices = _agentChoices;
    _agent = (primaryAgent != null && choices.contains(primaryAgent)) ? primaryAgent : choices.first;
    final quotaReset = _primaryLeader == null ? null : defaultVacationUntil(_primaryLeader!, nowMs: _nowMs());
    if (quotaReset != null) {
      final parts = _partsFromUtc(quotaReset);
      _returnDate = parts.date;
      _returnTime = parts.time;
      _fromQuota = true;
    } else {
      final seed = _partsFromUtc(_nowMs() + 3600 * 1000);
      _returnTime = seed.time;
    }
    _noteCtrl.addListener(_onNoteChanged);
    widget.controller.addListener(_onControllerChanged);
    ensureTeamModels(widget.space, _agent, _onModelsLoaded);
    unawaited(_loadDraft());
  }

  @override
  void dispose() {
    _clearedUndoTimer?.cancel();
    widget.controller.removeListener(_onControllerChanged);
    _noteCtrl
      ..removeListener(_onNoteChanged)
      ..dispose();
    _noteFocus.dispose();
    super.dispose();
  }

  void _onModelsLoaded() {
    if (mounted) setState(() {});
  }

  void _applyReturnPreset(int utcMs, {bool fromQuota = false}) {
    final parts = _partsFromUtc(utcMs);
    setState(() {
      _returnDate = parts.date;
      _returnTime = parts.time;
      _fromQuota = fromQuota;
      _submitError = null;
    });
  }

  void _clearDraftWithUndo() {
    final backup = _noteCtrl.text;
    if (backup.isEmpty) return;
    _clearedUndoTimer?.cancel();
    _noteCtrl.clear();
    setState(() {
      _clearedNoteBackup = backup;
      _draftError = null;
    });
    _clearedUndoTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _clearedNoteBackup = null);
    });
    showToast(context, '已清空交接说明', duration: const Duration(seconds: 4), action: (label: '撤销', run: _undoClearDraft));
  }

  void _undoClearDraft() {
    final backup = _clearedNoteBackup;
    if (backup == null || !mounted) return;
    _clearedUndoTimer?.cancel();
    _noteCtrl.value = TextEditingValue(
      text: backup,
      selection: TextSelection.collapsed(offset: backup.length),
    );
    setState(() {
      _clearedNoteBackup = null;
      _draftError = null;
    });
  }

  void _onNoteChanged() {
    // TextEditingController 在游標或選取變動時也會觸發監聽，只有正文實際改變時才重建介面。
    final current = _noteCtrl.text;
    if (current == _lastSeenText) return;
    _lastSeenText = current;
    if (current.isNotEmpty && _clearedNoteBackup != null) {
      _clearedUndoTimer?.cancel();
      _clearedNoteBackup = null;
    }
    if (mounted) setState(() {});
  }

  void _syncNoteText(String text, {String? draftId, int? revision}) {
    _noteCtrl.removeListener(_onNoteChanged);
    _noteCtrl.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _baseText = text;
    _lastSeenText = text;
    if (draftId != null) _baseDraftId = draftId;
    if (revision != null) _baseDraftRevision = revision;
    _remoteDraftChanged = false;
    _noteCtrl.addListener(_onNoteChanged);
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final summaryDraft = _summary.leaderHandoffDraft;
    if (summaryDraft != null && summaryDraft.isOutbound) {
      final key = '${summaryDraft.id}:${summaryDraft.state}:${summaryDraft.revision}:${summaryDraft.updatedAt}';
      if (key != _lastTrackedDraftKey) {
        _lastTrackedDraftKey = key;
        unawaited(_loadDraft(silent: true));
        return;
      }
    }
    setState(() {});
  }

  Future<void> _loadDraft({bool silent = false, bool forceSync = false}) async {
    final serial = ++_draftLoadSerial;
    if (!silent) {
      setState(() {
        _loadingDraft = true;
        _draftError = null;
      });
    }
    try {
      final loaded = await widget.controller.loadLeaderHandoffDraft(direction: 'outbound');
      if (!mounted || serial != _draftLoadSerial) return;
      setState(() {
        _draft = loaded;
        _loadingDraft = false;
        _draftError = loaded?.isFailed == true ? (loaded?.error ?? '撰写交接说明失败，可手动填写或留空') : null;
        if (loaded == null) {
          if (forceSync || !_noteDirty) {
            _baseDraftId = null;
            _baseDraftRevision = 0;
            _syncNoteText('');
          }
        } else if (forceSync || !_noteDirty) {
          _syncNoteText(loaded.text ?? '', draftId: loaded.id, revision: loaded.revision);
        } else if (loaded.id != _baseDraftId || loaded.revision != _baseDraftRevision) {
          // 使用者已有未保存修改：不覆蓋輸入框，也保留使用者編輯時所依據的修訂號。
          _remoteDraftChanged = true;
        }
      });
    } catch (failure) {
      if (!mounted || serial != _draftLoadSerial) return;
      setState(() {
        _loadingDraft = false;
        _draftError = leaderLeaveFailureMessage(failure, fallbackAction: '读取交接说明');
      });
    }
  }

  Future<void> _generateDraft() async {
    if (_isDraftWriting || _primaryQuotaExhausted || _submitting) return;
    final ctrl = widget.controlContext?.call();
    final fp = leaderLeaveGenerateIntentKey(direction: 'outbound');
    if (_generateReqId == null || _generateReqFp != fp) {
      _generateReqId = widget.controller.nextLeaderLeaveRequestId();
      _generateReqFp = fp;
      _generateOriginEpoch = _summary.leadershipEpoch;
      _generateOriginDraftRev = _baseDraftRevision;
    }
    final requestId = _generateReqId!;
    final expectedEpoch = _generateOriginEpoch ?? _summary.leadershipEpoch;
    final expectedDraftRev = _generateOriginDraftRev ?? _baseDraftRevision;
    setState(() {
      _generatingDraft = true;
      _draftError = null;
      _busyError = null;
      _submitError = null;
    });
    try {
      final draft = await widget.controller.generateLeaderHandoffDraft(
        requestId: requestId,
        direction: 'outbound',
        expectedEpoch: expectedEpoch,
        expectedDraftRevision: expectedDraftRev,
        page: ctrl?.page,
        ownerKey: ctrl?.ownerKey,
      );
      _clearGenerateReq();
      ++_draftLoadSerial;
      if (!mounted) return;
      setState(() {
        _draft = draft;
        _baseDraftId = draft.id;
        _baseDraftRevision = draft.revision;
        _baseText = _noteCtrl.text;
        _lastSeenText = _noteCtrl.text;
        _remoteDraftChanged = false;
        _generatingDraft = false;
      });
    } catch (failure) {
      if (isLeaderLeaveStaleRevisionError(failure)) {
        TeamLeaderHandoffDraft? latest;
        try {
          latest = await widget.controller.loadLeaderHandoffDraft(direction: 'outbound');
        } catch (_) {}
        if (isLeaderDraftGenerateApplied(latest, priorRevision: expectedDraftRev)) {
          _clearGenerateReq();
          ++_draftLoadSerial;
          if (!mounted) return;
          setState(() {
            _draft = latest;
            _baseDraftId = latest!.id;
            _baseDraftRevision = latest.revision;
            _baseText = _noteCtrl.text;
            _lastSeenText = _noteCtrl.text;
            _remoteDraftChanged = false;
            _generatingDraft = false;
          });
          return;
        }
        if (latest != null && mounted) {
          ++_draftLoadSerial;
          setState(() {
            _draft = latest;
            if (_noteDirty) {
              _remoteDraftChanged = true;
            } else {
              _syncNoteText(latest!.text ?? '', draftId: latest.id, revision: latest.revision);
            }
          });
        }
      }
      if (failure is! ApiError || !failure.transient) {
        _clearGenerateReq();
      }
      if (!mounted) return;
      final busy = parseLeaderBusyError(failure);
      final code = apiErrorCode(failure);
      setState(() {
        _generatingDraft = false;
        if (busy != null) {
          _busyError = busy;
        } else {
          if (code == 'quota_exhausted') _quotaBlockedGenerate = true;
          _draftError = leaderLeaveFailureMessage(failure, fallbackAction: '生成交接说明');
        }
      });
    }
  }

  Future<TeamLeaderHandoffDraft?> _saveDraftIfNeeded({required bool explicit}) async {
    final sentText = _noteCtrl.text;
    final lengthErr = leaderHandoffNoteError(sentText);
    if (lengthErr != null) {
      setState(() => _draftError = lengthErr);
      return null;
    }
    final fp = leaderLeaveSaveDraftIntentKey(direction: 'outbound', text: sentText);
    if (_saveReqId == null || _saveReqFp != fp) {
      _saveReqId = widget.controller.nextLeaderLeaveRequestId();
      _saveReqFp = fp;
      _saveOriginEpoch = _summary.leadershipEpoch;
      _saveOriginDraftRev = _baseDraftRevision;
    }
    final requestId = _saveReqId!;
    final expectedEpoch = _saveOriginEpoch ?? _summary.leadershipEpoch;
    final expectedRev = _saveOriginDraftRev ?? _baseDraftRevision;
    final ctrl = widget.controlContext?.call();
    setState(() {
      _savingDraft = true;
      _draftError = null;
    });
    try {
      final saved = await widget.controller.saveLeaderHandoffDraft(
        requestId: requestId,
        direction: 'outbound',
        expectedEpoch: expectedEpoch,
        expectedDraftRevision: expectedRev,
        text: sentText,
        page: ctrl?.page,
        ownerKey: ctrl?.ownerKey,
      );
      _clearSaveReq();
      ++_draftLoadSerial;
      if (!mounted) return saved;
      setState(() {
        _draft = saved;
        // 僅把基準更新為本次送出的原文與最新修訂號，不改寫輸入框；若保存途中使用者繼續打字，_noteDirty 自動保持為 true。
        _baseText = sentText;
        _baseDraftId = saved.id;
        _baseDraftRevision = saved.revision;
        _remoteDraftChanged = false;
        _savingDraft = false;
      });
      if (explicit) showToast(context, sentText.trim().isEmpty ? '已清空交接说明' : '已保存交接说明');
      return saved;
    } catch (failure) {
      if (isLeaderLeaveStaleRevisionError(failure)) {
        TeamLeaderHandoffDraft? latest;
        try {
          latest = await widget.controller.loadLeaderHandoffDraft(direction: 'outbound');
        } catch (_) {}
        if (isLeaderDraftSaveApplied(latest, expectedText: sentText, priorRevision: expectedRev)) {
          _clearSaveReq();
          ++_draftLoadSerial;
          if (!mounted) return latest;
          setState(() {
            _draft = latest;
            _baseText = sentText;
            _baseDraftId = latest!.id;
            _baseDraftRevision = latest.revision;
            _remoteDraftChanged = false;
            _savingDraft = false;
          });
          if (explicit) showToast(context, sentText.trim().isEmpty ? '已清空交接说明' : '已保存交接说明');
          return latest;
        }
        if (latest != null && mounted) {
          ++_draftLoadSerial;
          setState(() {
            _draft = latest;
            _remoteDraftChanged = true;
          });
        }
      }
      if (failure is! ApiError || !failure.transient) {
        _clearSaveReq();
      }
      if (!mounted) return null;
      setState(() {
        _savingDraft = false;
        _draftError = leaderLeaveFailureMessage(failure, fallbackAction: '保存交接说明');
      });
      return null;
    }
  }

  Future<void> _submit() async {
    if (_submitting || _isDraftWriting || _savingDraft) return;
    final noteErr = leaderHandoffNoteError(_noteCtrl.text);
    if (noteErr != null) {
      setState(() => _draftError = noteErr);
      return;
    }
    int? until;
    if (_returnDate case final date?) {
      final parsed = vacationLocalPartsToUtcMs(
        year: date.year,
        month: date.month,
        day: date.day,
        hour: _returnTime.hour,
        minute: _returnTime.minute,
        utcOffset: debugVacationUtcOffset,
      );
      if (parsed == null) {
        setState(() => _submitError = '所选日期或时间无效，请重新选择');
        return;
      }
      if (parsed <= _nowMs()) {
        setState(() => _submitError = '回归时间必须晚于当前时间');
        return;
      }
      until = parsed;
    }

    setState(() {
      _submitting = true;
      _busyError = null;
      _submitError = null;
      _draftError = null;
    });

    // 若使用者有未保存的編輯（含保存途中繼續輸入的文字），提交前逐輪保存到最新文字再凍結。
    for (var round = 0; round < 5 && _noteDirty; round++) {
      final currentText = _noteCtrl.text;
      if (currentText.isEmpty && _baseDraftId == null && _draft == null) break;
      final saved = await _saveDraftIfNeeded(explicit: false);
      if (!mounted) return;
      if (saved == null) {
        setState(() => _submitting = false);
        return;
      }
    }

    final noteText = _noteCtrl.text;
    final draftId = _baseDraftId ?? _draft?.id;
    final draftRev = _baseDraftRevision;
    final hasNote = noteText.trim().isNotEmpty && draftId != null && draftId.isNotEmpty;
    final launchArgs = startArgs(_agent, _start);
    final fp = leaderLeaveStartIntentKey(
      until: until,
      agent: _agent,
      profileId: _profile,
      start: _start,
      noteText: noteText,
    );
    if (_submitReqId == null || _submitReqFp != fp) {
      _submitReqId = widget.controller.nextLeaderLeaveRequestId();
      _submitReqFp = fp;
      _submitOriginEpoch = _summary.leadershipEpoch;
      _submitOriginTermId = _summary.leaderVacation?.id;
      _submitOriginDraftId = hasNote ? draftId : null;
      _submitOriginDraftRev = hasNote ? draftRev : null;
    }
    final requestId = _submitReqId!;
    final expectedEpoch = _submitOriginEpoch ?? _summary.leadershipEpoch;
    final priorTermId = _submitOriginTermId;
    final sentDraftId = _submitOriginDraftId;
    final sentDraftRev = _submitOriginDraftRev;
    final ctrl = widget.controlContext?.call();
    final defaultContextWindows = ViewPrefs.of(context).agentDefaultContextWindows;
    final resolvedWindow = (_start.contextWindow != null && _start.contextWindow! > 0)
        ? _start.contextWindow
        : (_agent == 'agy' && (defaultContextWindows['agy'] ?? 0) > 0 ? defaultContextWindows['agy'] : null);
    try {
      final result = await widget.controller.startLeaderLeave(
        requestId: requestId,
        expectedEpoch: expectedEpoch,
        until: until,
        agent: _agent,
        profileId: _profile,
        model: _start.model == 'default' ? null : _start.model,
        effort: _start.effort == 'auto' ? null : _start.effort,
        approvalMode: _start.mode == 'default' ? null : _start.mode,
        speed: _start.speed == 'auto' ? null : _start.speed,
        contextWindow: resolvedWindow,
        args: launchArgs.isEmpty ? null : launchArgs,
        draftId: sentDraftId,
        draftRevision: sentDraftRev,
        page: ctrl?.page,
        ownerKey: ctrl?.ownerKey,
      );
      _clearSubmitReq();
      if (!mounted) return;
      Navigator.of(context).pop(result);
    } catch (failure) {
      String? conflictMessage;
      if (isLeaderLeaveStaleRevisionError(failure) || isLeaderLeaveInProgressError(failure)) {
        try {
          await widget.controller.refresh(incremental: true);
        } catch (_) {}
        final latest = widget.controller.summary;
        final reconciled = matchStartedLeaderLeave(
          latest,
          requestId: requestId,
          priorTermId: priorTermId,
          priorEpoch: expectedEpoch,
        );
        if (reconciled != null) {
          _clearSubmitReq();
          if (!mounted) return;
          Navigator.of(context).pop(reconciled);
          return;
        }
        final activeVac = latest?.leaderVacation;
        if (activeVac != null && activeVac.id.isNotEmpty && activeVac.id != priorTermId) {
          conflictMessage = '已有交接正在进行';
        }
      }
      if (failure is! ApiError || !failure.transient) {
        _clearSubmitReq();
      }
      if (!mounted) return;
      final busy = parseLeaderBusyError(failure);
      setState(() {
        _submitting = false;
        if (busy != null) {
          _busyError = busy;
        } else {
          _submitError = conflictMessage ?? leaderLeaveFailureMessage(failure, fallbackAction: '开启统筹休假');
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final kb = MediaQuery.viewInsetsOf(context).bottom;
    final menus = teamStartMenus(widget.space);
    final writing = _isDraftWriting;
    final noteLen = _noteCtrl.text.runes.length;
    final noteError = leaderHandoffNoteError(_noteCtrl.text);
    final nowLocal = _nowLocal();
    final todayDate = (year: nowLocal.year, month: nowLocal.month, day: nowLocal.day);
    final tomorrow = DateTime.utc(nowLocal.year, nowLocal.month, nowLocal.day + 1);
    final tomorrowNine = vacationLocalPartsToUtcMs(
      year: tomorrow.year,
      month: tomorrow.month,
      day: tomorrow.day,
      hour: 9,
      minute: 0,
      utcOffset: debugVacationUtcOffset,
    );
    final quotaReset = _primaryLeader == null ? null : defaultVacationUntil(_primaryLeader!, nowMs: _nowMs());
    final disabled = _submitting;

    Widget modeChip(String label, bool active, VoidCallback onTap) => TeamTap(
      label: label,
      onTap: disabled ? null : onTap,
      radius: TapSizes.radiusSm * k,
      child: Container(
        constraints: BoxConstraints(minHeight: touch ? 36 : 0),
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 5 * k),
        decoration: BoxDecoration(
          color: active ? c.brand.withValues(alpha: 0.14) : c.bg,
          border: Border.all(color: active ? c.brand.withValues(alpha: 0.55) : c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: Text(
            label,
            style: TapText.sans(
              11.4,
              height: 16.0,
              weight: active ? FontWeight.w600 : FontWeight.w400,
              color: active ? c.brand : c.fg2,
            ),
          ),
        ),
      ),
    );

    final mobile = UiScale.mobileOf(context);
    return PopScope(
      canPop: !_submitting,
      child: AnimatedPadding(
        duration: TapMotion.fast,
        curve: Curves.easeOut,
        padding: EdgeInsets.only(bottom: kb),
        child: Column(
          mainAxisSize: mobile ? MainAxisSize.max : MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(16 * k, 12 * k, 16 * k, 12 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12 * k,
                  children: [
                    // 1. 臨時統籌配置（另開新會話，不提供從現有成員中選）。
                    _sectionBox(
                      c,
                      k,
                      heading: '临时统筹（另开新会话）',
                      children: [
                        Text(
                          '另开新会话担任临时统筹，继承统筹角色说明与团队简报，不改变现有成员职责。',
                          style: TapText.sans(11.4, height: 16.5, color: c.mutedFg),
                        ),
                        Builder(
                          builder: (context) {
                            final cliButton = Row(
                              mainAxisSize: MainAxisSize.min,
                              spacing: 8 * k,
                              children: [
                                AgentIcon(_agent, size: 16),
                                Builder(
                                  builder: (anchor) => TapButton(
                                    label: agentLabel(_agent),
                                    small: true,
                                    onPressed: disabled
                                        ? null
                                        : () {
                                            final rect = overlayRect(anchor);
                                            showContextMenu(
                                              anchor,
                                              x: rect.left,
                                              y: rect.bottom + 4,
                                              items: [
                                                for (final id in _agentChoices)
                                                  MenuEntry(
                                                    id: id,
                                                    label: agentLabel(id),
                                                    icon: id == _agent ? TapIcon.check : null,
                                                    run: () {
                                                      setState(() {
                                                        _agent = id;
                                                        _start = const StartOptions();
                                                        _profile = null;
                                                      });
                                                      ensureTeamModels(widget.space, id, _onModelsLoaded);
                                                    },
                                                  ),
                                              ],
                                            );
                                          },
                                  ),
                                ),
                              ],
                            );
                            final optionBar = TeamMemberOptionBar(
                              agent: _agent,
                              start: _start,
                              profile: _profile,
                              menus: menus,
                              disabled: disabled,
                              onChangeStart: (patch) => setState(() => _start = _start.apply(patch)),
                              onChangeProfile: (id) =>
                                  setState(() => _profile = (id == null || id.isEmpty) ? null : id),
                            );
                            if (mobile) {
                              return Wrap(
                                spacing: 8 * k,
                                runSpacing: 6 * k,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [cliButton, optionBar],
                              );
                            }
                            return Row(
                              spacing: 8 * k,
                              children: [
                                cliButton,
                                Expanded(child: optionBar),
                              ],
                            );
                          },
                        ),
                      ],
                    ),

                    // 2. 回歸時間或手動銷假（重用 team_vacation_pickers.dart）。
                    _sectionBox(
                      c,
                      k,
                      heading: '回归时间',
                      children: [
                        Wrap(
                          spacing: 6 * k,
                          runSpacing: 6 * k,
                          children: [
                            modeChip('手动销假', _returnDate == null, () {
                              setState(() {
                                _returnDate = null;
                                _fromQuota = false;
                                _submitError = null;
                              });
                            }),
                            modeChip('定时回归', _returnDate != null, () {
                              if (_returnDate != null) return;
                              final fallback = _partsFromUtc(quotaReset ?? (_nowMs() + 3600 * 1000));
                              setState(() {
                                _returnDate = fallback.date;
                                _returnTime = fallback.time;
                                _fromQuota = quotaReset != null;
                                _submitError = null;
                              });
                            }),
                          ],
                        ),
                        if (_returnDate != null) ...[
                          if (_fromQuota)
                            Text('已自动带入原统筹额度重置时间，可自行修改。', style: TapText.sans(11.2, height: 16.0, color: c.warning)),
                          Row(
                            spacing: 8 * k,
                            children: [
                              Expanded(
                                flex: 3,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  spacing: 3 * k,
                                  children: [
                                    Text('回归日期', style: TapText.sans(10.8, height: 15.0, color: c.mutedFg)),
                                    VacationDatePickerField(
                                      value: _returnDate,
                                      minDate: todayDate,
                                      enabled: !disabled,
                                      onChanged: (next) => setState(() {
                                        _returnDate = next;
                                        _fromQuota = false;
                                        _submitError = null;
                                      }),
                                    ),
                                  ],
                                ),
                              ),
                              Expanded(
                                flex: 2,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  spacing: 3 * k,
                                  children: [
                                    Text('回归时间', style: TapText.sans(10.8, height: 15.0, color: c.mutedFg)),
                                    VacationTimePickerField(
                                      value: _returnTime,
                                      enabled: !disabled,
                                      onChanged: (next) => setState(() {
                                        _returnTime = next;
                                        _fromQuota = false;
                                        _submitError = null;
                                      }),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          Wrap(
                            spacing: 6 * k,
                            runSpacing: 6 * k,
                            children: [
                              if (quotaReset != null)
                                TapTextButton(
                                  label: '额度重置时',
                                  onPressed: disabled ? null : () => _applyReturnPreset(quotaReset, fromQuota: true),
                                ),
                              TapTextButton(
                                label: '+1 小时',
                                onPressed: disabled ? null : () => _applyReturnPreset(_nowMs() + 3600 * 1000),
                              ),
                              TapTextButton(
                                label: '+4 小时',
                                onPressed: disabled ? null : () => _applyReturnPreset(_nowMs() + 4 * 3600 * 1000),
                              ),
                              if (tomorrowNine != null)
                                TapTextButton(
                                  label: '明天 09:00',
                                  onPressed: disabled ? null : () => _applyReturnPreset(tomorrowNine),
                                ),
                            ],
                          ),
                        ],
                      ],
                    ),

                    // 3. 交接說明（選填，最多 4000 字，含「请统筹撰写交接说明」）。
                    _sectionBox(
                      c,
                      k,
                      heading: '交接说明（选填）',
                      trailing: TapButton(
                        label: '请统筹撰写交接说明',
                        small: true,
                        busy: _generatingDraft,
                        onPressed: (writing || _primaryQuotaExhausted || disabled)
                            ? null
                            : () => unawaited(_generateDraft()),
                      ),
                      children: [
                        Text(
                          '系统会自动附带任务清单、待决事项与最近一次可读的压缩摘要；此处可补充注意事项，也可留空。',
                          style: TapText.sans(11.2, height: 16.0, color: c.mutedFg),
                        ),
                        if (writing) _statusPill(c, k, color: c.brand, text: '正在撰写交接说明', icon: TapIcon.sparkles),
                        if (_primaryQuotaExhausted)
                          Text('当前额度不足，可手动填写或留空', style: TapText.sans(11.2, height: 16.0, color: c.warning)),
                        if (_loadingDraft) Text('正在读取交接说明…', style: TapText.sans(11.2, height: 16.0, color: c.mutedFg)),
                        if (_remoteDraftChanged)
                          Row(
                            spacing: 8 * k,
                            children: [
                              Expanded(
                                child: Text('交接内容已变化', style: TapText.sans(11.2, height: 16.0, color: c.warning)),
                              ),
                              TapTextButton(
                                label: '重新加载',
                                onPressed: disabled ? null : () => unawaited(_loadDraft(forceSync: true)),
                              ),
                            ],
                          ),
                        _handoffModeSwitch(
                          c,
                          k,
                          preview: _previewNote,
                          onChanged: (next) {
                            if (next == _previewNote) return;
                            if (next) {
                              _savedNoteSelection = _noteCtrl.selection;
                              _savedNoteText = _noteCtrl.text;
                              if (_noteFocus.hasFocus) _noteFocus.unfocus();
                            } else if (_savedNoteSelection != null &&
                                _savedNoteText == _noteCtrl.text &&
                                _savedNoteSelection!.isValid &&
                                _savedNoteSelection!.end <= _noteCtrl.text.length) {
                              _noteCtrl.selection = _savedNoteSelection!;
                            }
                            setState(() => _previewNote = next);
                          },
                        ),
                        Offstage(
                          offstage: _previewNote,
                          child: ExcludeFocus(
                            excluding: _previewNote,
                            child: IgnorePointer(
                              ignoring: writing || disabled,
                              child: Opacity(
                                opacity: (writing || disabled) ? 0.6 : 1.0,
                                child: Semantics(
                                  container: true,
                                  child: AddonField(
                                    controller: _noteCtrl,
                                    focusNode: _noteFocus,
                                    label: '交接说明',
                                    placeholder: '可输入进度摘要、关键约束或下一步安排（最多 4000 字）',
                                    addons: _noteAddons,
                                    minHeight: 132 * k,
                                    maxLength: 100000,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (_previewNote) _handoffNotePreviewBox(c, k, _noteCtrl.text),
                        Row(
                          spacing: 8 * k,
                          children: [
                            Text(
                              '$noteLen / $leaderHandoffNoteMaxChars',
                              style: TapText.mono(
                                10.5,
                                height: 15.0,
                                color: noteError != null ? c.destructive : c.mutedFg,
                              ),
                            ),
                            const Spacer(),
                            if (_clearedNoteBackup != null && _noteCtrl.text.isEmpty && !writing && !disabled)
                              TapTextButton(label: '撤销清空', onPressed: _undoClearDraft),
                            if (_noteCtrl.text.isNotEmpty && !writing && !disabled)
                              TapTextButton(label: '清空', onPressed: _clearDraftWithUndo),
                            if (_noteDirty && !writing && !disabled && noteError == null)
                              TapButton(
                                label: _savingDraft ? '正在保存…' : '保存草稿',
                                small: true,
                                busy: _savingDraft,
                                onPressed: _savingDraft ? null : () => unawaited(_saveDraftIfNeeded(explicit: true)),
                              ),
                          ],
                        ),
                        if (noteError != null)
                          Text(noteError, style: TapText.sans(11.2, height: 16.0, color: c.destructive)),
                        if (_draftError != null)
                          Text(_draftError!, style: TapText.sans(11.2, height: 16.0, color: c.destructive)),
                      ],
                    ),

                    // 4. 409 leader_busy 逐條原因與原會話入口，或其他錯誤訊息。
                    if (_busyError != null)
                      LeaderBusyBlockersCard(
                        error: _busyError!,
                        sessionLabel: '进入原统筹会话',
                        fallbackSessionId: _primaryLeader?.sessionId ?? _summary.primaryLeaderSessionId,
                        onOpenSession: widget.onOpenSession,
                      ),
                    if (_submitError != null)
                      Text(_submitError!, style: TapText.sans(11.6, height: 16.5, color: c.destructive)),
                  ],
                ),
              ),
            ),
            Container(
              padding: EdgeInsets.fromLTRB(
                16 * k,
                10 * k,
                16 * k,
                12 * k + (mobile && kb == 0 ? MediaQuery.viewPaddingOf(context).bottom : 0),
              ),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                spacing: 8 * k,
                children: [
                  TapButton(label: '取消', onPressed: disabled ? null : () => Navigator.of(context).pop()),
                  TapButton(
                    label: _submitting ? '正在开启…' : '开始休假',
                    primary: true,
                    busy: _submitting,
                    onPressed: (disabled || writing || _savingDraft || noteError != null)
                        ? null
                        : () => unawaited(_submit()),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── 統籌銷假對話框（方向 inbound）──

class _LeaderReturnSheetBody extends StatefulWidget {
  const _LeaderReturnSheetBody({
    required this.controller,
    required this.initialSummary,
    required this.onOpenSession,
    this.controlContext,
  });

  final TeamController controller;
  final TeamSummary initialSummary;
  final ValueChanged<String> onOpenSession;
  final LeaderControlContext? controlContext;

  @override
  State<_LeaderReturnSheetBody> createState() => _LeaderReturnSheetBodyState();
}

class _LeaderReturnSheetBodyState extends State<_LeaderReturnSheetBody> {
  final _noteCtrl = TextEditingController();
  final _noteFocus = FocusNode();
  TeamLeaderHandoffDraft? _draft;

  /// 回程交接說明僅提供手動「转为繁体」與同步預覽，保存原文不自動轉換；實際送達原統籌時由後端依該 CLI 設定處理。
  late final FieldAddons _noteAddons = fieldAddonsFor(api: widget.controller.space.api, agent: '');

  /// 使用者目前看到並編輯的回程草稿基準文字、草稿 ID 與修訂號（規則與去程對話框一致）。
  var _baseText = '';
  var _lastSeenText = '';
  String? _baseDraftId;
  var _baseDraftRevision = 0;
  var _remoteDraftChanged = false;
  var _draftLoadSerial = 0;

  var _loadingDraft = true;
  var _generatingDraft = false;
  var _savingDraft = false;
  var _quotaBlockedGenerate = false;
  var _previewNote = false;
  TextSelection? _savedNoteSelection;
  String? _savedNoteText;
  String? _clearedNoteBackup;
  Timer? _clearedUndoTimer;
  String? _draftError;

  var _submitting = false;
  TeamLeaderBusyError? _busyError;
  String? _submitError;
  String? _lastTrackedDraftKey;

  // 各寫入意圖的冪等鍵：規則與去程對話框一致（與伺服器版本號無關，409 stale_revision 時重讀對帳）。
  String? _generateReqId;
  String? _generateReqFp;
  int? _generateOriginEpoch;
  int? _generateOriginDraftRev;
  String? _saveReqId;
  String? _saveReqFp;
  int? _saveOriginEpoch;
  int? _saveOriginDraftRev;
  String? _submitReqId;
  String? _submitReqFp;
  int? _submitOriginEpoch;
  int? _submitOriginRevision;
  String? _submitOriginDraftId;
  int? _submitOriginDraftRev;

  void _clearGenerateReq() {
    _generateReqId = null;
    _generateReqFp = null;
    _generateOriginEpoch = null;
    _generateOriginDraftRev = null;
  }

  void _clearSaveReq() {
    _saveReqId = null;
    _saveReqFp = null;
    _saveOriginEpoch = null;
    _saveOriginDraftRev = null;
  }

  void _clearSubmitReq() {
    _submitReqId = null;
    _submitReqFp = null;
    _submitOriginEpoch = null;
    _submitOriginRevision = null;
    _submitOriginDraftId = null;
    _submitOriginDraftRev = null;
  }

  bool get _noteDirty => _noteCtrl.text != _baseText;

  TeamSummary get _summary => widget.controller.summary ?? widget.initialSummary;
  TeamLeaderVacation? get _vacation => _summary.leaderVacation;
  TeamMember? get _actingMember => _summary.actingLeaderMember;

  bool get _isDraftWriting =>
      _generatingDraft ||
      _draft?.isWriting == true ||
      (_summary.leaderHandoffDraft?.isInbound == true && _summary.leaderHandoffDraft?.isWriting == true);

  bool get _deputyQuotaExhausted {
    if (_quotaBlockedGenerate) return true;
    final deputy = _actingMember;
    if (deputy == null) return false;
    return deputy.isQuotaExhausted || deputy.quota?.exhausted == true;
  }

  @override
  void initState() {
    super.initState();
    _noteCtrl.addListener(_onNoteChanged);
    widget.controller.addListener(_onControllerChanged);
    unawaited(_loadDraft());
  }

  @override
  void dispose() {
    _clearedUndoTimer?.cancel();
    widget.controller.removeListener(_onControllerChanged);
    _noteCtrl
      ..removeListener(_onNoteChanged)
      ..dispose();
    _noteFocus.dispose();
    super.dispose();
  }

  void _clearDraftWithUndo() {
    final backup = _noteCtrl.text;
    if (backup.isEmpty) return;
    _clearedUndoTimer?.cancel();
    _noteCtrl.clear();
    setState(() {
      _clearedNoteBackup = backup;
      _draftError = null;
    });
    _clearedUndoTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _clearedNoteBackup = null);
    });
    showToast(context, '已清空回程交接说明', duration: const Duration(seconds: 4), action: (label: '撤销', run: _undoClearDraft));
  }

  void _undoClearDraft() {
    final backup = _clearedNoteBackup;
    if (backup == null || !mounted) return;
    _clearedUndoTimer?.cancel();
    _noteCtrl.value = TextEditingValue(
      text: backup,
      selection: TextSelection.collapsed(offset: backup.length),
    );
    setState(() {
      _clearedNoteBackup = null;
      _draftError = null;
    });
  }

  void _onNoteChanged() {
    final current = _noteCtrl.text;
    if (current == _lastSeenText) return;
    _lastSeenText = current;
    if (current.isNotEmpty && _clearedNoteBackup != null) {
      _clearedUndoTimer?.cancel();
      _clearedNoteBackup = null;
    }
    if (mounted) setState(() {});
  }

  void _syncNoteText(String text, {String? draftId, int? revision}) {
    _noteCtrl.removeListener(_onNoteChanged);
    _noteCtrl.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _baseText = text;
    _lastSeenText = text;
    if (draftId != null) _baseDraftId = draftId;
    if (revision != null) _baseDraftRevision = revision;
    _remoteDraftChanged = false;
    _noteCtrl.addListener(_onNoteChanged);
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final summaryDraft = _summary.leaderHandoffDraft;
    if (summaryDraft != null && summaryDraft.isInbound) {
      final key = '${summaryDraft.id}:${summaryDraft.state}:${summaryDraft.revision}:${summaryDraft.updatedAt}';
      if (key != _lastTrackedDraftKey) {
        _lastTrackedDraftKey = key;
        unawaited(_loadDraft(silent: true));
        return;
      }
    }
    setState(() {});
  }

  Future<void> _loadDraft({bool silent = false, bool forceSync = false}) async {
    final serial = ++_draftLoadSerial;
    if (!silent) {
      setState(() {
        _loadingDraft = true;
        _draftError = null;
      });
    }
    try {
      final loaded = await widget.controller.loadLeaderHandoffDraft(direction: 'inbound');
      if (!mounted || serial != _draftLoadSerial) return;
      setState(() {
        _draft = loaded;
        _loadingDraft = false;
        _draftError = loaded?.isFailed == true ? (loaded?.error ?? '撰写交接说明失败，可手动填写或留空') : null;
        if (loaded == null) {
          if (forceSync || !_noteDirty) {
            _baseDraftId = null;
            _baseDraftRevision = 0;
            _syncNoteText('');
          }
        } else if (forceSync || !_noteDirty) {
          _syncNoteText(loaded.text ?? '', draftId: loaded.id, revision: loaded.revision);
        } else if (loaded.id != _baseDraftId || loaded.revision != _baseDraftRevision) {
          _remoteDraftChanged = true;
        }
      });
    } catch (failure) {
      if (!mounted || serial != _draftLoadSerial) return;
      setState(() {
        _loadingDraft = false;
        _draftError = leaderLeaveFailureMessage(failure, isReturn: true, fallbackAction: '读取回程交接说明');
      });
    }
  }

  Future<void> _generateDraft() async {
    final vac = _vacation;
    if (vac == null || _isDraftWriting || _deputyQuotaExhausted || _submitting) return;
    final ctrl = widget.controlContext?.call();
    final fp = leaderLeaveGenerateIntentKey(direction: 'inbound', termId: vac.id);
    if (_generateReqId == null || _generateReqFp != fp) {
      _generateReqId = widget.controller.nextLeaderLeaveRequestId();
      _generateReqFp = fp;
      _generateOriginEpoch = _summary.leadershipEpoch;
      _generateOriginDraftRev = _baseDraftRevision;
    }
    final requestId = _generateReqId!;
    final expectedEpoch = _generateOriginEpoch ?? _summary.leadershipEpoch;
    final expectedDraftRev = _generateOriginDraftRev ?? _baseDraftRevision;
    setState(() {
      _generatingDraft = true;
      _draftError = null;
      _busyError = null;
      _submitError = null;
    });
    try {
      final draft = await widget.controller.generateLeaderHandoffDraft(
        requestId: requestId,
        direction: 'inbound',
        termId: vac.id,
        expectedEpoch: expectedEpoch,
        expectedDraftRevision: expectedDraftRev,
        page: ctrl?.page,
        ownerKey: ctrl?.ownerKey,
      );
      _clearGenerateReq();
      ++_draftLoadSerial;
      if (!mounted) return;
      setState(() {
        _draft = draft;
        _baseDraftId = draft.id;
        _baseDraftRevision = draft.revision;
        _baseText = _noteCtrl.text;
        _lastSeenText = _noteCtrl.text;
        _remoteDraftChanged = false;
        _generatingDraft = false;
      });
    } catch (failure) {
      if (isLeaderLeaveStaleRevisionError(failure)) {
        TeamLeaderHandoffDraft? latest;
        try {
          latest = await widget.controller.loadLeaderHandoffDraft(direction: 'inbound');
        } catch (_) {}
        if (isLeaderDraftGenerateApplied(latest, priorRevision: expectedDraftRev)) {
          _clearGenerateReq();
          ++_draftLoadSerial;
          if (!mounted) return;
          setState(() {
            _draft = latest;
            _baseDraftId = latest!.id;
            _baseDraftRevision = latest.revision;
            _baseText = _noteCtrl.text;
            _lastSeenText = _noteCtrl.text;
            _remoteDraftChanged = false;
            _generatingDraft = false;
          });
          return;
        }
        if (latest != null && mounted) {
          ++_draftLoadSerial;
          setState(() {
            _draft = latest;
            if (_noteDirty) {
              _remoteDraftChanged = true;
            } else {
              _syncNoteText(latest!.text ?? '', draftId: latest.id, revision: latest.revision);
            }
          });
        }
      }
      if (failure is! ApiError || !failure.transient) {
        _clearGenerateReq();
      }
      if (!mounted) return;
      final busy = parseLeaderBusyError(failure, isReturn: true);
      final code = apiErrorCode(failure);
      setState(() {
        _generatingDraft = false;
        if (busy != null) {
          _busyError = busy;
        } else {
          if (code == 'quota_exhausted') _quotaBlockedGenerate = true;
          _draftError = leaderLeaveFailureMessage(failure, isReturn: true, fallbackAction: '生成回程交接说明');
        }
      });
    }
  }

  Future<TeamLeaderHandoffDraft?> _saveDraftIfNeeded({required bool explicit}) async {
    final vac = _vacation;
    if (vac == null) return null;
    final sentText = _noteCtrl.text;
    final lengthErr = leaderHandoffNoteError(sentText);
    if (lengthErr != null) {
      setState(() => _draftError = lengthErr);
      return null;
    }
    final fp = leaderLeaveSaveDraftIntentKey(direction: 'inbound', termId: vac.id, text: sentText);
    if (_saveReqId == null || _saveReqFp != fp) {
      _saveReqId = widget.controller.nextLeaderLeaveRequestId();
      _saveReqFp = fp;
      _saveOriginEpoch = _summary.leadershipEpoch;
      _saveOriginDraftRev = _baseDraftRevision;
    }
    final requestId = _saveReqId!;
    final expectedEpoch = _saveOriginEpoch ?? _summary.leadershipEpoch;
    final expectedRev = _saveOriginDraftRev ?? _baseDraftRevision;
    final ctrl = widget.controlContext?.call();
    setState(() {
      _savingDraft = true;
      _draftError = null;
    });
    try {
      final saved = await widget.controller.saveLeaderHandoffDraft(
        requestId: requestId,
        direction: 'inbound',
        termId: vac.id,
        expectedEpoch: expectedEpoch,
        expectedDraftRevision: expectedRev,
        text: sentText,
        page: ctrl?.page,
        ownerKey: ctrl?.ownerKey,
      );
      _clearSaveReq();
      ++_draftLoadSerial;
      if (!mounted) return saved;
      setState(() {
        _draft = saved;
        _baseText = sentText;
        _baseDraftId = saved.id;
        _baseDraftRevision = saved.revision;
        _remoteDraftChanged = false;
        _savingDraft = false;
      });
      if (explicit) showToast(context, sentText.trim().isEmpty ? '已清空回程交接说明' : '已保存回程交接说明');
      return saved;
    } catch (failure) {
      if (isLeaderLeaveStaleRevisionError(failure)) {
        TeamLeaderHandoffDraft? latest;
        try {
          latest = await widget.controller.loadLeaderHandoffDraft(direction: 'inbound');
        } catch (_) {}
        if (isLeaderDraftSaveApplied(latest, expectedText: sentText, priorRevision: expectedRev)) {
          _clearSaveReq();
          ++_draftLoadSerial;
          if (!mounted) return latest;
          setState(() {
            _draft = latest;
            _baseText = sentText;
            _baseDraftId = latest!.id;
            _baseDraftRevision = latest.revision;
            _remoteDraftChanged = false;
            _savingDraft = false;
          });
          if (explicit) showToast(context, sentText.trim().isEmpty ? '已清空回程交接说明' : '已保存回程交接说明');
          return latest;
        }
        if (latest != null && mounted) {
          ++_draftLoadSerial;
          setState(() {
            _draft = latest;
            _remoteDraftChanged = true;
          });
        }
      }
      if (failure is! ApiError || !failure.transient) {
        _clearSaveReq();
      }
      if (!mounted) return null;
      setState(() {
        _savingDraft = false;
        _draftError = leaderLeaveFailureMessage(failure, isReturn: true, fallbackAction: '保存回程交接说明');
      });
      return null;
    }
  }

  Future<void> _submit() async {
    final vac = _vacation;
    if (vac == null || _submitting || _isDraftWriting || _savingDraft) return;
    final noteErr = leaderHandoffNoteError(_noteCtrl.text);
    if (noteErr != null) {
      setState(() => _draftError = noteErr);
      return;
    }
    setState(() {
      _submitting = true;
      _busyError = null;
      _submitError = null;
      _draftError = null;
    });

    for (var round = 0; round < 5 && _noteDirty; round++) {
      final currentText = _noteCtrl.text;
      if (currentText.isEmpty && _baseDraftId == null && _draft == null) break;
      final saved = await _saveDraftIfNeeded(explicit: false);
      if (!mounted) return;
      if (saved == null) {
        setState(() => _submitting = false);
        return;
      }
    }

    final noteText = _noteCtrl.text;
    final draftId = _baseDraftId ?? _draft?.id;
    final draftRev = _baseDraftRevision;
    final hasNote = noteText.trim().isNotEmpty && draftId != null && draftId.isNotEmpty;
    final fp = leaderLeaveReturnIntentKey(termId: vac.id, noteText: noteText);
    if (_submitReqId == null || _submitReqFp != fp) {
      _submitReqId = widget.controller.nextLeaderLeaveRequestId();
      _submitReqFp = fp;
      _submitOriginEpoch = _summary.leadershipEpoch;
      _submitOriginRevision = vac.revision;
      _submitOriginDraftId = hasNote ? draftId : null;
      _submitOriginDraftRev = hasNote ? draftRev : null;
    }
    final requestId = _submitReqId!;
    final expectedEpoch = _submitOriginEpoch ?? _summary.leadershipEpoch;
    final expectedRevision = _submitOriginRevision ?? vac.revision;
    final sentDraftId = _submitOriginDraftId;
    final sentDraftRev = _submitOriginDraftRev;
    final ctrl = widget.controlContext?.call();
    try {
      final result = await widget.controller.requestLeaderReturn(
        vac.id,
        requestId: requestId,
        expectedEpoch: expectedEpoch,
        expectedRevision: expectedRevision,
        draftId: sentDraftId,
        draftRevision: sentDraftRev,
        page: ctrl?.page,
        ownerKey: ctrl?.ownerKey,
      );
      _clearSubmitReq();
      if (!mounted) return;
      Navigator.of(context).pop(result);
    } catch (failure) {
      if (isLeaderLeaveStaleRevisionError(failure)) {
        try {
          await widget.controller.refresh(incremental: true);
        } catch (_) {}
        final reconciled = matchReturnedLeaderLeave(
          widget.controller.summary,
          termId: vac.id,
          priorEpoch: expectedEpoch,
          priorRevision: expectedRevision,
        );
        if (reconciled != null) {
          _clearSubmitReq();
          if (!mounted) return;
          Navigator.of(context).pop(reconciled);
          return;
        }
      }
      if (failure is! ApiError || !failure.transient) {
        _clearSubmitReq();
      }
      if (!mounted) return;
      final busy = parseLeaderBusyError(failure, isReturn: true);
      setState(() {
        _submitting = false;
        if (busy != null) {
          _busyError = busy;
        } else {
          _submitError = leaderLeaveFailureMessage(failure, isReturn: true, fallbackAction: '销假');
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final kb = MediaQuery.viewInsetsOf(context).bottom;
    final vac = _vacation;
    final writing = _isDraftWriting;
    final noteLen = _noteCtrl.text.runes.length;
    final noteError = leaderHandoffNoteError(_noteCtrl.text);
    final disabled = _submitting || vac == null;
    final deputySid = _summary.actingLeader?.sessionId ?? vac?.deputySessionId;

    final mobile = UiScale.mobileOf(context);
    return PopScope(
      canPop: !_submitting,
      child: AnimatedPadding(
        duration: TapMotion.fast,
        curve: Curves.easeOut,
        padding: EdgeInsets.only(bottom: kb),
        child: Column(
          mainAxisSize: mobile ? MainAxisSize.max : MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(16 * k, 12 * k, 16 * k, 12 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12 * k,
                  children: [
                    Text(
                      '销假将检查临时统筹是否空闲，唤醒原统筹并移交代理期间的变更；原统筹确认接收后恢复当值。',
                      style: TapText.sans(11.6, height: 17.0, color: c.fg2),
                    ),
                    _sectionBox(
                      c,
                      k,
                      heading: '回程交接说明（选填）',
                      trailing: TapButton(
                        label: '请临时统筹撰写交接说明',
                        small: true,
                        busy: _generatingDraft,
                        onPressed: (writing || _deputyQuotaExhausted || disabled)
                            ? null
                            : () => unawaited(_generateDraft()),
                      ),
                      children: [
                        if (writing) _statusPill(c, k, color: c.brand, text: '正在撰写交接说明', icon: TapIcon.sparkles),
                        if (_deputyQuotaExhausted)
                          Text('当前额度不足，可手动填写或留空', style: TapText.sans(11.2, height: 16.0, color: c.warning)),
                        if (_loadingDraft)
                          Text('正在读取回程交接说明…', style: TapText.sans(11.2, height: 16.0, color: c.mutedFg)),
                        if (_remoteDraftChanged)
                          Row(
                            spacing: 8 * k,
                            children: [
                              Expanded(
                                child: Text('交接内容已变化', style: TapText.sans(11.2, height: 16.0, color: c.warning)),
                              ),
                              TapTextButton(
                                label: '重新加载',
                                onPressed: disabled ? null : () => unawaited(_loadDraft(forceSync: true)),
                              ),
                            ],
                          ),
                        _handoffModeSwitch(
                          c,
                          k,
                          preview: _previewNote,
                          onChanged: (next) {
                            if (next == _previewNote) return;
                            if (next) {
                              _savedNoteSelection = _noteCtrl.selection;
                              _savedNoteText = _noteCtrl.text;
                              if (_noteFocus.hasFocus) _noteFocus.unfocus();
                            } else if (_savedNoteSelection != null &&
                                _savedNoteText == _noteCtrl.text &&
                                _savedNoteSelection!.isValid &&
                                _savedNoteSelection!.end <= _noteCtrl.text.length) {
                              _noteCtrl.selection = _savedNoteSelection!;
                            }
                            setState(() => _previewNote = next);
                          },
                        ),
                        Offstage(
                          offstage: _previewNote,
                          child: ExcludeFocus(
                            excluding: _previewNote,
                            child: IgnorePointer(
                              ignoring: writing || disabled,
                              child: Opacity(
                                opacity: (writing || disabled) ? 0.6 : 1.0,
                                child: Semantics(
                                  container: true,
                                  child: AddonField(
                                    controller: _noteCtrl,
                                    focusNode: _noteFocus,
                                    label: '回程交接说明',
                                    placeholder: '可补充代理期间的变化与待办事项（最多 4000 字）',
                                    addons: _noteAddons,
                                    minHeight: 132 * k,
                                    maxLength: 100000,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (_previewNote) _handoffNotePreviewBox(c, k, _noteCtrl.text),
                        Row(
                          spacing: 8 * k,
                          children: [
                            Text(
                              '$noteLen / $leaderHandoffNoteMaxChars',
                              style: TapText.mono(
                                10.5,
                                height: 15.0,
                                color: noteError != null ? c.destructive : c.mutedFg,
                              ),
                            ),
                            const Spacer(),
                            if (_clearedNoteBackup != null && _noteCtrl.text.isEmpty && !writing && !disabled)
                              TapTextButton(label: '撤销清空', onPressed: _undoClearDraft),
                            if (_noteCtrl.text.isNotEmpty && !writing && !disabled)
                              TapTextButton(label: '清空', onPressed: _clearDraftWithUndo),
                            if (_noteDirty && !writing && !disabled && noteError == null)
                              TapButton(
                                label: _savingDraft ? '正在保存…' : '保存草稿',
                                small: true,
                                busy: _savingDraft,
                                onPressed: _savingDraft ? null : () => unawaited(_saveDraftIfNeeded(explicit: true)),
                              ),
                          ],
                        ),
                        if (noteError != null)
                          Text(noteError, style: TapText.sans(11.2, height: 16.0, color: c.destructive)),
                        if (_draftError != null)
                          Text(_draftError!, style: TapText.sans(11.2, height: 16.0, color: c.destructive)),
                      ],
                    ),
                    if (_busyError != null)
                      LeaderBusyBlockersCard(
                        error: _busyError!,
                        sessionLabel: '进入临时统筹会话',
                        fallbackSessionId: deputySid,
                        onOpenSession: widget.onOpenSession,
                      ),
                    if (_submitError != null)
                      Text(_submitError!, style: TapText.sans(11.6, height: 16.5, color: c.destructive)),
                  ],
                ),
              ),
            ),
            Container(
              padding: EdgeInsets.fromLTRB(
                16 * k,
                10 * k,
                16 * k,
                12 * k + (mobile && kb == 0 ? MediaQuery.viewPaddingOf(context).bottom : 0),
              ),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                spacing: 8 * k,
                children: [
                  TapButton(label: '取消', onPressed: _submitting ? null : () => Navigator.of(context).pop()),
                  TapButton(
                    label: _submitting ? '正在销假…' : '确认销假',
                    primary: true,
                    busy: _submitting,
                    onPressed: (disabled || writing || _savingDraft || noteError != null)
                        ? null
                        : () => unawaited(_submit()),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── 統籌交接詳情對話框（GET L/{termId}）──

class _LeaderHandoffDetailBody extends StatefulWidget {
  const _LeaderHandoffDetailBody({required this.controller, required this.termId, required this.onOpenSession});

  final TeamController controller;
  final String termId;
  final ValueChanged<String> onOpenSession;

  @override
  State<_LeaderHandoffDetailBody> createState() => _LeaderHandoffDetailBodyState();
}

class _LeaderHandoffDetailBodyState extends State<_LeaderHandoffDetailBody> {
  var _loadingMore = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _load({String? cursor}) async {
    if (cursor != null) {
      setState(() => _loadingMore = true);
    }
    try {
      await widget.controller.loadLeaderLeaveTerm(widget.termId, cursor: cursor);
    } catch (_) {
      // 錯誤由 controller.leaderTermError 呈現。
    } finally {
      if (mounted && cursor != null) setState(() => _loadingMore = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final detail = widget.controller.leaderTermDetail?.termId == widget.termId
        ? widget.controller.leaderTermDetail
        : null;
    final loading = widget.controller.loadingLeaderTerm && detail == null;
    final error = widget.controller.leaderTermError;

    if (loading) {
      return Padding(
        padding: EdgeInsets.all(24 * k),
        child: Center(
          child: Text('正在读取交接详情…', style: TapText.sans(12.2, color: c.mutedFg)),
        ),
      );
    }
    if (detail == null && error != null) {
      return Padding(
        padding: EdgeInsets.all(20 * k),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 10 * k,
          children: [
            Text(error, style: TapText.sans(12.2, color: c.destructive)),
            TapButton(label: '刷新', small: true, onPressed: () => unawaited(_load())),
          ],
        ),
      );
    }
    if (detail == null) {
      final activeTermId = widget.controller.summary?.leaderVacation?.id;
      final ended = activeTermId == null || activeTermId != widget.termId;
      return Padding(
        padding: EdgeInsets.all(20 * k),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 10 * k,
          children: [
            Text(ended ? '该任期已结束' : '暂未读取到交接详情', style: TapText.sans(12.2, color: c.mutedFg)),
            TapButton(label: '刷新', small: true, onPressed: () => unawaited(_load())),
          ],
        ),
      );
    }

    final phaseLabel = leaderTermPhaseLabel(detail.phase);
    final handoff = detail.handoff;
    final compact = handoff?.compactSummary;
    final last = detail.lastResult;
    final lastMessage = last == null ? '' : leaderLastResultMessage(last);

    final safeBottom = MediaQuery.viewPaddingOf(context).bottom;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(16 * k, 12 * k, 16 * k, 16 * k + safeBottom),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12 * k,
        children: [
          if (error != null)
            Container(
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
              decoration: BoxDecoration(
                color: c.destructive.withValues(alpha: 0.08),
                border: Border.all(color: c.destructive.withValues(alpha: 0.32), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  Expanded(
                    child: Text(error, style: TapText.sans(11.6, height: 16.5, color: c.destructive)),
                  ),
                  TapButton(
                    label: '刷新',
                    small: true,
                    busy: widget.controller.loadingLeaderTerm,
                    onPressed: widget.controller.loadingLeaderTerm ? null : () => unawaited(_load()),
                  ),
                ],
              ),
            ),
          _sectionBox(
            c,
            k,
            heading: '任期状态',
            trailing: TapButton(
              label: '刷新',
              small: true,
              busy: widget.controller.loadingLeaderTerm,
              onPressed: widget.controller.loadingLeaderTerm ? null : () => unawaited(_load()),
            ),
            children: [
              Text(
                phaseLabel,
                style: TapText.sans(12.2, height: 17.5, weight: FontWeight.w600, color: c.fg),
              ),
              Text(
                detail.until == null
                    ? '回归方式：手动销假'
                    : '预计回归：${formatVacationReturnTime(detail.until!, nowLocal: debugVacationNowLocal(), utcOffset: debugVacationUtcOffset)}',
                style: TapText.sans(11.4, height: 16.5, color: c.mutedFg),
              ),
              if (detail.endedAt != null)
                Text(
                  '结束时间：${formatVacationReturnTime(detail.endedAt!, nowLocal: debugVacationNowLocal(), utcOffset: debugVacationUtcOffset)}',
                  style: TapText.sans(11.4, height: 16.5, color: c.mutedFg),
                ),
              Wrap(
                spacing: 8 * k,
                runSpacing: 6 * k,
                children: [
                  if (detail.primarySessionId != null && detail.primarySessionId!.isNotEmpty)
                    TapButton(
                      label: '进入原统筹会话',
                      small: true,
                      onPressed: () => widget.onOpenSession(detail.primarySessionId!),
                    ),
                  if (detail.deputySessionId != null && detail.deputySessionId!.isNotEmpty)
                    TapButton(
                      label: '进入临时统筹会话',
                      small: true,
                      onPressed: () => widget.onOpenSession(detail.deputySessionId!),
                    ),
                ],
              ),
            ],
          ),
          if (last != null && lastMessage.isNotEmpty)
            LeaderBusyBlockersCard(
              error: TeamLeaderBusyError(message: lastMessage, blockers: last.blockers),
              sessionLabel: detail.phase == 'active' ? '进入临时统筹会话' : '进入原统筹会话',
              fallbackSessionId: detail.phase == 'active' ? detail.deputySessionId : detail.primarySessionId,
              onOpenSession: widget.onOpenSession,
            ),
          if (handoff != null) ...[
            _sectionBox(
              c,
              k,
              heading: handoff.direction == 'inbound' ? '回程交接说明' : '交接说明',
              children: [
                if (handoff.note == null || handoff.note!.trim().isEmpty)
                  Text('未填写补充交接说明。', style: TapText.sans(11.8, height: 17.5, color: c.mutedFg))
                else
                  Container(
                    key: const ValueKey('handoff-detail-note-markdown'),
                    padding: EdgeInsets.all(8 * k),
                    decoration: BoxDecoration(
                      color: c.bg,
                      border: Border.all(color: c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    ),
                    // 阻斷外層對話框捲動選取容器，內層自帶 SelectionArea 確保桌面 UiScale 縮放下選取精準。
                    child: SelectionContainer.disabled(
                      child: SelectionArea(
                        child: MarkdownView(
                          handoff.note!.trim(),
                          fontSize: 12.0,
                          lineHeight: 1.55,
                          compact: true,
                          live: false,
                          color: c.fg,
                          codeBlockTools: true,
                          shrinkWrap: true,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            if (compact != null)
              _sectionBox(
                c,
                k,
                heading: '最近压缩摘要',
                children: [
                  Text(
                    formatCompactSummaryMeta(
                      compact,
                      nowLocal: debugVacationNowLocal(),
                      utcOffset: debugVacationUtcOffset,
                    ),
                    style: TapText.sans(11.4, height: 16.5, weight: FontWeight.w500, color: c.fg2),
                  ),
                  Text('背景资料，以当前任务清单为准', style: TapText.sans(10.8, height: 15.5, color: c.mutedFg)),
                  if (compact.isAvailable && compact.text != null && compact.text!.trim().isNotEmpty)
                    Container(
                      key: const ValueKey('handoff-detail-compact-markdown'),
                      padding: EdgeInsets.all(8 * k),
                      decoration: BoxDecoration(
                        color: c.bg,
                        border: Border.all(color: c.border, width: k),
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: SelectionContainer.disabled(
                        child: SelectionArea(
                          child: MarkdownView(
                            compact.text!.trim(),
                            fontSize: 11.4,
                            lineHeight: 1.55,
                            compact: true,
                            live: false,
                            color: c.fg,
                            codeBlockTools: true,
                            shrinkWrap: true,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            _sectionBox(
              c,
              k,
              heading: (handoff.totalItems != null && handoff.totalItems! > handoff.items.length)
                  ? '系统自动清单（已加载 ${handoff.items.length} / 共 ${handoff.totalItems} 项）'
                  : '系统自动清单（${handoff.resolvedTotalItems} 项）',
              children: [
                if (handoff.items.isEmpty)
                  Text('当前没有待交接的任务或通知项。', style: TapText.sans(11.4, height: 16.5, color: c.mutedFg))
                else
                  for (final item in handoff.items)
                    Container(
                      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
                      decoration: BoxDecoration(
                        color: c.bg,
                        border: Border.all(color: c.border, width: k),
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 6 * k,
                        children: [
                          if (item.category.isNotEmpty)
                            Container(
                              padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 1 * k),
                              decoration: BoxDecoration(
                                color: c.surface,
                                border: Border.all(color: c.border, width: k),
                                borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                              ),
                              child: Text(item.category, style: TapText.sans(10.2, height: 14.5, color: c.mutedFg)),
                            ),
                          if (item.displayId != null && item.displayId!.isNotEmpty)
                            Text(
                              item.displayId!,
                              style: TapText.mono(10.8, height: 15.0, weight: FontWeight.w600, color: c.brand),
                            ),
                          Expanded(
                            child: Text(item.displayText, style: TapText.sans(11.4, height: 16.0, color: c.fg)),
                          ),
                          if (item.status != null && item.status!.isNotEmpty)
                            Text(item.status!, style: TapText.sans(10.8, height: 15.0, color: c.mutedFg)),
                        ],
                      ),
                    ),
                if (handoff.nextCursor != null && handoff.nextCursor!.isNotEmpty)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TapButton(
                      label: _loadingMore ? '正在加载…' : '加载更多',
                      small: true,
                      busy: _loadingMore,
                      onPressed: _loadingMore ? null : () => unawaited(_load(cursor: handoff.nextCursor)),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

Widget _sectionBox(TapColors c, double k, {required String heading, Widget? trailing, required List<Widget> children}) {
  final headingText = Text(
    heading,
    style: TapText.sans(11.6, height: 16.5, weight: FontWeight.w600, color: c.fg),
  );
  return Container(
    padding: EdgeInsets.all(10 * k),
    decoration: BoxDecoration(
      color: c.surface,
      border: Border.all(color: c.border, width: k),
      borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 7 * k,
      children: [
        if (trailing == null)
          headingText
        else
          LayoutBuilder(
            builder: (context, box) {
              if (box.maxWidth < 360 * k) {
                return Wrap(
                  spacing: 8 * k,
                  runSpacing: 6 * k,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [headingText, trailing],
                );
              }
              return Row(
                spacing: 8 * k,
                children: [
                  Expanded(child: headingText),
                  trailing,
                ],
              );
            },
          ),
        ...children,
      ],
    ),
  );
}

Widget _statusPill(TapColors c, double k, {required Color color, required String text, required TapIcon icon}) {
  return Container(
    padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.12),
      border: Border.all(color: color.withValues(alpha: 0.35), width: k),
      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
    ),
    child: Row(
      spacing: 6 * k,
      children: [
        TapIconView(icon, size: 13, color: color),
        Expanded(
          child: Text(
            text,
            style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w500, color: color),
          ),
        ),
      ],
    ),
  );
}

/// 交接說明區塊的「编辑 / 预览」切換列。
Widget _handoffModeSwitch(TapColors c, double k, {required bool preview, required ValueChanged<bool> onChanged}) {
  return Row(
    spacing: 6 * k,
    children: [
      KeyedSubtree(
        key: const ValueKey('handoff-mode-edit'),
        child: TeamChoice(label: '编辑', selected: !preview, onTap: () => onChanged(false)),
      ),
      KeyedSubtree(
        key: const ValueKey('handoff-mode-preview'),
        child: TeamChoice(label: '预览', selected: preview, onTap: () => onChanged(true)),
      ),
    ],
  );
}

/// 交接說明「预览」分頁的限高捲動 Markdown 預覽框（外包 SelectionContainer.disabled、內層 SelectionArea）。
Widget _handoffNotePreviewBox(TapColors c, double k, String text) {
  final trimmed = text.trim();
  return Container(
    key: const ValueKey('handoff-note-preview'),
    constraints: BoxConstraints(minHeight: 120 * k, maxHeight: 240 * k),
    width: double.infinity,
    padding: EdgeInsets.all(10 * k),
    decoration: BoxDecoration(
      color: c.bg,
      border: Border.all(color: c.border, width: k),
      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
    ),
    child: trimmed.isEmpty
        ? Align(
            alignment: Alignment.topLeft,
            child: Text('暂无内容可预览', style: TapText.sans(11.8, height: 17.0, color: c.mutedFg)),
          )
        : SelectionContainer.disabled(
            child: SingleChildScrollView(
              child: SelectionArea(
                child: MarkdownView(
                  trimmed,
                  fontSize: 12.0,
                  lineHeight: 1.55,
                  compact: true,
                  live: false,
                  color: c.fg,
                  codeBlockTools: true,
                ),
              ),
            ),
          ),
  );
}
