// 角色詳情底部的「工作评价」與「反思记录」：
// - 顯示最新一則評價（分數、均分與次數、時間、評價來源與評語），其餘收成「历史评价（N）」分頁（每頁 5 則）。
// - 統籌席位（原統籌、當值或已卸任臨時統籌）依能力旗標顯示獨立歸檔的成員評價，不顯示「请求评价」按鈕。
// - 具備 `teamReviewInterviews` 能力且已有評價時，提供「发起反思访谈」（預設勾選最新一則，可多選歷史評價與選填追問）
//   與「反思记录」（Markdown 渲染反思結論，並提供「进入会话继续追问」直接跳轉該角色會話）。
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../logic/team.dart';
import '../../logic/team_member_detail.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show Disclosure, cssPx;
import '../../ui/markdown.dart';
import '../session/addon_field.dart' show AddonField, FieldAddons;
import 'team_tap.dart';

class TeamMemberReviews extends StatefulWidget {
  const TeamMemberReviews({
    super.key,
    required this.member,
    required this.reviews,
    required this.loading,
    required this.error,
    required this.pending,
    required this.requesting,
    required this.onRetry,
    this.onRequest,
    this.seatKey,
    this.isLeaderSeat = false,
    this.teamArchived = false,
    this.interviews,
    this.canInterview = false,
    this.interviewDisabledReason,
    this.requestingInterview = false,
    this.onStartInterview,
    this.onOpenSession,
    this.fieldAddons,
  });

  final TeamMember member;

  /// 讀到的歷次評價（新的在前）；還沒讀到時是 null。
  final List<TeamMemberReview>? reviews;

  /// 讀到的反思訪談紀錄（新的在前）；還沒讀到或舊後端時是 null。
  final List<TeamReviewInterview>? interviews;
  final bool loading;
  final String? error;

  /// 正在等待評價回覆（一般成員等待統籌評價，統籌席位等待成員評價）。
  final bool pending;

  /// 正在送出評價請求。
  final bool requesting;
  final Future<void> Function()? onRequest;
  final VoidCallback onRetry;

  /// 跨喚醒換號穩定的席位複合鍵（避免原統籌與各任臨時統籌 `sortOrder` 皆為 0 時切換不重置狀態）。
  final String? seatKey;

  /// 是否為統籌席位（原統籌、當值或已卸任臨時統籌）。
  final bool isLeaderSeat;

  /// 團隊已歸檔時隱藏發起訪談操作，僅保留檢視既有評價與反思紀錄。
  final bool teamArchived;

  /// 後端宣告 `capabilities.teamReviewInterviews == true`。
  final bool canInterview;

  /// 目前禁止發起反思訪談的原因（例如原統籌休假中或交接中）；為 null 時允許發起。
  final String? interviewDisabledReason;

  /// 外部控制器正在送出反思訪談請求。
  final bool requestingInterview;

  /// 送出反思訪談（失敗時丟出例外，由本元件就地顯示後端錯誤訊息）。
  final Future<TeamReviewInterview?> Function(List<String> reviewIds, String? question)? onStartInterview;

  /// 點擊「进入会话继续追问」時跳轉至該角色會話。
  final ValueChanged<String>? onOpenSession;

  /// 反思訪談補充追問的輸入插件（語言轉換）。
  final FieldAddons? fieldAddons;

  @override
  State<TeamMemberReviews> createState() => _TeamMemberReviewsState();
}

class _TeamMemberReviewsState extends State<TeamMemberReviews> {
  var _open = false;
  var _interviewsHistoryOpen = false;
  var _page = 0;
  var _interviewOpen = false;
  final _selectedReviewIds = <String>{};
  final _questionController = TextEditingController();
  var _submittingInterview = false;
  String? _interviewError;

  @override
  void dispose() {
    _questionController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant TeamMemberReviews old) {
    super.didUpdateWidget(old);
    final oldKey = old.seatKey ?? teamMemberSeatKey(old.member);
    final nextKey = widget.seatKey ?? teamMemberSeatKey(widget.member);
    final switched = oldKey != nextKey;
    if (switched) {
      _open = false;
      _interviewsHistoryOpen = false;
      _page = 0;
      _interviewOpen = false;
      _selectedReviewIds.clear();
      _questionController.clear();
      _interviewError = null;
    } else {
      if (old.member.reviewCount != widget.member.reviewCount) {
        // 推送進來新的評價：歷史整個往後移一則，回到第 1 頁。
        _page = 0;
      }
      if (_interviewOpen && widget.reviews != null) {
        final hadSelection = _selectedReviewIds.isNotEmpty;
        final validIds = {for (final r in widget.reviews!) r.id};
        _selectedReviewIds.removeWhere((id) => !validIds.contains(id));
        if ((old.reviews == null || hadSelection) && _selectedReviewIds.isEmpty && widget.reviews!.isNotEmpty) {
          _selectedReviewIds.add(widget.reviews!.first.id);
        }
      }
      if (widget.interviewDisabledReason != null && _interviewOpen) {
        _interviewOpen = false;
        _interviewError = null;
      }
    }
  }

  void _openInterviewPanel() {
    if (widget.interviewDisabledReason != null) return;
    setState(() {
      _interviewOpen = true;
      _interviewError = null;
      _selectedReviewIds.clear();
      final reviews = widget.reviews;
      if (reviews != null && reviews.isNotEmpty) {
        _selectedReviewIds.add(reviews.first.id);
      }
    });
  }

  void _closeInterviewPanel() {
    setState(() {
      _interviewOpen = false;
      _interviewError = null;
    });
  }

  void _toggleReviewSelection(String reviewId) {
    setState(() {
      if (_selectedReviewIds.contains(reviewId)) {
        _selectedReviewIds.remove(reviewId);
      } else {
        _selectedReviewIds.add(reviewId);
      }
      if (_selectedReviewIds.isNotEmpty) {
        _interviewError = null;
      }
    });
  }

  Future<void> _submitInterview() async {
    final submit = widget.onStartInterview;
    if (submit == null || _submittingInterview || widget.requestingInterview) return;
    final reviews = widget.reviews ?? const <TeamMemberReview>[];
    final orderedIds = [
      for (final review in reviews)
        if (_selectedReviewIds.contains(review.id)) review.id,
    ];
    if (orderedIds.isEmpty) {
      setState(() => _interviewError = '请至少选择 1 则评价');
      return;
    }
    setState(() {
      _submittingInterview = true;
      _interviewError = null;
    });
    try {
      // 補充追問保存原文；送達目標成員時由後端依該成員 CLI 設定轉換。
      final trimmed = _questionController.text.trim();
      final created = await submit(orderedIds, trimmed.isEmpty ? null : trimmed);
      if (!mounted) return;
      if (created != null) {
        _questionController.clear();
        setState(() {
          _interviewOpen = false;
          _selectedReviewIds.clear();
          _interviewError = null;
        });
      }
    } catch (failure) {
      if (mounted) {
        setState(() => _interviewError = teamFailure(failure, '发起反思访谈'));
      }
    } finally {
      if (mounted) setState(() => _submittingInterview = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final member = widget.member;
    final reviews = widget.reviews ?? const <TeamMemberReview>[];
    final interviews = widget.interviews ?? const <TeamReviewInterview>[];
    final split = teamReviewSplit(reviews);
    // 讀到清單之前，最新一則照成員摘要的（含分數、評語、時間與可選評價來源）。
    final ({int score, String comment, int createdAt, String? reviewerName})? latest = switch ((
      split.latest,
      member.latestReview,
    )) {
      (final review?, _) => (
        score: review.score,
        comment: review.comment,
        createdAt: review.createdAt,
        reviewerName: review.reviewerName,
      ),
      (null, final summary?) => (
        score: summary.score,
        comment: summary.comment,
        createdAt: summary.createdAt,
        reviewerName: summary.reviewerName,
      ),
      _ => null,
    };
    final history = split.history;
    final pages = teamReviewPageCount(history.length);
    final page = pages == 0 ? 0 : _page.clamp(0, pages - 1);
    final hasAnyReview = latest != null || reviews.isNotEmpty || member.reviewCount > 0;
    final showInterviewEntry =
        widget.canInterview && !widget.teamArchived && hasAnyReview && widget.onStartInterview != null;
    final interviewBusy = _submittingInterview || widget.requestingInterview;
    final interviewDisabled = widget.interviewDisabledReason != null;

    Widget reviewSourceLine(String? reviewerName) {
      final name = reviewerName?.trim();
      if (!widget.isLeaderSeat || name == null || name.isEmpty) return const SizedBox.shrink();
      return Text('来自 $name', style: TapText.sans(11.0, height: 15.5, color: c.mutedFg));
    }

    Widget item(TeamMemberReview review) => Container(
      padding: EdgeInsets.all(8 * k),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              Text(
                formatReviewScore(review.score),
                style: TapText.mono(11.6, height: 16.0, weight: FontWeight.w600, color: c.fg),
              ),
              Expanded(
                child: Text(
                  formatReviewTime(review.createdAt),
                  textAlign: TextAlign.right,
                  style: TapText.mono(10.5, height: 15.0, color: c.mutedFg),
                ),
              ),
            ],
          ),
          if (widget.isLeaderSeat && (review.reviewerName?.trim().isNotEmpty ?? false))
            reviewSourceLine(review.reviewerName),
          if (review.comment.trim().isNotEmpty)
            Text(review.comment, style: TapText.sans(11.6, height: 17.0, color: c.fg2)),
        ],
      ),
    );

    Widget interviewOption(TeamMemberReview review) {
      final checked = _selectedReviewIds.contains(review.id);
      final source = widget.isLeaderSeat && (review.reviewerName?.trim().isNotEmpty ?? false)
          ? ' · 来自 ${review.reviewerName!.trim()}'
          : '';
      final time = formatReviewTime(review.createdAt);
      final header = [formatReviewScore(review.score), if (time.isNotEmpty) time].join(' · ') + source;
      return TeamTap(
        key: ValueKey('interview-review-option:${review.id}'),
        label: '${checked ? '取消选择' : '选择'}评价 $header',
        selected: checked,
        radius: TapSizes.radiusSm * k,
        onTap: interviewBusy ? null : () => _toggleReviewSelection(review.id),
        child: Container(
          padding: EdgeInsets.all(8 * k),
          decoration: BoxDecoration(
            color: checked ? c.brand.withValues(alpha: 0.08) : c.bg,
            border: Border.all(color: checked ? c.brand.withValues(alpha: 0.5) : c.border, width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 1 * k),
                child: TapCheckBox(checked: checked, size: 15),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2 * k,
                  children: [
                    Text(
                      header,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.2, height: 16.0, weight: FontWeight.w600, color: c.fg),
                    ),
                    if (review.comment.trim().isNotEmpty)
                      Text(
                        review.comment.trim(),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.2, height: 16.0, color: c.mutedFg),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    Widget interviewCard(TeamReviewInterview interview) {
      final replied = interview.isReplied;
      final statusColor = replied ? c.success : c.warning;
      final time = formatReviewTime(interview.repliedAt ?? interview.createdAt);
      final scoresText = interviewRelatedScoresText(interview, reviews);
      final question = interview.question?.trim();
      final replyText = interview.replyText?.trim();
      final targetSid = (member.sessionId.isNotEmpty && !member.sessionId.startsWith('pending:'))
          ? member.sessionId
          : interview.targetSessionId;
      return Container(
        key: ValueKey('review-interview:${interview.id}'),
        padding: EdgeInsets.all(8 * k),
        decoration: BoxDecoration(
          color: c.bg,
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6 * k,
          children: [
            Row(
              spacing: 8 * k,
              children: [
                Container(
                  padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
                  decoration: BoxDecoration(
                    color: statusColor.withValues(alpha: 0.12),
                    border: Border.all(color: statusColor.withValues(alpha: 0.35), width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  ),
                  child: Text(
                    replied ? '已回复' : '等待反思回复',
                    style: TapText.sans(10.6, height: 14.5, weight: FontWeight.w600, color: statusColor),
                  ),
                ),
                Expanded(
                  child: Text(
                    time,
                    textAlign: TextAlign.right,
                    style: TapText.mono(10.4, height: 15.0, color: c.mutedFg),
                  ),
                ),
              ],
            ),
            if (scoresText != null) Text(scoresText, style: TapText.sans(11.0, height: 15.5, color: c.mutedFg)),
            if (question != null && question.isNotEmpty)
              Text('追问：$question', style: TapText.sans(11.4, height: 16.5, color: c.fg2)),
            if (replied && replyText != null && replyText.isNotEmpty)
              Container(
                key: ValueKey('review-interview-reply:${interview.id}'),
                padding: EdgeInsets.all(8 * k),
                decoration: BoxDecoration(
                  color: c.surface,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                // 阻斷外層捲動選取容器，內層自帶 SelectionArea 確保桌面與手機皆可準確選取複製反思結論。
                child: SelectionContainer.disabled(
                  child: SelectionArea(
                    child: MarkdownView(
                      replyText,
                      fontSize: 11.8,
                      lineHeight: 1.55,
                      compact: true,
                      codeBlockTools: true,
                    ),
                  ),
                ),
              ),
            if (widget.onOpenSession != null && targetSid.isNotEmpty && !targetSid.startsWith('pending:'))
              Align(
                alignment: Alignment.centerLeft,
                child: TapButton(
                  key: ValueKey('review-interview-open-session:${interview.id}'),
                  label: '进入会话继续追问',
                  small: true,
                  onPressed: () => widget.onOpenSession!(targetSid),
                ),
              ),
          ],
        ),
      );
    }

    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        key: const ValueKey('member-reviews'),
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
                    '工作评价',
                    style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w600, color: c.mutedFg),
                  ),
                ),
                if (widget.onRequest case final request?)
                  TapButton(
                    label: '请求评价',
                    small: true,
                    busy: widget.requesting,
                    onPressed: widget.requesting ? null : () => unawaited(request()),
                  ),
              ],
            ),
            if (widget.pending)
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
                        widget.isLeaderSeat ? '等待成员评价' : '等待统筹评价',
                        style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w500, color: c.warning),
                      ),
                    ),
                  ],
                ),
              ),
            if (latest != null) ...[
              Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                spacing: 8 * k,
                children: [
                  Text(
                    formatReviewScore(latest.score),
                    style: TapText.mono(17.0, height: 22.0, weight: FontWeight.w600, color: c.fg),
                  ),
                  Expanded(
                    child: Text(
                      [
                        if (member.averageScore case final avg?) '均分 ${formatReviewAverage(avg)}',
                        if (member.reviewCount > 0) '共 ${member.reviewCount} 次',
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.4, height: 16.0, color: c.mutedFg),
                    ),
                  ),
                  if (formatReviewTime(latest.createdAt) case final t when t.isNotEmpty)
                    Text(t, style: TapText.mono(10.6, height: 15.0, color: c.mutedFg)),
                ],
              ),
              if (widget.isLeaderSeat && (latest.reviewerName?.trim().isNotEmpty ?? false))
                reviewSourceLine(latest.reviewerName),
              if (latest.comment.trim().isNotEmpty)
                Text(latest.comment, style: TapText.sans(12.0, height: 18.0, color: c.fg)),
            ] else if (!widget.loading)
              Text('暂无评价记录', style: TapText.sans(11.6, height: 17.0, color: c.mutedFg)),
            if (widget.loading && widget.reviews == null)
              Text('正在加载评价记录…', style: TapText.sans(11.2, height: 16.5, color: c.mutedFg)),
            if (widget.error case final error?)
              Row(
                spacing: 8 * k,
                children: [
                  Expanded(
                    child: Text(error, style: TapText.sans(11.2, height: 16.5, color: c.destructive)),
                  ),
                  TapButton(label: '重试', small: true, onPressed: widget.onRetry),
                ],
              ),
            // 評價後的反思訪談入口與就地展開面板。
            if (showInterviewEntry) ...[
              if (!_interviewOpen)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 6 * k,
                  children: [
                    TapButton(
                      key: const ValueKey('member-review-interview-toggle'),
                      label: '发起反思访谈',
                      small: true,
                      busy: interviewBusy,
                      onPressed: interviewDisabled || interviewBusy ? null : _openInterviewPanel,
                    ),
                    if (widget.interviewDisabledReason case final reason?)
                      Text(
                        reason,
                        key: const ValueKey('member-review-interview-disabled'),
                        style: TapText.sans(11.2, height: 16.0, color: c.warning),
                      ),
                  ],
                )
              else
                Container(
                  key: const ValueKey('member-review-interview-panel'),
                  padding: EdgeInsets.all(9 * k),
                  decoration: BoxDecoration(
                    color: c.bg,
                    border: Border.all(color: c.border, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 8 * k,
                    children: [
                      Text(
                        '选择用于反思的评价（默认已选最新一则）',
                        style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w600, color: c.fg),
                      ),
                      if (widget.reviews == null && widget.loading)
                        Text('正在加载评价记录…', style: TapText.sans(11.2, height: 16.0, color: c.mutedFg))
                      else if (reviews.isEmpty)
                        Text('暂无可供选择的评价', style: TapText.sans(11.2, height: 16.0, color: c.mutedFg))
                      else
                        ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: 200 * k),
                          child: SingleChildScrollView(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 6 * k,
                              children: [for (final review in reviews) interviewOption(review)],
                            ),
                          ),
                        ),
                      Column(
                        key: const ValueKey('member-review-interview-question'),
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 5 * k,
                        children: [
                          ExcludeSemantics(
                            child: Text(
                              '补充追问（选填）',
                              style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w500, color: c.fg2),
                            ),
                          ),
                          Semantics(
                            container: true,
                            child: AddonField(
                              controller: _questionController,
                              label: '补充追问（选填）',
                              placeholder: '例如：请结合评价说明后续的具体改进做法',
                              addons: widget.fieldAddons,
                              minHeight: 72 * k,
                              maxLength: 10000,
                            ),
                          ),
                        ],
                      ),
                      if (_interviewError case final err?)
                        Text(
                          err,
                          key: const ValueKey('member-review-interview-error'),
                          style: TapText.sans(11.2, height: 16.0, color: c.destructive),
                        ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        spacing: 8 * k,
                        children: [
                          TapButton(label: '取消', small: true, onPressed: interviewBusy ? null : _closeInterviewPanel),
                          TapButton(
                            key: const ValueKey('member-review-interview-submit'),
                            label: interviewBusy ? '正在发送…' : '发送反思访谈',
                            primary: true,
                            small: true,
                            busy: interviewBusy,
                            onPressed: interviewBusy || _selectedReviewIds.isEmpty
                                ? null
                                : () => unawaited(_submitInterview()),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
            ],
            // 歷史評價：收合，展開後分頁（最新一則不重複列在裡面）。
            if (history.isNotEmpty)
              Container(
                padding: EdgeInsets.only(top: 6 * k),
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(color: c.border, width: k),
                  ),
                ),
                child: Disclosure(
                  key: const ValueKey('member-review-history'),
                  summary: '历史评价（${history.length}）',
                  open: _open,
                  onToggle: () => setState(() => _open = !_open),
                  child: Padding(
                    padding: EdgeInsets.only(top: 6 * k),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 8 * k,
                      children: [
                        for (final review in teamReviewPage(history, page)) item(review),
                        if (pages > 1)
                          Row(
                            key: const ValueKey('member-review-pager'),
                            spacing: 8 * k,
                            children: [
                              TapButton(
                                label: '上一页',
                                small: true,
                                onPressed: page == 0 ? null : () => setState(() => _page = page - 1),
                              ),
                              Expanded(
                                child: Text(
                                  '第 ${page + 1} / $pages 页',
                                  textAlign: TextAlign.center,
                                  style: TapText.sans(11.2, height: 16.0, color: c.mutedFg),
                                ),
                              ),
                              TapButton(
                                label: '下一页',
                                small: true,
                                onPressed: page >= pages - 1 ? null : () => setState(() => _page = page + 1),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            // 反思紀錄（新的在前；預設僅展開最新 1 條，其餘收進「历史反思记录（N）」以防長文淹沒詳情頁）。
            if (widget.canInterview && interviews.isNotEmpty)
              Container(
                key: const ValueKey('member-review-interviews'),
                padding: EdgeInsets.only(top: 8 * k),
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(color: c.border, width: k),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 8 * k,
                  children: [
                    Text(
                      '反思记录（${interviews.length}）',
                      style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w600, color: c.mutedFg),
                    ),
                    interviewCard(interviews.first),
                    if (interviews.length > 1)
                      Disclosure(
                        key: const ValueKey('member-review-interviews-history'),
                        summary: '历史反思记录（${interviews.length - 1}）',
                        open: _interviewsHistoryOpen,
                        onToggle: () => setState(() => _interviewsHistoryOpen = !_interviewsHistoryOpen),
                        child: Padding(
                          padding: EdgeInsets.only(top: 6 * k),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 8 * k,
                            children: [for (final interview in interviews.skip(1)) interviewCard(interview)],
                          ),
                        ),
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
