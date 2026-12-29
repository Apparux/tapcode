// 團隊檢查器「成员」分頁內的成員詳情與設定頁：點擊成員列在原處維護設定，需要切入會話時透過明確按鈕進入。
// 次層導覽配置（上方附返回列、下方單一可捲動詳情頁，手機留在同一頁不另彈出）：
// 由上到下（角色說明與基本資訊在前，評價在最下方）：
// - 狀態與操作：狀態、上下文與額度（TeamMemberStatusInline，不新增查詢），「进入会话」（待啟動為「启动并进入」）、
//   「查看过程」（已啟動成員）、「唤醒」（需要喚醒時）；
// - 成員資訊：名稱（可修改，保存走 PATCH /teams/{id}/members/{session_id} 的 displayName）、工具、目前任務、模型、
//   思考強度、審批模式與工作區（模型與權限唯讀，切換在會話中做）；
// - 角色說明：就地顯示全文並直接編輯，接上該成員 CLI 的插件（繁體轉換），保存走同一個接口的 rolePrompt；
// - 休假（統籌席位另有統籌休假）；
// - 工作評價：只顯示最新一則，其餘收成「历史评价（N）」，展開後分頁（team_member_reviews.dart）；
// - 移出成員：收在底部，不放在成員清單列上。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../cli/agy_auto_mode.dart' show cachedAgyMemberAutoStatus, ensureAgyMemberAutoStatus, invalidateAgyAutoCache;
import '../../logic/limits.dart' show Pace;
import '../../logic/settings_nav.dart' show agentLabel;
import '../../logic/team.dart';
import '../../logic/team_member_detail.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/float_portal.dart' show RouteBackScope;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import '../session/addon_field.dart';
import '../settings/parts.dart' show ArmedDangerButton;
import 'team_lead.dart' show TeamLeadScope;
import 'team_member_progress.dart';
import 'team_member_reviews.dart';
import 'team_member_status.dart';
import 'team_member_avatar.dart';
import 'team_role_prompt.dart' show teamRolePromptNote;
import 'team_tap.dart';
import 'team_vacation_pickers.dart';
import 'member_cli_scope.dart' show memberStateText;

/// 測試用：固定休假日期與時間換算使用的時區偏移（正式執行為 null，照本機時區）。
Duration? debugVacationUtcOffset;

/// 測試用：固定休假校驗與預設帶入使用的現在時間毫秒（正式執行為 null，照系統時間）。
int? debugVacationNowMs;

/// 目前休假顯示所對照的當地時間（測試固定了 [debugVacationNowMs] 或 [debugVacationUtcOffset] 時照它）。
DateTime? debugVacationNowLocal() =>
    debugVacationNowMs == null ? null : vacationUtcToLocal(debugVacationNowMs!, utcOffset: debugVacationUtcOffset);

/// 一般成員休假說明（詳情頁與側欄右鍵選單共用同一句）。
const teamMemberVacationIntro = '开启休假后，统筹不会向该成员派发新任务。';

/// 右側欄「成员」分頁點進某位成員後的詳情與設定視圖。
class TeamMemberDetail extends StatefulWidget {
  const TeamMemberDetail({
    super.key,
    required this.member,
    required this.quota,
    required this.waking,
    required this.onBack,
    required this.onOpenSession,
    required this.onWakeMember,
    required this.onRemoveMember,
    required this.onSaveRolePrompt,
    this.onLoadRolePrompt,
    this.onOpenProcess,
    this.fieldAddons,
    this.reviewFieldAddons,
    this.canReview = false,
    this.canLeaderReview = false,
    this.canReviewInterview = false,
    this.pendingReview = false,
    this.requestingReview = false,
    this.requestingLeaderReview = false,
    this.requestingInterview = false,
    this.teamArchived = false,
    this.onRequestReview,
    this.onRequestLeaderReview,
    this.onStartInterview,
    this.onLoadReviews,
    this.onLoadReviewHistory,
    this.onMemberSessionChanged,
    this.canVacation = false,
    this.canWatchdog = false,
    this.currentTask,
    this.taskDeliveredAt,
    this.today,
    this.savingVacation = false,
    this.onSetVacation,
    this.onEndVacation,
    this.teamSummary,
    this.leaderTermDetail,
    this.lastLeaderTermId,
    this.canLeaderLeave = false,
    this.onOpenLeaderLeave,
    this.onOpenLeaderReturn,
    this.onOpenLeaderHandoffDetail,
    this.onUpdateLeaderLeaveUntil,
    this.onRename,
  });

  final TeamMember member;
  final List<Pace> quota;
  final bool waking;
  final VoidCallback onBack;
  final ValueChanged<String> onOpenSession;
  final void Function(TeamMember member, {bool openAfter}) onWakeMember;

  /// 移出成員；失敗時丟出例外，由本頁就地顯示原因。
  final FutureOr<void> Function(TeamMember member) onRemoveMember;

  /// 送出角色說明（空字串為清除）；失敗時丟出例外，由本頁顯示原因。
  final Future<void> Function(String text) onSaveRolePrompt;

  /// 讀角色說明全文（摘要省略全文時）。
  final Future<String> Function()? onLoadRolePrompt;

  /// 修改成員名稱（去頭尾空白後送出）；失敗時丟出例外，由名稱欄顯示原因。沒給時名稱唯讀。
  final Future<void> Function(String name)? onRename;
  final ValueChanged<TeamMember>? onOpenProcess;
  final FieldAddons? fieldAddons;

  /// 反思訪談補充追問的輸入插件（僅手動「转为繁体」，不隨成員會話自動轉換）。
  final FieldAddons? reviewFieldAddons;

  /// 後端支援成員評價（`/api/v1/info` 的 `capabilities.teamReviews`）；舊後端不顯示。
  final bool canReview;

  /// 後端支援成員單獨評價原統籌與臨時統籌（`/api/v1/info` 的 `capabilities.teamLeaderReviews`）。
  final bool canLeaderReview;

  /// 後端支援評價後的私人反思訪談（`/api/v1/info` 的 `capabilities.teamReviewInterviews`）。
  final bool canReviewInterview;

  /// 目前仍在等待評價回覆（一般成員等統籌評價；統籌席位等成員評價）。
  final bool pendingReview;

  /// 正在送出針對這位成員的評價請求。
  final bool requestingReview;

  /// 正在送出由這位成員發起的「评价统筹」請求。
  final bool requestingLeaderReview;

  /// 正在送出針對這位角色的反思訪談請求。
  final bool requestingInterview;

  /// 團隊已歸檔時不提供請求評價與休假操作按鈕。
  final bool teamArchived;
  final Future<void> Function()? onRequestReview;
  final Future<TeamLeaderReviewRequestResult?> Function(TeamReviewableLeader target)? onRequestLeaderReview;
  final Future<TeamReviewInterview?> Function(List<String> reviewIds, String? question)? onStartInterview;
  final Future<List<TeamMemberReview>> Function(String sessionId)? onLoadReviews;
  final Future<TeamMemberReviewHistory> Function(String sessionId)? onLoadReviewHistory;

  /// 當待啟動／休眠角色因評價或反思訪談被喚醒換號時，通知宿主跟隨更新當前選中的會話 ID。
  final ValueChanged<String>? onMemberSessionChanged;

  /// 後端支援成員休假（`/api/v1/info` 的 `capabilities.teamVacation`）；舊後端與統籌本人不顯示。
  final bool canVacation;
  final bool canWatchdog;
  final TeamTask? currentTask;
  final int? taskDeliveredAt;
  final DateTime? today;
  final bool savingVacation;
  final Future<void> Function(int? until)? onSetVacation;
  final Future<void> Function()? onEndVacation;

  /// 所屬團隊摘要與任期詳情（供原統籌／臨時統籌詳情呈現休假與交接狀態）。
  final TeamSummary? teamSummary;
  final TeamLeaderTermDetail? leaderTermDetail;

  /// 最近一次統籌休假任期 ID（來自摘要或控制器保底，供休假結束後查看最近交接詳情）。
  final String? lastLeaderTermId;

  /// 後端宣告 `capabilities.teamLeaderLeave == true` 時才顯示統籌休假／銷假入口。
  final bool canLeaderLeave;
  final VoidCallback? onOpenLeaderLeave;
  final VoidCallback? onOpenLeaderReturn;
  final ValueChanged<String>? onOpenLeaderHandoffDetail;
  final Future<void> Function(
    TeamLeaderVacation vacation, {
    required int? until,
    int? expectedRevision,
    String? requestId,
  })?
  onUpdateLeaderLeaveUntil;

  @override
  State<TeamMemberDetail> createState() => _TeamMemberDetailState();
}

class _TeamMemberDetailState extends State<TeamMemberDetail> {
  /// 角色的歷次評價與反思訪談（打開設定時讀一次，不輪詢；評價數、最新評價或待回覆訪談更新時重讀）。
  List<TeamMemberReview>? _reviews;
  List<TeamReviewInterview>? _interviews;
  var _loadingReviews = false;
  String? _reviewsError;
  var _reviewLoadSerial = 0;

  /// 一般成員單獨「评价统筹」的當前選中統籌席位複合鍵（`role:sessionId:termId`）與送出狀態。
  String? _selectedLeaderKey;
  var _submittingLeaderReview = false;
  String? _leaderReviewError;

  /// 休假設定表單狀態（展開後可選「手动销假」或以日期與時間選擇器指定本機回歸時間）。
  var _editingVacation = false;
  var _vacationBusy = false;
  String? _vacationError;
  VacationDateValue? _vacationDate;
  VacationTimeValue _vacationTime = (hour: 9, minute: 0);

  /// 移出成員就地確認與忙碌狀態（待成功後才退回成員清單）。
  var _confirmingRemove = false;
  var _removing = false;
  String? _removeError;
  final _removeConfirmKey = GlobalKey();
  final _vacationActionsKey = GlobalKey();

  /// 未保存變更追蹤與切出攔截狀態。
  var _nameDirty = false;
  var _promptDirty = false;
  var _unsavedGuard = false;
  var _allowDiscardPop = false;

  bool get _hasUnsavedChanges => _nameDirty || _promptDirty || _editingVacation;
  int? _editingLeaderRevision;
  String? _editingLeaderTermId;
  String? _leaderPatchRequestId;
  String? _leaderPatchFingerprint;
  int? _leaderPatchOriginRevision;
  static final _patchRng = math.Random();
  int _patchSeq = 0;

  String _nextPatchRequestId() {
    final nonce = _patchRng.nextInt(0x7fffffff).toRadixString(16).padLeft(8, '0');
    return 'll_patch_${clock.now().microsecondsSinceEpoch}_${++_patchSeq}_$nonce';
  }

  bool get _vacationTimed => _vacationDate != null;

  int _nowMs() => debugVacationNowMs ?? DateTime.now().millisecondsSinceEpoch;

  DateTime _nowLocal() => vacationUtcToLocal(_nowMs(), utcOffset: debugVacationUtcOffset);

  ({VacationDateValue date, VacationTimeValue time}) _partsFromUtc(int utcMs) {
    final dt = vacationUtcToLocal(utcMs, utcOffset: debugVacationUtcOffset);
    return (date: (year: dt.year, month: dt.month, day: dt.day), time: (hour: dt.hour, minute: dt.minute));
  }

  void _openVacationEditor() {
    final now = _nowMs();
    final leaderVac = widget.member.isLeadershipSeat ? widget.teamSummary?.leaderVacation : null;
    final existing = widget.member.vacation;
    final quotaReset = defaultVacationUntil(widget.member, nowMs: now);
    int? initialUntil;
    var timed = false;
    if (leaderVac != null) {
      initialUntil = leaderVac.until;
      timed = initialUntil != null;
    } else if (existing != null) {
      initialUntil = existing.until;
      timed = initialUntil != null;
    } else if (quotaReset != null) {
      initialUntil = quotaReset;
      timed = true;
    }
    final seed = _partsFromUtc(initialUntil ?? (now + 3600 * 1000));
    setState(() {
      _editingVacation = true;
      _vacationDate = timed ? seed.date : null;
      _vacationTime = seed.time;
      _vacationError = null;
      _editingLeaderTermId = leaderVac?.id;
      _editingLeaderRevision = leaderVac?.revision;
      _leaderPatchRequestId = null;
      _leaderPatchFingerprint = null;
      _leaderPatchOriginRevision = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final box = _vacationActionsKey.currentContext;
      if (box == null || !box.mounted) return;
      unawaited(
        Scrollable.ensureVisible(
          box,
          duration: const Duration(milliseconds: 160),
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        ),
      );
    });
  }

  Future<void> _submitLeaderLeaveUntil() async {
    final vac = widget.teamSummary?.leaderVacation;
    final updater = widget.onUpdateLeaderLeaveUntil;
    if (vac == null || updater == null || _vacationBusy) return;
    int? until;
    if (_vacationDate case final date?) {
      final parsed = vacationLocalPartsToUtcMs(
        year: date.year,
        month: date.month,
        day: date.day,
        hour: _vacationTime.hour,
        minute: _vacationTime.minute,
        utcOffset: debugVacationUtcOffset,
      );
      if (parsed == null) {
        setState(() => _vacationError = '所选日期或时间无效，请重新选择');
        return;
      }
      if (parsed <= _nowMs()) {
        setState(() => _vacationError = '回归时间必须晚于当前时间');
        return;
      }
      until = parsed;
    }
    final currentRev = (_editingLeaderTermId == vac.id && _editingLeaderRevision != null)
        ? _editingLeaderRevision!
        : vac.revision;
    final fp = leaderLeavePatchUntilIntentKey(termId: vac.id, until: until);
    if (_leaderPatchRequestId == null || _leaderPatchFingerprint != fp) {
      _leaderPatchRequestId = _nextPatchRequestId();
      _leaderPatchFingerprint = fp;
      _leaderPatchOriginRevision = currentRev;
    }
    final requestId = _leaderPatchRequestId!;
    final expectedRev = _leaderPatchOriginRevision ?? currentRev;
    setState(() {
      _vacationBusy = true;
      _vacationError = null;
    });
    try {
      await updater(vac, until: until, expectedRevision: expectedRev, requestId: requestId);
      _leaderPatchRequestId = null;
      _leaderPatchFingerprint = null;
      _leaderPatchOriginRevision = null;
      if (mounted) {
        setState(() {
          _editingVacation = false;
          _vacationError = null;
        });
      }
    } catch (failure) {
      if (isLeaderLeaveStaleRevisionError(failure)) {
        _editingLeaderRevision = widget.teamSummary?.leaderVacation?.revision;
      }
      if (failure is! ApiError || !failure.transient) {
        _leaderPatchRequestId = null;
        _leaderPatchFingerprint = null;
        _leaderPatchOriginRevision = null;
      }
      if (mounted) {
        setState(() => _vacationError = '保存失败：${leaderLeaveFailureMessage(failure, fallbackAction: '更新回归时间')}');
      }
    } finally {
      if (mounted) setState(() => _vacationBusy = false);
    }
  }

  Future<void> _cancelVacation() async {
    final end = widget.onEndVacation;
    if (end == null || _vacationBusy || widget.savingVacation) return;
    setState(() {
      _vacationBusy = true;
      _vacationError = null;
    });
    try {
      await end();
      if (mounted) {
        setState(() {
          _editingVacation = false;
          _vacationError = null;
        });
      }
    } catch (failure) {
      if (mounted) {
        setState(() => _vacationError = '销假失败：${teamFailure(failure, '销假')}');
      }
    } finally {
      if (mounted) setState(() => _vacationBusy = false);
    }
  }

  bool get _showsReviewsSection => widget.member.isAnyLeadershipSeat ? widget.canLeaderReview : widget.canReview;

  List<TeamReviewableLeader> get _reviewableLeaders => widget.teamSummary?.reviewableLeaders ?? const [];

  TeamReviewableLeader? _resolveSelectedLeader() {
    final leaders = _reviewableLeaders;
    if (leaders.isEmpty) return null;
    final picked = _selectedLeaderKey;
    if (picked != null) {
      for (final seat in leaders) {
        if (reviewableLeaderSeatKey(seat) == picked) return seat;
      }
    }
    return defaultReviewableLeader(leaders, widget.teamSummary);
  }

  Future<void> _submitLeaderReview(TeamReviewableLeader target) async {
    final submit = widget.onRequestLeaderReview;
    if (submit == null || _submittingLeaderReview || widget.requestingLeaderReview) return;
    setState(() {
      _submittingLeaderReview = true;
      _leaderReviewError = null;
    });
    try {
      final result = await submit(target);
      if (!mounted) return;
      if (result != null) {
        final nextTargetKey = leaderReviewTargetKey(
          role: result.targetRole,
          sessionId: result.targetSessionId,
          termId: result.termId,
        );
        if (_selectedLeaderKey != nextTargetKey) {
          setState(() => _selectedLeaderKey = nextTargetKey);
        }
        if (result.reviewerSessionId.isNotEmpty && result.reviewerSessionId != widget.member.sessionId) {
          widget.onMemberSessionChanged?.call(result.reviewerSessionId);
        }
      }
    } catch (failure) {
      if (mounted) {
        setState(() => _leaderReviewError = teamFailure(failure, '发起评价'));
      }
    } finally {
      if (mounted) setState(() => _submittingLeaderReview = false);
    }
  }

  Future<TeamReviewInterview?> _handleStartInterview(List<String> reviewIds, String? question) async {
    final submit = widget.onStartInterview;
    if (submit == null) return null;
    final created = await submit(reviewIds, question);
    if (!mounted || created == null) return created;
    final nextSid = created.targetSessionId.isNotEmpty ? created.targetSessionId : widget.member.sessionId;
    setState(() {
      final existing = _interviews ?? const <TeamReviewInterview>[];
      _interviews = [
        created,
        for (final item in existing)
          if (item.id != created.id) item,
      ];
    });
    if (nextSid != widget.member.sessionId) {
      widget.onMemberSessionChanged?.call(nextSid);
    }
    unawaited(_loadReviews(sessionIdOverride: nextSid, silent: true));
    return created;
  }

  @override
  void initState() {
    super.initState();
    final initial = defaultReviewableLeader(_reviewableLeaders, widget.teamSummary);
    _selectedLeaderKey = initial == null ? null : reviewableLeaderSeatKey(initial);
    _scheduleLoadReviews();
  }

  @override
  void didUpdateWidget(covariant TeamMemberDetail old) {
    super.didUpdateWidget(old);
    final oldSeatKey = teamMemberSeatKey(old.member, summary: old.teamSummary);
    final nextSeatKey = teamMemberSeatKey(widget.member, summary: widget.teamSummary);
    final switched = oldSeatKey != nextSeatKey;
    if (!switched &&
        widget.member.agent == 'agy' &&
        old.member.sessionId == widget.member.sessionId &&
        old.member.cliStatus?.permissionMode != widget.member.cliStatus?.permissionMode) {
      final scopeSpace = context.getInheritedWidgetOfExactType<TeamMemberQuotaScope>()?.space;
      if (scopeSpace != null) invalidateAgyAutoCache(scopeSpace, widget.member.sessionId);
    }
    if (switched) {
      _reviews = null;
      _interviews = null;
      _reviewsError = null;
      _editingVacation = false;
      _vacationError = null;
      _leaderReviewError = null;
      _confirmingRemove = false;
      _removing = false;
      _removeError = null;
      _nameDirty = false;
      _promptDirty = false;
      _unsavedGuard = false;
      _allowDiscardPop = false;
      final initial = defaultReviewableLeader(_reviewableLeaders, widget.teamSummary);
      _selectedLeaderKey = initial == null ? null : reviewableLeaderSeatKey(initial);
      _scheduleLoadReviews();
    } else {
      final hasPendingInterview = _interviews?.any((item) => item.isPending) ?? false;
      final revisionAdvanced =
          widget.canReviewInterview && hasPendingInterview && old.teamSummary?.revision != widget.teamSummary?.revision;
      final reviewsChanged =
          old.canReview != widget.canReview ||
          old.canLeaderReview != widget.canLeaderReview ||
          old.canReviewInterview != widget.canReviewInterview ||
          old.member.sessionId != widget.member.sessionId ||
          old.member.reviewCount != widget.member.reviewCount ||
          !_sameReview(old.member.latestReview, widget.member.latestReview);
      if (reviewsChanged) {
        _scheduleLoadReviews();
      } else if (revisionAdvanced) {
        unawaited(_loadReviews(silent: true));
      }
      if (_selectedLeaderKey == null ||
          !_reviewableLeaders.any((seat) => reviewableLeaderSeatKey(seat) == _selectedLeaderKey)) {
        final fallback = defaultReviewableLeader(_reviewableLeaders, widget.teamSummary);
        _selectedLeaderKey = fallback == null ? null : reviewableLeaderSeatKey(fallback);
      }
    }
  }

  /// 是同一則評價：摘要有時帶評語、有時省略，不算有新的評價，不必重讀。
  static bool _sameReview(TeamMemberLatestReview? a, TeamMemberLatestReview? b) =>
      a?.createdAt == b?.createdAt && a?.score == b?.score && a?.reviewerSessionId == b?.reviewerSessionId;

  void _scheduleLoadReviews() {
    if (!_showsReviewsSection || (widget.onLoadReviewHistory == null && widget.onLoadReviews == null)) return;
    unawaited(_loadReviews());
  }

  Future<void> _loadReviews({String? sessionIdOverride, bool silent = false}) async {
    final historyLoader = widget.onLoadReviewHistory;
    final legacyLoader = widget.onLoadReviews;
    if (!_showsReviewsSection || (historyLoader == null && legacyLoader == null)) return;
    final serial = ++_reviewLoadSerial;
    final sessionId = sessionIdOverride ?? widget.member.sessionId;
    if (!silent) {
      setState(() {
        _loadingReviews = true;
        _reviewsError = null;
      });
    }
    try {
      if (historyLoader != null) {
        final history = await historyLoader(sessionId);
        if (!mounted || serial != _reviewLoadSerial) return;
        setState(() {
          _reviews = history.reviews;
          _interviews = history.interviews;
          _loadingReviews = false;
          _reviewsError = null;
        });
      } else {
        final list = await legacyLoader!(sessionId);
        if (!mounted || serial != _reviewLoadSerial) return;
        setState(() {
          _reviews = list;
          _loadingReviews = false;
          _reviewsError = null;
        });
      }
    } catch (failure) {
      if (!mounted || serial != _reviewLoadSerial) return;
      if (!silent) {
        setState(() {
          _reviewsError = teamFailure(failure, '读取评价记录');
          _loadingReviews = false;
        });
      }
    }
  }

  void _requestBack() {
    if (_removing) return;
    if (_hasUnsavedChanges && !_allowDiscardPop) {
      setState(() => _unsavedGuard = true);
      return;
    }
    widget.onBack();
  }

  void _discardAndLeave() {
    setState(() {
      _unsavedGuard = false;
      _allowDiscardPop = true;
    });
    widget.onBack();
  }

  void _askRemoveMember() {
    setState(() {
      _confirmingRemove = true;
      _removeError = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final box = _removeConfirmKey.currentContext;
      if (box == null || !box.mounted) return;
      unawaited(
        Scrollable.ensureVisible(
          box,
          duration: TapMotion.normal,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        ),
      );
    });
  }

  Future<void> _confirmRemoveMember() async {
    if (_removing) return;
    setState(() {
      _removing = true;
      _removeError = null;
    });
    try {
      await widget.onRemoveMember(widget.member);
      if (!mounted) return;
      setState(() {
        _removing = false;
        _confirmingRemove = false;
        _allowDiscardPop = true;
      });
      widget.onBack();
    } catch (failure) {
      if (mounted) {
        setState(() {
          _removing = false;
          _removeError = '移出失败：${teamFailure(failure, '移出成员')}';
        });
      }
    }
  }

  void _recoverLeaderSession(TeamSummary summary) {
    final target = summary.connectedLeaderMember ?? summary.actingLeaderMember ?? summary.primaryLeader;
    if (target == null) return;
    if (target.needsWake || target.isStandby) {
      widget.onWakeMember(target, openAfter: false);
    } else {
      widget.onOpenSession(target.sessionId);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final member = widget.member;
    final waking = widget.waking;
    final canProcess = !member.isStandby && !member.sessionId.startsWith('pending:') && widget.onOpenProcess != null;
    final scopeSpace = context.dependOnInheritedWidgetOfExactType<TeamMemberQuotaScope>()?.space;
    final checkAgyAuto =
        member.agent == 'agy' &&
        !member.isStandby &&
        !member.sessionId.startsWith('pending:') &&
        member.cliStatus?.permissionMode == 'auto' &&
        scopeSpace != null &&
        scopeSpace.capabilities['agentAutoMode'] == true;
    final agyAuto = checkAgyAuto ? cachedAgyMemberAutoStatus(scopeSpace, member.sessionId) : null;
    if (checkAgyAuto && agyAuto == null) {
      ensureAgyMemberAutoStatus(
        space: scopeSpace,
        api: scopeSpace.api,
        sessionId: member.sessionId,
        onUpdated: () {
          if (mounted) setState(() {});
        },
      );
    }
    final metrics = resolveMemberMetrics(
      member,
      quota: widget.quota,
      agyAutoStatus: agyAuto,
      awaitAgyAutoCheck: checkAgyAuto,
    );
    final stateColor = member.isOnVacation
        ? c.warning
        : member.isBlocked
        ? c.destructive
        : member.isWaitingApproval || member.isQuotaExhausted
        ? c.warning
        : member.isRunning
        ? c.success
        : member.isSleeping
        ? c.brand
        : c.mutedFg;
    final summary = widget.teamSummary;
    final title = summary != null
        ? leaderSeatDisplayTitle(member, summary, canLeaderLeave: widget.canLeaderLeave)
        : (member.isPrimaryLeader && member.displayName != '统筹' ? '${member.displayName} · 统筹' : member.displayName);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;

    // 卡片是一個語意分界、子項各自成為節點：不分開時，網頁版的讀屏把卡片標題、欄位與按鈕併成一個節點，按鈕點不到。
    Widget sectionCard({required String heading, Widget? trailing, required List<Widget> children}) => Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        padding: EdgeInsets.all(10 * k),
        decoration: BoxDecoration(
          color: c.surface,
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            Row(
              spacing: 6 * k,
              children: [
                Expanded(
                  child: Text(
                    heading,
                    style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w600, color: c.mutedFg),
                  ),
                ),
                ?trailing,
              ],
            ),
            ...children,
          ],
        ),
      ),
    );

    Widget infoRow(String label, String value) => Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      spacing: 8 * k,
      children: [
        Text(label, style: TapText.sans(11.5, height: 17.0, color: c.mutedFg)),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(11.8, height: 17.0, color: c.fg),
          ),
        ),
      ],
    );

    final modelText = metrics.model != null ? '${metrics.model}${metrics.fast ? ' · 快速' : ''}' : '默认';
    final worktreeText = member.useWorktree
        ? (member.branch != null && member.branch!.isNotEmpty ? member.branch! : '独立 worktree 分支')
        : '项目目录';

    return RouteBackScope(
      active: (_hasUnsavedChanges || _removing) && !_allowDiscardPop,
      allPlatforms: true,
      onPop: () {
        if (_hasUnsavedChanges && !_removing) {
          setState(() => _unsavedGuard = true);
        }
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 次層返回列：留在同一個右側欄／推入頁內，不另外彈出。
          Container(
            padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: c.border, width: k),
              ),
            ),
            child: Row(
              spacing: 6 * k,
              children: [
                TeamTap(
                  label: '返回成员列表',
                  onTap: _removing ? null : _requestBack,
                  radius: TapSizes.radiusSm * k,
                  minSize: touch ? 36 : null,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 3 * k),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 2 * k,
                      children: [
                        TapIconView(TapIcon.chevronLeft, size: 15, color: c.fg2),
                        Text(
                          '成员',
                          style: TapText.sans(11.8, height: 16.5, weight: FontWeight.w500, color: c.fg2),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    spacing: 6 * k,
                    children: [
                      Opacity(
                        opacity: member.needsWake ? 0.65 : 1.0,
                        child: TeamMemberAvatar(member: member, team: summary, size: 20 * k, surface: c.panelBg),
                      ),
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(12.2, height: 17.0, weight: FontWeight.w600, color: c.fg),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (_unsavedGuard && _hasUnsavedChanges)
            Container(
              key: const ValueKey('member-detail-unsaved-guard'),
              padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
              decoration: BoxDecoration(
                color: c.warning.withValues(alpha: 0.12),
                border: Border(
                  bottom: BorderSide(color: c.warning.withValues(alpha: 0.35), width: k),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * k,
                children: [
                  Text(
                    '当前有未保存的更改，离开将丢失已编辑内容。',
                    style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w500, color: c.warning),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    spacing: 8 * k,
                    children: [
                      TapButton(label: '继续编辑', small: true, onPressed: () => setState(() => _unsavedGuard = false)),
                      TapButton(label: '放弃更改并离开', small: true, quietDanger: true, onPressed: _discardAndLeave),
                    ],
                  ),
                ],
              ),
            ),
          Expanded(
            child: ListView(
              padding: EdgeInsets.fromLTRB(12 * k, 12 * k, 12 * k, 16 * k + keyboard),
              children: [
                // 1. 成員狀態、上下文與額度圖示，以及明確的「进入会话」／「查看过程」／「唤醒」按鈕。
                sectionCard(
                  heading: '状态与操作',
                  children: [
                    Row(
                      spacing: 6 * k,
                      children: [
                        Expanded(
                          child: Text(
                            '${agentLabel(member.agent)} · ${memberStateText(context, member)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(11.6, height: 17.0, weight: FontWeight.w500, color: stateColor),
                          ),
                        ),
                        TeamMemberStatusInline(member: member, quota: widget.quota),
                      ],
                    ),
                    if (widget.canWatchdog && member.attention != null)
                      Builder(
                        builder: (context) {
                          final att = member.attention!;
                          final accent = att.isCritical ? c.destructive : c.warning;
                          final leadScope = TeamLeadScope.read(context);
                          return Container(
                            key: ValueKey('member-detail-attention:${att.id}'),
                            padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 7 * k),
                            decoration: BoxDecoration(
                              color: accent.withValues(alpha: 0.08),
                              border: Border.all(color: accent.withValues(alpha: 0.32), width: k),
                              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 6 * k,
                              children: [
                                Text(
                                  attentionSummaryText(
                                    att,
                                    now: clock.now().millisecondsSinceEpoch,
                                    deliveredAt: widget.taskDeliveredAt,
                                  ),
                                  style: TapText.sans(11.2, height: 16.5, weight: FontWeight.w600, color: accent),
                                ),
                                Wrap(
                                  spacing: 6 * k,
                                  runSpacing: 6 * k,
                                  children: [
                                    if (!member.isStandby && !member.sessionId.startsWith('pending:'))
                                      TapButton(
                                        label: '进入会话处理',
                                        small: true,
                                        onPressed: () => widget.onOpenSession(member.sessionId),
                                      ),
                                    if (canProcess)
                                      TapButton(
                                        label: '查看过程',
                                        small: true,
                                        onPressed: () => widget.onOpenProcess!(member),
                                      ),
                                    if (leadScope != null && !member.isLeadershipSeat)
                                      TapButton(
                                        label: '@ 提醒',
                                        small: true,
                                        onPressed: () => leadScope.mentionMember(member, taskCode: member.taskCode),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    if (visibleMemberProgress(member) != null) TeamMemberProgressInline(member: member),
                    Wrap(
                      spacing: 8 * k,
                      runSpacing: 6 * k,
                      children: [
                        TapButton(
                          label: member.isStandby ? '启动并进入' : '进入会话',
                          primary: true,
                          small: true,
                          busy: waking && member.isStandby,
                          onPressed: waking
                              ? null
                              : () {
                                  if (member.isStandby) {
                                    widget.onWakeMember(member, openAfter: true);
                                  } else {
                                    widget.onOpenSession(member.sessionId);
                                  }
                                },
                        ),
                        if (canProcess)
                          TapButton(label: '查看过程', small: true, onPressed: () => widget.onOpenProcess!(member)),
                        if (member.needsWake)
                          TapButton(
                            label: waking ? '正在唤醒…' : '唤醒',
                            small: true,
                            busy: waking,
                            onPressed: waking ? null : () => widget.onWakeMember(member, openAfter: false),
                          ),
                      ],
                    ),
                  ],
                ),
                SizedBox(height: 10 * k),

                // 2. 成員資訊：名稱（可修改）、工具、目前任務、模型、思考強度、審批模式與工作區；模型與權限唯讀，切換在會話中做。
                sectionCard(
                  heading: '成员信息',
                  children: [
                    if (widget.onRename != null && teamMemberRenamable(member))
                      TeamMemberNameEditor(
                        member: member,
                        otherNames: [
                          for (final other in summary?.members ?? const <TeamMember>[])
                            if (other.sessionId != member.sessionId) other.displayName,
                        ],
                        onSave: widget.onRename!,
                        onDirtyChanged: (dirty) {
                          if (_nameDirty != dirty) {
                            setState(() {
                              _nameDirty = dirty;
                              if (!_hasUnsavedChanges) _unsavedGuard = false;
                            });
                          }
                        },
                      )
                    else
                      infoRow('名称', member.displayName),
                    infoRow('工具', agentLabel(member.agent)),
                    if (member.taskCode != null || member.taskTitle != null)
                      infoRow('当前任务', [?member.taskCode, ?member.taskTitle].join(' ')),
                    if (taskShowsLatestProgress(widget.currentTask) || widget.currentTask?.handoff != null)
                      Container(
                        key: const ValueKey('member-current-task-heartbeat'),
                        padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
                        decoration: BoxDecoration(
                          color: c.bg,
                          border: Border.all(color: c.border, width: k),
                          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 4 * k,
                          children: [
                            if (taskShowsLatestProgress(widget.currentTask))
                              Text.rich(
                                key: const ValueKey('member-current-task-progress'),
                                TextSpan(
                                  children: [
                                    TextSpan(
                                      text:
                                          '${taskLatestProgressLabel(widget.currentTask!.latestProgress!, now: widget.today)}：',
                                      style: TapText.sans(10.8, height: 15.5, color: c.mutedFg),
                                    ),
                                    TextSpan(
                                      text: singleLineTaskSummary(widget.currentTask!.latestProgress!.text),
                                      style: TapText.sans(11.4, height: 16.0, color: c.fg2),
                                    ),
                                  ],
                                ),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            if (widget.currentTask?.handoff case final handoff?)
                              Row(
                                key: const ValueKey('member-current-task-handoff'),
                                crossAxisAlignment: CrossAxisAlignment.start,
                                spacing: 5 * k,
                                children: [
                                  Padding(
                                    padding: EdgeInsets.only(top: 2 * k),
                                    child: TapIconView(TapIcon.fileText, size: 11.5 * k, color: c.mutedFg),
                                  ),
                                  Expanded(
                                    child: Text.rich(
                                      TextSpan(
                                        children: [
                                          TextSpan(
                                            text: handoff.hasContent
                                                ? '${taskHandoffLabel(handoff, now: widget.today)}：'
                                                : taskHandoffLabel(handoff, now: widget.today),
                                            style: TapText.sans(10.8, height: 15.5, color: c.mutedFg),
                                          ),
                                          if (handoff.hasContent)
                                            TextSpan(
                                              text: handoff.firstLine,
                                              style: TapText.sans(11.2, height: 15.5, color: c.fg2),
                                            ),
                                        ],
                                      ),
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                          ],
                        ),
                      ),
                    infoRow('模型', modelText),
                    infoRow('思考强度', metrics.effort ?? '默认'),
                    infoRow('审批模式', metrics.mode ?? '默认'),
                    if (member.profile != null && member.profile!.isNotEmpty) infoRow('配置', member.profile!),
                    infoRow('工作区', worktreeText),
                    Text(
                      member.isStandby ? '当前按创建时的配置启动，暂不支持在此修改模型与权限。' : '如需切换模型、思考强度或审批模式，请点击上方「进入会话」在会话中调整。',
                      style: TapText.sans(11.0, height: 16.0, color: c.mutedFg),
                    ),
                  ],
                ),
                SizedBox(height: 10 * k),

                // 3. 角色說明：就地顯示全文並直接編輯（舊後端無 rolePrompt 欄位時不顯示；僅留手動「转为繁体」，保存原文）。
                if (member.hasRolePrompt) ...[
                  TeamMemberRolePromptEditor(
                    member: member,
                    seatKey: teamMemberSeatKey(member, summary: summary),
                    fieldAddons: widget.reviewFieldAddons,
                    loadLatest: widget.onLoadRolePrompt,
                    onSave: widget.onSaveRolePrompt,
                    onDirtyChanged: (dirty) {
                      if (_promptDirty != dirty) {
                        setState(() {
                          _promptDirty = dirty;
                          if (!_hasUnsavedChanges) _unsavedGuard = false;
                        });
                      }
                    },
                    card: true,
                  ),
                  SizedBox(height: 10 * k),
                ],

                // 4a. 統籌休假與臨時統籌代理（僅在 capabilities.teamLeaderLeave == true 且成員為原席或代理席時顯示）。
                if (widget.canLeaderLeave && member.isLeadershipSeat && summary != null) ...[
                  Builder(
                    builder: (context) {
                      final vac = summary.leaderVacation;
                      final draft = summary.leaderHandoffDraft;
                      final nowLocal = _nowLocal();
                      final todayDate = (year: nowLocal.year, month: nowLocal.month, day: nowLocal.day);
                      final overdue = isLeaderReturnOverdue(summary, detail: widget.leaderTermDetail, nowMs: _nowMs());
                      final seatLine = leaderSeatStatusLine(
                        member,
                        summary,
                        nowLocal: nowLocal,
                        utcOffset: debugVacationUtcOffset,
                      );
                      final busy = _vacationBusy;

                      Widget modeChip(String label, bool active, VoidCallback onTap) => TeamTap(
                        label: label,
                        onTap: busy ? null : onTap,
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

                      final leaderEnded = isEffectiveLeaderSessionEnded(summary);
                      final recentTermId = (widget.lastLeaderTermId != null && widget.lastLeaderTermId!.isNotEmpty)
                          ? widget.lastLeaderTermId
                          : summary.lastLeaderTermId;
                      return sectionCard(
                        heading: member.isDeputyLeader ? '临时统筹代理' : '统筹休假',
                        trailing:
                            !widget.teamArchived &&
                                !leaderEnded &&
                                member.isPrimaryLeader &&
                                vac == null &&
                                widget.onOpenLeaderLeave != null
                            ? Semantics(
                                container: true,
                                child: TapButton(label: '开启休假', small: true, onPressed: widget.onOpenLeaderLeave),
                              )
                            : null,
                        children: [
                          if (vac != null) ...[
                            Container(
                              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
                              decoration: BoxDecoration(
                                color: (overdue || vac.isTransitioning ? c.warning : c.brand).withValues(alpha: 0.12),
                                border: Border.all(
                                  color: (overdue || vac.isTransitioning ? c.warning : c.brand).withValues(alpha: 0.35),
                                  width: k,
                                ),
                                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                              ),
                              child: Text(
                                seatLine ?? (member.isDeputyLeader ? '当前当值，代理团队协作' : '休假中，由临时统筹代理'),
                                style: TapText.sans(
                                  11.4,
                                  height: 16.0,
                                  weight: FontWeight.w500,
                                  color: overdue || vac.isTransitioning ? c.warning : c.brand,
                                ),
                              ),
                            ),
                            if (overdue)
                              Text(
                                leaderReturnOverdueBusyText,
                                style: TapText.sans(11.4, height: 16.5, color: c.destructive),
                              ),
                            Wrap(
                              spacing: 8 * k,
                              runSpacing: 6 * k,
                              children: [
                                if (!widget.teamArchived &&
                                    !leaderEnded &&
                                    vac.isActive &&
                                    widget.onOpenLeaderReturn != null)
                                  TapButton(
                                    label: overdue ? '重试销假' : '销假',
                                    primary: true,
                                    small: true,
                                    onPressed: widget.onOpenLeaderReturn,
                                  ),
                                if (!widget.teamArchived &&
                                    vac.isActive &&
                                    member.isPrimaryLeader &&
                                    widget.onUpdateLeaderLeaveUntil != null &&
                                    !_editingVacation)
                                  TapButton(label: '修改回归时间', small: true, onPressed: busy ? null : _openVacationEditor),
                                if (widget.onOpenLeaderHandoffDetail != null && vac.id.isNotEmpty)
                                  TapButton(
                                    label: '查看交接详情',
                                    small: true,
                                    onPressed: () => widget.onOpenLeaderHandoffDetail!(vac.id),
                                  ),
                              ],
                            ),
                            if (_editingVacation && vac.isActive && member.isPrimaryLeader) ...[
                              Wrap(
                                spacing: 6 * k,
                                runSpacing: 6 * k,
                                children: [
                                  modeChip('手动销假', !_vacationTimed, () {
                                    setState(() {
                                      _vacationDate = null;
                                      _vacationError = null;
                                    });
                                  }),
                                  modeChip('定时回归', _vacationTimed, () {
                                    if (_vacationDate != null) return;
                                    final fallback = _partsFromUtc(vac.until ?? (_nowMs() + 3600 * 1000));
                                    setState(() {
                                      _vacationDate = fallback.date;
                                      _vacationTime = fallback.time;
                                      _vacationError = null;
                                    });
                                  }),
                                ],
                              ),
                              if (_vacationTimed)
                                Row(
                                  spacing: 8 * k,
                                  children: [
                                    Expanded(
                                      flex: 3,
                                      child: VacationDatePickerField(
                                        value: _vacationDate,
                                        minDate: todayDate,
                                        enabled: !busy,
                                        onChanged: (next) => setState(() {
                                          _vacationDate = next;
                                          _vacationError = null;
                                        }),
                                      ),
                                    ),
                                    Expanded(
                                      flex: 2,
                                      child: VacationTimePickerField(
                                        value: _vacationTime,
                                        enabled: !busy,
                                        onChanged: (next) => setState(() {
                                          _vacationTime = next;
                                          _vacationError = null;
                                        }),
                                      ),
                                    ),
                                  ],
                                ),
                              if (_vacationError != null)
                                Text(_vacationError!, style: TapText.sans(11.2, height: 16.0, color: c.destructive)),
                              Row(
                                key: _vacationActionsKey,
                                spacing: 8 * k,
                                children: [
                                  TapButton(
                                    label: busy ? '正在保存…' : '保存回归时间',
                                    primary: true,
                                    small: true,
                                    busy: busy,
                                    onPressed: busy ? null : () => unawaited(_submitLeaderLeaveUntil()),
                                  ),
                                  TapButton(
                                    label: '取消',
                                    small: true,
                                    onPressed: busy ? null : () => setState(() => _editingVacation = false),
                                  ),
                                ],
                              ),
                            ],
                            if (!widget.teamArchived && leaderEnded && vac.isActive)
                              Container(
                                padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 7 * k),
                                decoration: BoxDecoration(
                                  color: c.warning.withValues(alpha: 0.08),
                                  border: Border.all(color: c.warning.withValues(alpha: 0.32), width: k),
                                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                                ),
                                child: Wrap(
                                  spacing: 8 * k,
                                  runSpacing: 6 * k,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  alignment: WrapAlignment.spaceBetween,
                                  children: [
                                    Text(
                                      '当前当值统筹会话已结束，请先恢复后再销假。',
                                      style: TapText.sans(11.4, height: 16.5, color: c.fg2),
                                    ),
                                    TapButton(
                                      label: waking ? '正在恢复…' : '恢复当值统筹',
                                      small: true,
                                      busy: waking,
                                      onPressed: waking ? null : () => _recoverLeaderSession(summary),
                                    ),
                                  ],
                                ),
                              ),
                          ] else ...[
                            if (draft != null && draft.isOutbound && draft.isWriting)
                              Text(
                                '正在撰写交接说明',
                                style: TapText.sans(11.4, height: 16.5, weight: FontWeight.w500, color: c.brand),
                              ),
                            Text(
                              !widget.teamArchived && leaderEnded
                                  ? '统筹会话已结束，请先恢复统筹后再开启休假。'
                                  : '开启休假后，将另开新会话担任临时统筹代理团队协作，不改变现有成员职责。',
                              style: TapText.sans(11.4, height: 16.5, color: c.mutedFg),
                            ),
                            if (!widget.teamArchived && leaderEnded)
                              Align(
                                alignment: Alignment.centerLeft,
                                child: TapButton(
                                  label: waking ? '正在恢复…' : '恢复统筹',
                                  small: true,
                                  busy: waking,
                                  onPressed: waking ? null : () => _recoverLeaderSession(summary),
                                ),
                              ),
                            if (member.isPrimaryLeader &&
                                recentTermId != null &&
                                recentTermId.isNotEmpty &&
                                widget.onOpenLeaderHandoffDetail != null)
                              Wrap(
                                spacing: 8 * k,
                                runSpacing: 6 * k,
                                children: [
                                  TapButton(
                                    key: const ValueKey('member-recent-handoff-detail'),
                                    label: '查看最近交接详情',
                                    small: true,
                                    onPressed: () => widget.onOpenLeaderHandoffDetail!(recentTermId),
                                  ),
                                ],
                              ),
                          ],
                        ],
                      );
                    },
                  ),
                  SizedBox(height: 10 * k),
                ],

                // 4b. 普通成員休假設定（統籌與已卸任代理席位不走此表單，舊後端 capabilities.teamVacation 未啟用時不顯示）。
                if (widget.canVacation && !member.isAnyLeadershipSeat) ...[
                  Builder(
                    builder: (context) {
                      final vacation = member.vacation;
                      final busy = _vacationBusy || widget.savingVacation;
                      final nowLocal = _nowLocal();
                      return sectionCard(
                        heading: '休假',
                        trailing:
                            !widget.teamArchived &&
                                !_editingVacation &&
                                vacation == null &&
                                widget.onSetVacation != null
                            ? TapButton(
                                label: '开启休假',
                                small: true,
                                busy: busy,
                                onPressed: busy
                                    ? null
                                    : () => setState(() {
                                        _editingVacation = true;
                                        _vacationError = null;
                                      }),
                              )
                            : null,
                        children: [
                          if (vacation != null) ...[
                            Container(
                              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
                              decoration: BoxDecoration(
                                color: c.warning.withValues(alpha: 0.12),
                                border: Border.all(color: c.warning.withValues(alpha: 0.35), width: k),
                                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                              ),
                              child: Row(
                                spacing: 6 * k,
                                children: [
                                  Container(
                                    width: 6 * k,
                                    height: 6 * k,
                                    decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
                                  ),
                                  Expanded(
                                    child: Text(
                                      vacationStatusText(
                                        vacation,
                                        nowLocal: nowLocal,
                                        utcOffset: debugVacationUtcOffset,
                                      ),
                                      style: TapText.sans(
                                        11.4,
                                        height: 16.0,
                                        weight: FontWeight.w500,
                                        color: c.warning,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (!widget.teamArchived)
                              Wrap(
                                spacing: 8 * k,
                                runSpacing: 6 * k,
                                children: [
                                  if (widget.onEndVacation != null)
                                    TapButton(
                                      label: '销假',
                                      primary: true,
                                      small: true,
                                      busy: busy,
                                      onPressed: busy ? null : () => unawaited(_cancelVacation()),
                                    ),
                                  if (widget.onSetVacation != null && !_editingVacation)
                                    TapButton(
                                      label: '修改回归时间',
                                      small: true,
                                      onPressed: busy
                                          ? null
                                          : () => setState(() {
                                              _editingVacation = true;
                                              _vacationError = null;
                                            }),
                                    ),
                                ],
                              ),
                          ] else if (!_editingVacation)
                            Text(teamMemberVacationIntro, style: TapText.sans(11.4, height: 16.5, color: c.mutedFg)),
                          if (_editingVacation && widget.onSetVacation != null)
                            TeamMemberVacationForm(
                              member: member,
                              externalBusy: busy,
                              onSubmit: widget.onSetVacation!,
                              onSubmitted: () {
                                if (mounted) {
                                  setState(() {
                                    _editingVacation = false;
                                    _vacationError = null;
                                  });
                                }
                              },
                              onCancel: () => setState(() {
                                _editingVacation = false;
                                _vacationError = null;
                              }),
                            )
                          else if (_vacationError != null)
                            Text(_vacationError!, style: TapText.sans(11.2, height: 16.0, color: c.destructive)),
                        ],
                      );
                    },
                  ),
                  SizedBox(height: 10 * k),
                ],

                // 4c. 一般成員單獨觸發「评价统筹」（僅在 capabilities.teamLeaderReviews == true、非統籌席位且團隊未歸檔時顯示；不設全員批次評價）。
                if (widget.canLeaderReview &&
                    !member.isAnyLeadershipSeat &&
                    !widget.teamArchived &&
                    _reviewableLeaders.isNotEmpty &&
                    widget.onRequestLeaderReview != null) ...[
                  Builder(
                    builder: (context) {
                      final leaders = _reviewableLeaders;
                      final selectedTarget = _resolveSelectedLeader();
                      final busy = _submittingLeaderReview || widget.requestingLeaderReview;
                      final singleTarget = leaders.length == 1 ? leaders.first : null;
                      final selectedPending =
                          selectedTarget != null && hasPendingLeaderReviewFor(member, selectedTarget);
                      return KeyedSubtree(
                        key: const ValueKey('member-review-leader-card'),
                        child: sectionCard(
                          heading: '评价统筹',
                          children: [
                            if (member.pendingLeaderReviews.isNotEmpty)
                              Container(
                                key: const ValueKey('member-pending-leader-reviews'),
                                padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
                                decoration: BoxDecoration(
                                  color: c.warning.withValues(alpha: 0.12),
                                  border: Border.all(color: c.warning.withValues(alpha: 0.35), width: k),
                                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  spacing: 4 * k,
                                  children: [
                                    for (final item in member.pendingLeaderReviews)
                                      Row(
                                        spacing: 6 * k,
                                        children: [
                                          Container(
                                            width: 6 * k,
                                            height: 6 * k,
                                            decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
                                          ),
                                          Expanded(
                                            child: Text(
                                              '等待「${member.displayName}」评价${pendingLeaderReviewTargetText(item)}',
                                              style: TapText.sans(
                                                11.4,
                                                height: 16.0,
                                                weight: FontWeight.w500,
                                                color: c.warning,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                  ],
                                ),
                              ),
                            if (singleTarget != null) ...[
                              Text(
                                '邀请「${member.displayName}」单独评价${reviewableLeaderTargetText(singleTarget)}在当值期间的协作，结果仅供用户查看。',
                                style: TapText.sans(11.4, height: 16.5, color: c.mutedFg),
                              ),
                              Align(
                                alignment: Alignment.centerLeft,
                                child: TapButton(
                                  key: const ValueKey('member-review-leader-submit'),
                                  label: selectedPending ? '等待评价中' : '评价统筹',
                                  primary: !selectedPending,
                                  small: true,
                                  busy: busy,
                                  onPressed: busy || selectedPending
                                      ? null
                                      : () => unawaited(_submitLeaderReview(singleTarget)),
                                ),
                              ),
                            ] else ...[
                              Text(
                                '选择要由「${member.displayName}」评价的统筹对象：',
                                style: TapText.sans(11.4, height: 16.5, color: c.mutedFg),
                              ),
                              for (final seat in leaders)
                                Builder(
                                  builder: (context) {
                                    final seatKey = reviewableLeaderSeatKey(seat);
                                    final active =
                                        selectedTarget != null && reviewableLeaderSeatKey(selectedTarget) == seatKey;
                                    final seatPending = hasPendingLeaderReviewFor(member, seat);
                                    final label = reviewableLeaderOptionLabel(seat, summary: summary);
                                    final optionText = label.status == null
                                        ? label.title
                                        : '${label.title} · ${label.status}';
                                    return TeamTap(
                                      key: ValueKey('review-leader-option:$seatKey'),
                                      label: seatPending ? '$optionText，等待评价中' : optionText,
                                      selected: active,
                                      radius: TapSizes.radiusSm * k,
                                      onTap: busy
                                          ? null
                                          : () => setState(() {
                                              _selectedLeaderKey = seatKey;
                                              _leaderReviewError = null;
                                            }),
                                      child: Container(
                                        padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 7 * k),
                                        decoration: BoxDecoration(
                                          color: active ? c.brand.withValues(alpha: 0.10) : c.bg,
                                          border: Border.all(
                                            color: active ? c.brand.withValues(alpha: 0.55) : c.border,
                                            width: k,
                                          ),
                                          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                                        ),
                                        child: Row(
                                          spacing: 8 * k,
                                          children: [
                                            Container(
                                              width: 14 * k,
                                              height: 14 * k,
                                              decoration: BoxDecoration(
                                                shape: BoxShape.circle,
                                                border: Border.all(
                                                  color: active ? c.brand : c.borderStrong,
                                                  width: (active ? 4 : 1.5) * k,
                                                ),
                                              ),
                                            ),
                                            Expanded(
                                              child: Text(
                                                optionText,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TapText.sans(
                                                  11.6,
                                                  height: 16.0,
                                                  weight: active ? FontWeight.w600 : FontWeight.w400,
                                                  color: active ? c.fg : c.fg2,
                                                ),
                                              ),
                                            ),
                                            if (seatPending)
                                              Text(
                                                '等待评价中',
                                                style: TapText.sans(
                                                  10.6,
                                                  height: 15.0,
                                                  weight: FontWeight.w500,
                                                  color: c.warning,
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              Align(
                                alignment: Alignment.centerLeft,
                                child: TapButton(
                                  key: const ValueKey('member-review-leader-submit'),
                                  label: selectedPending ? '等待评价中' : '评价统筹',
                                  primary: !selectedPending,
                                  small: true,
                                  busy: busy,
                                  onPressed: busy || selectedTarget == null || selectedPending
                                      ? null
                                      : () => unawaited(_submitLeaderReview(selectedTarget)),
                                ),
                              ),
                            ],
                            if (_leaderReviewError case final err?)
                              Text(
                                err,
                                key: const ValueKey('member-review-leader-error'),
                                style: TapText.sans(11.2, height: 16.0, color: c.destructive),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                  SizedBox(height: 10 * k),
                ],

                // 5. 工作評價與反思紀錄：一般成員依 capabilities.teamReviews、統籌席位（含原統籌與臨時統籌）依 capabilities.teamLeaderReviews 顯示。
                if (_showsReviewsSection) ...[
                  TeamMemberReviews(
                    member: member,
                    seatKey: teamMemberSeatKey(member, summary: summary),
                    reviews: _reviews,
                    interviews: _interviews,
                    loading: _loadingReviews,
                    error: _reviewsError,
                    pending: widget.pendingReview,
                    requesting: widget.requestingReview,
                    isLeaderSeat: member.isAnyLeadershipSeat,
                    teamArchived: widget.teamArchived,
                    canInterview: widget.canReviewInterview,
                    interviewDisabledReason: reviewInterviewUnavailableReason(member, summary),
                    requestingInterview: widget.requestingInterview,
                    onRequest: !widget.teamArchived && !member.isAnyLeadershipSeat && widget.onRequestReview != null
                        ? widget.onRequestReview
                        : null,
                    onStartInterview:
                        widget.canReviewInterview && !widget.teamArchived && widget.onStartInterview != null
                        ? _handleStartInterview
                        : null,
                    onOpenSession: widget.onOpenSession,
                    fieldAddons: widget.reviewFieldAddons,
                    onRetry: () => unawaited(_loadReviews()),
                  ),
                  SizedBox(height: 10 * k),
                ],

                // 6. 移出成員（非統籌席位成員且團隊未歸檔時收在底部，展開 0.6s 二次確認，待成功後才退回）。
                if (!member.isAnyLeadershipSeat && !widget.teamArchived) ...[
                  SizedBox(height: 12 * k),
                  if (_confirmingRemove)
                    Container(
                      key: _removeConfirmKey,
                      padding: EdgeInsets.all(10 * k),
                      decoration: BoxDecoration(
                        color: c.destructive.withValues(alpha: 0.08),
                        border: Border.all(color: c.destructive.withValues(alpha: 0.35), width: k),
                        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 8 * k,
                        children: [
                          Text(
                            '将「${member.displayName}」移出团队？移除后不再接收团队任务，进行中的任务仍挂在其名下；其会话不会结束，之后会回到项目文件夹。',
                            style: TapText.sans(11.6, height: 17.0, color: c.fg),
                          ),
                          if (_removeError != null)
                            Text(_removeError!, style: TapText.sans(11.2, height: 16.0, color: c.destructive)),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            spacing: 8 * k,
                            children: [
                              TapButton(
                                label: '取消',
                                small: true,
                                onPressed: _removing
                                    ? null
                                    : () => setState(() {
                                        _confirmingRemove = false;
                                        _removeError = null;
                                      }),
                              ),
                              ArmedDangerButton(
                                label: _removing ? '正在移出…' : '确认移出',
                                onPressed: _removing ? null : () => unawaited(_confirmRemoveMember()),
                              ),
                            ],
                          ),
                        ],
                      ),
                    )
                  else
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TapButton(
                        label: '移出成员',
                        icon: TapIcon.trash2,
                        small: true,
                        quietDanger: true,
                        onPressed: _askRemoveMember,
                      ),
                    ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 成員休假表單（詳情頁與側欄右鍵選單共用，維持同一份校驗、預設帶入與說明文字）。
class TeamMemberVacationForm extends StatefulWidget {
  const TeamMemberVacationForm({
    super.key,
    required this.member,
    required this.onSubmit,
    required this.onCancel,
    this.onSubmitted,
    this.externalBusy = false,
    this.showIntro = false,
    this.sheetLayout = false,
  });

  final TeamMember member;
  final Future<void> Function(int? until) onSubmit;
  final VoidCallback onCancel;
  final VoidCallback? onSubmitted;
  final bool externalBusy;
  final bool showIntro;

  /// 在獨立彈窗中使用時為 true：啟用可捲動內容區、鍵盤讓位與吸底操作欄（避免手機鍵盤遮死保存按鈕）。
  final bool sheetLayout;

  @override
  State<TeamMemberVacationForm> createState() => _TeamMemberVacationFormState();
}

class _TeamMemberVacationFormState extends State<TeamMemberVacationForm> {
  var _fromQuota = false;
  var _busy = false;
  String? _error;
  VacationDateValue? _date;
  VacationTimeValue _time = (hour: 9, minute: 0);

  bool get _timed => _date != null;

  int _nowMs() => debugVacationNowMs ?? DateTime.now().millisecondsSinceEpoch;

  DateTime _nowLocal() => vacationUtcToLocal(_nowMs(), utcOffset: debugVacationUtcOffset);

  ({VacationDateValue date, VacationTimeValue time}) _partsFromUtc(int utcMs) {
    final dt = vacationUtcToLocal(utcMs, utcOffset: debugVacationUtcOffset);
    return (date: (year: dt.year, month: dt.month, day: dt.day), time: (hour: dt.hour, minute: dt.minute));
  }

  void _initValues() {
    final now = _nowMs();
    final existing = widget.member.vacation;
    final quotaReset = defaultVacationUntil(widget.member, nowMs: now);
    int? initialUntil;
    var timed = false;
    var fromQuota = false;
    if (existing != null) {
      initialUntil = existing.until;
      timed = initialUntil != null;
    } else if (quotaReset != null) {
      initialUntil = quotaReset;
      timed = true;
      fromQuota = true;
    }
    final seed = _partsFromUtc(initialUntil ?? (now + 3600 * 1000));
    _date = timed ? seed.date : null;
    _time = seed.time;
    _fromQuota = fromQuota;
    _error = null;
  }

  @override
  void initState() {
    super.initState();
    _initValues();
  }

  @override
  void didUpdateWidget(covariant TeamMemberVacationForm old) {
    super.didUpdateWidget(old);
    if (old.member.sessionId != widget.member.sessionId) {
      _initValues();
    }
  }

  void _applyPreset(int utcMs, {bool fromQuota = false}) {
    final parts = _partsFromUtc(utcMs);
    setState(() {
      _date = parts.date;
      _time = parts.time;
      _fromQuota = fromQuota;
      _error = null;
    });
  }

  Future<void> _submit() async {
    if (_busy || widget.externalBusy) return;
    int? until;
    if (_date case final date?) {
      final parsed = vacationLocalPartsToUtcMs(
        year: date.year,
        month: date.month,
        day: date.day,
        hour: _time.hour,
        minute: _time.minute,
        utcOffset: debugVacationUtcOffset,
      );
      if (parsed == null) {
        setState(() => _error = '所选日期或时间无效，请重新选择');
        return;
      }
      if (parsed <= _nowMs()) {
        setState(() => _error = '回归时间必须晚于当前时间');
        return;
      }
      until = parsed;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.onSubmit(until);
      if (mounted) widget.onSubmitted?.call();
    } catch (failure) {
      if (mounted) {
        setState(() => _error = '保存失败：${teamFailure(failure, '更新休假')}');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final busy = _busy || widget.externalBusy;
    final vacation = widget.member.vacation;
    final quotaReset = defaultVacationUntil(widget.member, nowMs: _nowMs());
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
    Widget modeChip(String label, bool active, VoidCallback onTap) => TeamTap(
      label: label,
      onTap: busy ? null : onTap,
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
    final fieldsColumn = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        if (widget.showIntro) Text(teamMemberVacationIntro, style: TapText.sans(11.4, height: 16.5, color: c.mutedFg)),
        Wrap(
          spacing: 6 * k,
          runSpacing: 6 * k,
          children: [
            modeChip('手动销假', !_timed, () {
              setState(() {
                _date = null;
                _fromQuota = false;
                _error = null;
              });
            }),
            modeChip('定时回归', _timed, () {
              if (_date != null) return;
              final fallback = _partsFromUtc(vacation?.until ?? quotaReset ?? (_nowMs() + 3600 * 1000));
              setState(() {
                _date = fallback.date;
                _time = fallback.time;
                _fromQuota = vacation == null && quotaReset != null;
                _error = null;
              });
            }),
          ],
        ),
        if (_timed) ...[
          if (_fromQuota) Text('已自动带入额度重置时间，可自行修改。', style: TapText.sans(11.2, height: 16.0, color: c.warning)),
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
                      value: _date,
                      minDate: todayDate,
                      enabled: !busy,
                      onChanged: (next) => setState(() {
                        _date = next;
                        _fromQuota = false;
                        _error = null;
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
                      value: _time,
                      enabled: !busy,
                      onChanged: (next) => setState(() {
                        _time = next;
                        _fromQuota = false;
                        _error = null;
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
                TapTextButton(label: '额度重置时', onPressed: busy ? null : () => _applyPreset(quotaReset, fromQuota: true)),
              TapTextButton(label: '+1 小时', onPressed: busy ? null : () => _applyPreset(_nowMs() + 3600 * 1000)),
              if (tomorrowNine != null)
                TapTextButton(label: '明天 09:00', onPressed: busy ? null : () => _applyPreset(tomorrowNine)),
            ],
          ),
          Text('按本机时区选择，到期自动回归；不选日期则为手动销假。', style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
        ] else
          Text('不设置回归时间，需要稍后手动点击「销假」恢复任务分派。', style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
        if (_error != null) Text(_error!, style: TapText.sans(11.2, height: 16.0, color: c.destructive)),
      ],
    );
    final actionsRow = Row(
      mainAxisAlignment: MainAxisAlignment.end,
      spacing: 8 * k,
      children: [
        TapButton(label: '取消', small: true, onPressed: busy ? null : widget.onCancel),
        TapButton(
          label: vacation != null ? '保存回归时间' : '确认休假',
          primary: true,
          small: true,
          busy: busy,
          onPressed: busy ? null : () => unawaited(_submit()),
        ),
      ],
    );
    if (!widget.sheetLayout) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [fieldsColumn, actionsRow],
      );
    }
    final mobile = UiScale.mobileOf(context);
    final kb = MediaQuery.viewInsetsOf(context).bottom;
    return AnimatedPadding(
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
              child: fieldsColumn,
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
            child: actionsRow,
          ),
        ],
      ),
    );
  }
}

/// 成員角色說明編輯表單（詳情頁與側欄右鍵選單共用，維持同一份校驗、插件轉換、變更防覆寫與說明文字）。
class TeamMemberRolePromptEditor extends StatefulWidget {
  const TeamMemberRolePromptEditor({
    super.key,
    required this.member,
    required this.onSave,
    this.seatKey,
    this.loadLatest,
    this.fieldAddons,
    this.card = false,
    this.sheetLayout = false,
    this.onCancel,
    this.onSaved,
    this.onDirtyChanged,
  });

  final TeamMember member;
  final Future<void> Function(String text) onSave;

  /// 跨喚醒換號穩定的席位複合鍵（未提供時以 [teamMemberSeatKey] 推導）。
  final String? seatKey;

  /// 讀目前的角色說明全文（沒有設定時是空字串）：摘要省略全文時打開就讀，保存前再讀一次確認沒有被別處改過。讀到之前不可編輯、不可
  /// 保存，否則空白會蓋掉原本的說明。未提供時只比對 [member.rolePrompt]。
  final Future<String> Function()? loadLatest;
  final FieldAddons? fieldAddons;

  /// 是否以詳情頁的卡片外框包覆（詳情頁為 true，彈窗表單為 false）。
  final bool card;

  /// 在獨立彈窗中使用時為 true：啟用可捲動內容區、鍵盤讓位與吸底操作欄（避免手機鍵盤遮死保存按鈕）。
  final bool sheetLayout;
  final VoidCallback? onCancel;
  final VoidCallback? onSaved;
  final ValueChanged<bool>? onDirtyChanged;

  @override
  State<TeamMemberRolePromptEditor> createState() => _TeamMemberRolePromptEditorState();
}

class _TeamMemberRolePromptEditorState extends State<TeamMemberRolePromptEditor> {
  late final _text = TextEditingController(text: widget.member.rolePrompt ?? '');
  late String _basePrompt = widget.member.rolePrompt ?? '';
  String? _conflictLatest;
  var _saving = false;
  var _dirty = false;
  String? _saved;
  String? _failure;

  /// 手上有全文，可以編輯；摘要省略全文時要先讀到。
  late var _ready = !widget.member.rolePromptOmitted;
  var _loading = false;
  String? _loadError;

  /// 讀到的全文對應摘要裡的哪個指紋：摘要的指紋跟它不同，就是別處改過，要重讀。
  String? _loadedRev;

  /// 換成別的成員後，還在讀的那一次作廢。
  var _generation = 0;

  @override
  void initState() {
    super.initState();
    _text.addListener(_changed);
    if (!_ready) unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant TeamMemberRolePromptEditor old) {
    super.didUpdateWidget(old);
    final member = widget.member;
    final oldKey = old.seatKey ?? teamMemberSeatKey(old.member);
    final nextKey = widget.seatKey ?? teamMemberSeatKey(member);
    if (oldKey != nextKey) {
      _generation++;
      final incoming = member.rolePrompt ?? '';
      _syncText(incoming);
      _basePrompt = incoming;
      _conflictLatest = null;
      _dirty = false;
      _saved = null;
      _failure = null;
      _loading = false;
      _loadError = null;
      _loadedRev = null;
      _ready = !member.rolePromptOmitted;
      if (!_ready) unawaited(_load());
    } else if (!member.rolePromptOmitted) {
      _ready = true;
      _loadError = null;
      _loadedRev = null;
      _take(member.rolePrompt ?? '');
    } else if (_ready && !_loading && member.rolePromptRev != _loadedRev) {
      unawaited(_load());
    }
  }

  /// 外部的內容是 [incoming]：還沒改過就換上；使用者正在編輯時保留輸入，標記衝突並提供載入最新內容。
  void _take(String incoming) {
    if (incoming == _basePrompt) return;
    if (_dirty) {
      _conflictLatest = incoming;
      return;
    }
    if (incoming != _text.text) _syncText(incoming);
    _basePrompt = incoming;
    _conflictLatest = null;
    _saved = null;
  }

  /// 讀全文。第一次讀失敗時顯示原因並可重試；已在編輯時的重讀失敗不打斷，保存前還會再確認。
  Future<void> _load() async {
    final generation = _generation;
    bool stale() => !mounted || generation != _generation;
    _loading = true;
    _loadError = null;
    try {
      while (true) {
        final rev = widget.member.rolePromptRev;
        final text = await _readLatest();
        if (stale()) return;
        // 讀的途中又改過：摘要的指紋已經不同，再讀一次才是最新的。
        if (widget.member.rolePromptOmitted && widget.member.rolePromptRev != rev) continue;
        setState(() {
          _loading = false;
          _loadedRev = rev;
          if (_ready) {
            _take(text);
          } else {
            _ready = true;
            _basePrompt = text;
            _syncText(text);
          }
        });
        return;
      }
    } catch (failure) {
      if (stale()) return;
      setState(() {
        _loading = false;
        if (!_ready) _loadError = '读取失败：${teamFailure(failure, '读取角色说明')}';
      });
    }
  }

  Future<String> _readLatest() async {
    if (widget.loadLatest case final load?) return load();
    if (widget.member.rolePromptOmitted) throw StateError('沒有讀取角色說明的方式');
    return widget.member.rolePrompt ?? '';
  }

  void _syncText(String value) {
    _text.removeListener(_changed);
    _text.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
    _text.addListener(_changed);
  }

  @override
  void dispose() {
    _text
      ..removeListener(_changed)
      ..dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted || !_ready) return;
    final nextDirty = _text.text.trim() != _basePrompt.trim();
    final dirtyChanged = nextDirty != _dirty;
    setState(() {
      _dirty = nextDirty;
      _failure = null;
    });
    if (dirtyChanged) widget.onDirtyChanged?.call(nextDirty);
  }

  void _loadLatest() {
    final latest = _conflictLatest;
    if (latest == null) return;
    _syncText(latest);
    final wasDirty = _dirty;
    setState(() {
      _basePrompt = latest;
      _conflictLatest = null;
      _dirty = false;
      _failure = null;
      _saved = null;
    });
    if (wasDirty) widget.onDirtyChanged?.call(false);
  }

  Future<void> _save() async {
    final unchanged = _text.text.trim() == _basePrompt.trim();
    if (!_ready || _saving || unchanged || _conflictLatest != null || rolePromptError(_text.text) != null) return;
    setState(() {
      _saving = true;
      _failure = null;
    });
    try {
      // 別處可能剛改過而摘要還沒到：先讀最新的比對；讀不到就不保存，以免蓋掉沒看過的內容。
      final latest = await _readLatest();
      if (!mounted) return;
      if (latest != _basePrompt) {
        setState(() => _conflictLatest = latest);
        return;
      }
      // 角色說明保存原文；成員實際收到時由執行內核依其 CLI 設定轉換。
      final trimmed = _text.text.trim();
      await widget.onSave(trimmed);
      if (mounted) {
        if (_text.text != trimmed) _syncText(trimmed);
        final wasDirty = _dirty;
        setState(() {
          _basePrompt = trimmed;
          _conflictLatest = null;
          _saved = trimmed;
          _dirty = false;
        });
        if (wasDirty) widget.onDirtyChanged?.call(false);
        widget.onSaved?.call();
      }
    } catch (failure) {
      if (mounted) setState(() => _failure = '保存失败：${teamFailure(failure, '保存')}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final length = _text.text.trim().runes.length;
    final tooLong = rolePromptError(_text.text);
    final unchanged = _text.text.trim() == _basePrompt.trim();
    final hasConflict = _conflictLatest != null;
    final saveStatus = _saving
        ? ('正在保存…', c.mutedFg)
        : hasConflict
        ? ('角色说明已在其他位置更改', c.warning)
        : _failure != null
        ? (_failure!, c.destructive)
        : tooLong != null
        ? (tooLong, c.destructive)
        : _saved != null && _saved == _text.text.trim()
        ? ('已保存', c.success)
        : null;

    final editorFields = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        Row(
          spacing: 6 * k,
          children: [
            Expanded(
              child: Text(
                '角色说明',
                style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w600, color: c.mutedFg),
              ),
            ),
            if (_ready)
              Text(
                '$length / $teamRolePromptMax',
                style: TapText.mono(10.6, height: 15.0, color: tooLong != null ? c.destructive : c.mutedFg),
              ),
          ],
        ),
        if (_ready)
          Semantics(
            container: true,
            child: AddonField(
              controller: _text,
              label: '「${widget.member.displayName}」的角色说明',
              placeholder: '例如：负责前端界面与交互的实现，完成后说明改动的文件与测试结果。',
              addons: widget.fieldAddons,
              minHeight: 132 * k,
              maxLength: 100000,
            ),
          )
        else
          Container(
            constraints: BoxConstraints(minHeight: 132 * k),
            alignment: Alignment.center,
            padding: EdgeInsets.all(12 * k),
            decoration: BoxDecoration(
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 8 * k,
              children: [
                Text(
                  _loadError ?? '正在读取角色说明…',
                  textAlign: TextAlign.center,
                  style: TapText.sans(12.0, height: 18.0, color: _loadError == null ? c.mutedFg : c.destructive),
                ),
                if (_loadError != null)
                  TapButton(label: '重试', small: true, onPressed: () => setState(() => unawaited(_load()))),
              ],
            ),
          ),
        Text(teamRolePromptNote, style: TapText.sans(11.2, height: 16.5, color: c.mutedFg)),
      ],
    );

    final footerRow = Row(
      spacing: 8 * k,
      children: [
        Expanded(
          child: saveStatus == null
              ? const SizedBox.shrink()
              : Text(
                  saveStatus.$1,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.4, height: 16.5, color: saveStatus.$2),
                ),
        ),
        if (hasConflict) TapButton(label: '加载最新内容', small: true, onPressed: _saving ? null : _loadLatest),
        if (widget.onCancel != null) TapButton(label: '取消', small: true, onPressed: _saving ? null : widget.onCancel),
        TapButton(
          label: '保存',
          primary: true,
          small: true,
          busy: _saving,
          onPressed: !_ready || _saving || tooLong != null || unchanged || hasConflict
              ? null
              : () => unawaited(_save()),
        ),
      ],
    );

    if (widget.sheetLayout) {
      final mobile = UiScale.mobileOf(context);
      final kb = MediaQuery.viewInsetsOf(context).bottom;
      return AnimatedPadding(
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
                child: editorFields,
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
              child: footerRow,
            ),
          ],
        ),
      );
    }

    final body = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [editorFields, footerRow],
    );

    if (!widget.card) return body;
    return Container(
      padding: EdgeInsets.all(10 * k),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: body,
    );
  }
}

/// 成員詳情的名稱欄：照角色說明的寫法，改了以後按「保存」（或按回車）送出；先照後端同一套規則在頁面上檢查，
/// 後端回的錯誤原文照寫。外部改了名稱（其他裝置、統籌）而這裡沒在改時跟著換。
class TeamMemberNameEditor extends StatefulWidget {
  const TeamMemberNameEditor({
    super.key,
    required this.member,
    required this.onSave,
    this.otherNames = const [],
    this.onDirtyChanged,
  });

  final TeamMember member;
  final Future<void> Function(String name) onSave;

  /// 同團隊其他成員的名稱（重名檢查）。
  final List<String> otherNames;
  final ValueChanged<bool>? onDirtyChanged;

  @override
  State<TeamMemberNameEditor> createState() => _TeamMemberNameEditorState();
}

class _TeamMemberNameEditorState extends State<TeamMemberNameEditor> {
  late final _text = TextEditingController(text: widget.member.displayName)..addListener(_changed);
  var _saving = false;
  var _dirty = false;
  String? _failure;
  String? _saved;

  @override
  void didUpdateWidget(covariant TeamMemberNameEditor old) {
    super.didUpdateWidget(old);
    final incoming = widget.member.displayName;
    final editing = _text.text.trim() != old.member.displayName;
    if (incoming != old.member.displayName && (!editing || old.member.sessionId != widget.member.sessionId)) {
      _text.text = incoming;
      if (_dirty) {
        _dirty = false;
        widget.onDirtyChanged?.call(false);
      }
    }
  }

  @override
  void dispose() {
    _text
      ..removeListener(_changed)
      ..dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    final nextDirty = !_unchanged;
    final dirtyChanged = nextDirty != _dirty;
    setState(() {
      _dirty = nextDirty;
      _failure = null;
    });
    if (dirtyChanged) widget.onDirtyChanged?.call(nextDirty);
  }

  bool get _unchanged => _text.text.trim() == widget.member.displayName;

  String? get _error => _unchanged ? null : teamMemberNameError(_text.text, others: widget.otherNames);

  Future<void> _save() async {
    if (_saving || _unchanged || _error != null) return;
    final submitted = _text.text;
    final name = submitted.trim();
    setState(() {
      _saving = true;
      _failure = null;
    });
    try {
      await widget.onSave(name);
      if (!mounted) return;
      // 只在欄位還是送出的那一段字時去掉頭尾空白；保存期間又打的字留著。
      if (_text.text == submitted && submitted != name) _text.text = name;
      final wasDirty = _dirty;
      setState(() {
        _saved = name;
        _dirty = false;
      });
      if (wasDirty) widget.onDirtyChanged?.call(false);
    } catch (failure) {
      if (mounted) setState(() => _failure = '保存失败：${teamFailure(failure, '保存')}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final error = _error;
    final status = _saving
        ? ('正在保存…', c.mutedFg)
        : _failure != null
        ? (_failure!, c.destructive)
        : error != null
        ? (error, c.destructive)
        : _saved != null && _saved == _text.text.trim() && _unchanged
        ? ('已保存', c.success)
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        // 欄位自成一個語意節點（同角色說明的欄位）：不包起來時，網頁版的讀屏把整張「成员信息」卡（標題、「保存名称」
        // 按鈕與下面的資訊列）併進這個輸入框，按鈕點不到。
        Semantics(
          container: true,
          child: LabeledField(
            key: const ValueKey('member-name-field'),
            label: '名称',
            controller: _text,
            placeholder: '例如：前端开发',
            onSubmitted: (_) => unawaited(_save()),
          ),
        ),
        Row(
          spacing: 8 * k,
          children: [
            Expanded(
              child: status == null
                  ? const SizedBox.shrink()
                  : Text(
                      status.$1,
                      key: const ValueKey('member-name-status'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.4, height: 16.5, color: status.$2),
                    ),
            ),
            TapButton(
              label: '保存名称',
              primary: true,
              small: true,
              busy: _saving,
              onPressed: _saving || _unchanged || error != null ? null : () => unawaited(_save()),
            ),
          ],
        ),
      ],
    );
  }
}
