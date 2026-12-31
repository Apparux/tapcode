part of 'team_flow_diagram.dart';

/// 右欄常駐（或窄視窗／手機端右推整頁）內容：
/// 1. 已選取步驟節點 → 步驟詳情（返回本需求摘要、階段與狀態、標題、成員與「打开会话 ↗」、目前動作、統籌派工說明、最近執行事件、已交付檔案差異；
///    資料為 null 或空陣列時整塊隱藏，返工審查只列最新一次完整原因、不重複前序退回）；
/// 2. 未選取節點且存在開放「方案確認」文件且切換在「正文」→ 安全的 Markdown 方案正文（右上角提供與頂欄同款的 `正文｜需求摘要` 切換條）；
/// 3. 未選取節點（預設）→ 本需求摘要（按由新到舊列出各步結果；不含「统筹关键结论」，不重複中間起點的需求原話）。
class _FlowRightInspectorPane extends StatelessWidget {
  const _FlowRightInspectorPane({
    required this.snapshot,
    required this.controller,
    this.teamSummary,
    this.scrollController,
    required this.inSheet,
    this.utcOffsetMinutes,
    this.onOpenSession,
    this.onOpenVerify,
  });

  final FlowDiagramSnapshot snapshot;
  final TeamFlowDiagramController controller;
  final TeamSummary? teamSummary;
  final ScrollController? scrollController;
  final bool inSheet;
  final int? utcOffsetMinutes;
  final ValueChanged<String>? onOpenSession;
  final ValueChanged<String>? onOpenVerify;

  FlowProjectedCard? _findProjectedCard(FlowDiagramSelected selected, String nodeId) {
    final blocks = projectFlowDiagramBlocks(
      selected,
      asOf: snapshot.asOf,
      prefixExpanded: true,
      expandedChainRoots: {for (final n in selected.nodes) n.id},
    );
    for (final b in blocks) {
      final cards = switch (b) {
        FlowFoldedPrefixBlock(:final cards) => cards,
        FlowRowBlock(:final cards) => cards,
      };
      for (final card in cards) {
        if (card.matchesSelection(nodeId)) return card;
        for (final tc in card.trailingChainCards) {
          if (tc.matchesSelection(nodeId)) return tc;
        }
        for (final pc in card.collapsedPriorCards) {
          if (pc.matchesSelection(nodeId)) return pc;
        }
      }
    }
    final raw = selected.nodeById[nodeId];
    return raw == null ? null : FlowProjectedCard(primary: raw, reworkRoundCount: raw.round ?? 1);
  }

  @override
  Widget build(BuildContext context) {
    final selected = snapshot.selected;
    if (selected == null) return const SizedBox.shrink();

    final selectedNodeId = controller.selectedNodeId;
    if (selectedNodeId != null) {
      final card = _findProjectedCard(selected, selectedNodeId);
      if (card != null) {
        return _StepDetailPane(
          snapshot: snapshot,
          selected: selected,
          card: card,
          selectedNodeId: selectedNodeId,
          teamSummary: teamSummary,
          scrollController: scrollController,
          inSheet: inSheet,
          utcOffsetMinutes: utcOffsetMinutes,
          onBackToSummary: () => controller.selectNode(null),
          onOpenSession: onOpenSession,
          onOpenVerify: onOpenVerify,
        );
      }
    }

    final planGate = selected.openPlanGate;
    final planDoc = planGate?.document;
    if (planDoc != null && controller.rightTab == FlowRightPaneTab.planDocument) {
      return _PlanDocumentPane(
        snapshot: snapshot,
        planGate: planGate!,
        document: planDoc,
        controller: controller,
        scrollController: scrollController,
        inSheet: inSheet,
        utcOffsetMinutes: utcOffsetMinutes,
      );
    }

    return _RequirementSummaryPane(
      snapshot: snapshot,
      selected: selected,
      hasPlanDocument: planDoc != null,
      controller: controller,
      scrollController: scrollController,
      inSheet: inSheet,
      utcOffsetMinutes: utcOffsetMinutes,
    );
  }
}

class _StepDetailPane extends StatefulWidget {
  const _StepDetailPane({
    required this.snapshot,
    required this.selected,
    required this.card,
    required this.selectedNodeId,
    this.teamSummary,
    this.scrollController,
    required this.inSheet,
    this.utcOffsetMinutes,
    required this.onBackToSummary,
    this.onOpenSession,
    this.onOpenVerify,
  });

  final FlowDiagramSnapshot snapshot;
  final FlowDiagramSelected selected;
  final FlowProjectedCard card;
  final String selectedNodeId;
  final TeamSummary? teamSummary;
  final ScrollController? scrollController;
  final bool inSheet;
  final int? utcOffsetMinutes;
  final VoidCallback onBackToSummary;
  final ValueChanged<String>? onOpenSession;
  final ValueChanged<String>? onOpenVerify;

  @override
  State<_StepDetailPane> createState() => _StepDetailPaneState();
}

class _StepDetailPaneState extends State<_StepDetailPane> {
  final _scroll = ScrollController();
  final _selectionFocus = FocusNode(debugLabel: 'flow-step-detail-selection', skipTraversal: true);
  var _instructionExpanded = false;
  var _resultExpanded = false;

  @override
  void didUpdateWidget(_StepDetailPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    final sameStep =
        oldWidget.snapshot.teamId == widget.snapshot.teamId &&
        oldWidget.selected.id == widget.selected.id &&
        oldWidget.selectedNodeId == widget.selectedNodeId;
    if (!sameStep) {
      _instructionExpanded = false;
      _resultExpanded = false;
      if (_scroll.hasClients) {
        _scroll.jumpTo(0);
      }
    }
  }

  @override
  void dispose() {
    _selectionFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = widget.snapshot;
    final selected = widget.selected;
    final card = widget.card;
    final selectedNodeId = widget.selectedNodeId;
    final teamSummary = widget.teamSummary;
    final inSheet = widget.inSheet;
    final utcOffsetMinutes = widget.utcOffsetMinutes;
    final onBackToSummary = widget.onBackToSummary;
    final onOpenSession = widget.onOpenSession;
    final onOpenVerify = widget.onOpenVerify;

    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final n = card.primary;
    final ownerId = card.displayOwnerId;
    final owner = ownerId != null ? snapshot.memberById[ownerId] : null;
    final model = resolveFlowNodeModel(card.pairedTask ?? n, owner);
    final detail = card.resolveDetail(selected.details, selectedNodeId: selectedNodeId);

    final isReworkReview = n.kind == 'review' && n.state == 'rework';
    final isRunning = n.isRunning;
    final isQueued = n.isQueued;
    final isQuota = n.isQuota;
    final elapsedMs = isQueued
        ? null
        : (card.cumulativeDurationMs ?? flowNodeElapsedMs(card.pairedTask ?? n, asOf: snapshot.asOf));
    final durText = elapsedMs != null ? formatFlowDuration(elapsedMs) : null;

    final String statusHeadline;
    final Color statusColor;
    if (isReworkReview) {
      final idxLabel = card.returnIndex != null ? '第 ${card.returnIndex} 次退回' : '审查退回';
      final must = n.counts?.must ?? 0;
      statusHeadline = [idxLabel, if (must > 0) '必改 $must 项'].join(' · ');
      statusColor = c.destructive;
    } else if (isQuota) {
      final reset = n.quota?.resetsAt != null
          ? '预计 ${formatFlowClock(n.quota!.resetsAt!, utcOffsetMinutes: utcOffsetMinutes)} 重置'
          : null;
      statusHeadline = ['额度已用尽', ?reset].join(' · ');
      statusColor = _quotaAccent(theme);
    } else if (isQueued) {
      statusHeadline = ['排队中', if (n.waitingForTask != null) '等待 ${n.waitingForTask} 完成'].join(' · ');
      statusColor = c.mutedFg;
    } else if (isRunning) {
      statusHeadline = ['● 进行中', ?durText].join(' · ');
      statusColor = c.brand;
    } else if (n.isCompletedCleanly) {
      statusHeadline = ['✓ 已完成', ?durText].join(' · ');
      statusColor = c.success;
    } else if (n.state == 'failed') {
      statusHeadline = ['✕ 未通过', ?durText].join(' · ');
      statusColor = c.destructive;
    } else {
      statusHeadline = [n.state, ?durText].join(' · ');
      statusColor = c.mutedFg;
    }

    final rawInstruction = detail?.instruction ?? (isReworkReview ? n.reason : null);
    final instructionText = (rawInstruction != null && rawInstruction.trim().isNotEmpty) ? rawInstruction : null;
    final rawResult = n.result;
    final resultText = (rawResult != null && rawResult.trim().isNotEmpty && rawResult != instructionText)
        ? rawResult
        : null;
    final currentAction = detail?.currentAction;
    final events = detail?.events ?? const <FlowDiagramEvent>[];
    final files = detail?.files ?? const <FlowDiagramFileChange>[];

    final canOpenOwnerSession =
        onOpenSession != null && ownerId != null && ownerId.isNotEmpty && !ownerId.startsWith('pending:');

    final primaryCode = card.displayTaskCode;
    final pairedReviewCode = card.pairedReviewTaskCode;
    final reviewedCode = (!card.isSynthesizedReview && card.reviewedTaskCode != primaryCode)
        ? card.reviewedTaskCode
        : null;
    final priorCodes = card.priorTaskCodes;

    final codeNotes = <String>[
      if (pairedReviewCode != null) '审查任务 $pairedReviewCode',
      if (reviewedCode != null) '审查 $reviewedCode',
      if (priorCodes.isNotEmpty) '前序 ${priorCodes.join('、')}',
    ];

    final headerBlock = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: card.displayTitle,
                style: TapText.sans(14.5, weight: FontWeight.w700, color: c.fg),
              ),
              if (primaryCode != null) ...[
                const TextSpan(text: '  '),
                TextSpan(
                  text: primaryCode,
                  style: TapText.mono(
                    12.8,
                    weight: FontWeight.w600,
                    color: c.mutedFg,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ],
            ],
          ),
        ),
        if (codeNotes.isNotEmpty) ...[
          SizedBox(height: 3 * k),
          Text(
            codeNotes.join(' · '),
            key: const ValueKey('flow-detail-code-notes'),
            style: TapText.mono(11.3, color: c.mutedFg).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ],
      ],
    );

    final listBody = ListView(
      controller: _scroll,
      padding: EdgeInsets.all(14 * k),
      children: [
        Wrap(
          spacing: 6 * k,
          runSpacing: 4 * k,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Container(
              padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
              decoration: BoxDecoration(
                color: mix(statusColor, theme.dark ? 0.16 : 0.10, c.panelBg, space: MixSpace.srgb),
                borderRadius: BorderRadius.circular(4 * k),
              ),
              child: Text(
                flowStageLabel(card.displayStage),
                style: TapText.sans(10.8, weight: FontWeight.w600, color: statusColor),
              ),
            ),
            Text(
              statusHeadline,
              style: TapText.sans(11.6, weight: FontWeight.w600, color: statusColor),
            ),
          ],
        ),
        SizedBox(height: 6 * k),
        SelectionContainer.maybeOf(context) != null
            ? headerBlock
            : SelectionArea(focusNode: _selectionFocus, child: headerBlock),
        if (owner != null) ...[
          SizedBox(height: 6 * k),
          Row(
            spacing: 5 * k,
            children: [
              MemberColorDot(
                size: 7 * k,
                isLeader: _isDiagramMemberLeader(snapshot, ownerId, teamSummary: teamSummary),
                color: _resolveDiagramMemberColor(theme, snapshot, ownerId, teamSummary: teamSummary),
              ),
              Expanded(
                child: _MemberAgentModelText(
                  ownerName: owner.name,
                  agentLabel: flowAgentDisplayName(owner.agent),
                  model: model,
                  style: TapText.sans(11.6, color: c.fg2),
                  includeSemantics: true,
                ),
              ),
              if (canOpenOwnerSession)
                SelectionContainer.disabled(
                  child: _InlineLinkButton(
                    key: const ValueKey('flow-detail-open-session'),
                    label: '打开会话 ↗',
                    onTap: () => onOpenSession(ownerId),
                  ),
                ),
            ],
          ),
        ],
        if (currentAction != null) ...[
          SizedBox(height: 14 * k),
          Text(
            '当前动作',
            style: TapText.sans(11.4, weight: FontWeight.w600, color: c.mutedFg),
          ),
          SizedBox(height: 5 * k),
          Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
            decoration: BoxDecoration(
              color: mix(c.brand, theme.dark ? 0.12 : 0.06, c.panelBg, space: MixSpace.srgb),
              border: Border.all(
                color: mix(c.brand, 0.28, c.border, space: MixSpace.srgb),
                width: k,
              ),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Text(
              '› $currentAction',
              style: TapText.mono(11.6, height: 17.0, weight: FontWeight.w600, color: c.brand),
            ),
          ),
        ],
        if (instructionText != null)
          _CollapsibleStepMarkdownSection(
            key: ValueKey('flow-detail-md:${selected.id}:$selectedNodeId:instruction'),
            sectionId: 'instruction',
            title: isReworkReview ? '审查说明' : '统筹派工说明',
            trailingClock: (!isQueued && n.startedAt != null)
                ? formatFlowClock(n.startedAt!, utcOffsetMinutes: utcOffsetMinutes)
                : null,
            markdown: instructionText,
            expanded: _instructionExpanded,
            onChanged: (next) => setState(() => _instructionExpanded = next),
          ),
        if (resultText != null)
          _CollapsibleStepMarkdownSection(
            key: ValueKey('flow-detail-md:${selected.id}:$selectedNodeId:result'),
            sectionId: 'result',
            title: '交付结果',
            markdown: resultText,
            expanded: _resultExpanded,
            onChanged: (next) => setState(() => _resultExpanded = next),
          ),
        if (events.isNotEmpty) ...[
          SizedBox(height: 14 * k),
          Text(
            '执行过程（${events.length}）',
            style: TapText.sans(11.4, weight: FontWeight.w600, color: c.mutedFg),
          ),
          SizedBox(height: 6 * k),
          Container(
            padding: EdgeInsets.all(10 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                for (final ev in events)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 8 * k,
                    children: [
                      if (ev.at > 0)
                        Text(
                          formatFlowClock(ev.at, utcOffsetMinutes: utcOffsetMinutes),
                          style: TapText.mono(11.0, height: 17.0, color: c.mutedFg),
                        ),
                      Expanded(
                        child: Text(
                          cleanFlowInlineText(ev.text),
                          style: TapText.sans(11.8, height: 17.0, color: c.fg2),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ],
        if (files.isNotEmpty) ...[
          SizedBox(height: 14 * k),
          () {
            final totalAdd = files.fold<int>(0, (s, f) => s + f.added);
            final totalRem = files.fold<int>(0, (s, f) => s + f.removed);
            return Row(
              children: [
                Expanded(
                  child: Text(
                    '已交付改动（${files.length}）',
                    style: TapText.sans(11.4, weight: FontWeight.w600, color: c.mutedFg),
                  ),
                ),
                RichText(
                  text: TextSpan(
                    style: TapText.mono(11.0, weight: FontWeight.w600),
                    children: [
                      TextSpan(
                        text: '+$totalAdd',
                        style: TextStyle(color: c.success),
                      ),
                      TextSpan(
                        text: ' −$totalRem',
                        style: TextStyle(color: c.destructive),
                      ),
                    ],
                  ),
                ),
              ],
            );
          }(),
          SizedBox(height: 6 * k),
          Container(
            padding: EdgeInsets.all(10 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                for (final f in files)
                  Row(
                    spacing: 8 * k,
                    children: [
                      Expanded(
                        child: Text(
                          f.path,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.mono(11.4, color: c.fg),
                        ),
                      ),
                      RichText(
                        text: TextSpan(
                          style: TapText.mono(11.0, weight: FontWeight.w600),
                          children: [
                            TextSpan(
                              text: '+${f.added}',
                              style: TextStyle(color: c.success),
                            ),
                            TextSpan(
                              text: ' −${f.removed}',
                              style: TextStyle(color: c.destructive),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ],
        if (n.kind == 'verify' && n.jobId != null && onOpenVerify != null) ...[
          SizedBox(height: 14 * k),
          Align(
            alignment: Alignment.centerLeft,
            child: SelectionContainer.disabled(
              child: TapButton(label: '查看验证日志', small: true, onPressed: () => onOpenVerify(n.jobId!)),
            ),
          ),
        ],
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!inSheet)
          Container(
            padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 9 * k),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: c.border, width: k),
              ),
            ),
            child: Row(
              children: [
                _InlineLinkButton(
                  key: const ValueKey('flow-detail-back-summary'),
                  label: '‹ 返回本需求摘要',
                  onTap: onBackToSummary,
                ),
                const Spacer(),
                Text(['步骤详情', ?primaryCode].join(' · '), style: TapText.sans(11.4, color: c.mutedFg)),
              ],
            ),
          ),
        Expanded(child: listBody),
      ],
    );
  }
}

class _PlanDocumentPane extends StatelessWidget {
  const _PlanDocumentPane({
    required this.snapshot,
    required this.planGate,
    required this.document,
    required this.controller,
    this.scrollController,
    required this.inSheet,
    this.utcOffsetMinutes,
  });

  final FlowDiagramSnapshot snapshot;
  final FlowDiagramNode planGate;
  final FlowPlanDocument document;
  final TeamFlowDiagramController controller;
  final ScrollController? scrollController;
  final bool inSheet;
  final int? utcOffsetMinutes;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final updatedClock = planGate.startedAt != null
        ? '${formatFlowClock(planGate.startedAt!, utcOffsetMinutes: utcOffsetMinutes)} 提交'
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: EdgeInsets.fromLTRB(12 * k, 8 * k, 12 * k, 8 * k),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: c.border, width: k),
            ),
          ),
          child: Row(
            spacing: 8 * k,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 1.5 * k,
                  children: [
                    Text(
                      '方案正文',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(12.4, weight: FontWeight.w700, color: c.fg),
                    ),
                    Text(
                      [if (document.name.isNotEmpty) document.name, ?updatedClock].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(10.8, color: c.mutedFg),
                    ),
                  ],
                ),
              ),
              if (!inSheet)
                SegmentedSwitch<FlowRightPaneTab>(
                  compact: true,
                  semanticsLabel: '方案与摘要切换',
                  value: controller.rightTab,
                  onChanged: controller.setRightTab,
                  items: const [
                    SegmentedSwitchItem(
                      value: FlowRightPaneTab.planDocument,
                      label: '正文',
                      itemKey: ValueKey('flow-right-tab:plan'),
                    ),
                    SegmentedSwitchItem(
                      value: FlowRightPaneTab.summary,
                      label: '需求摘要',
                      itemKey: ValueKey('flow-right-tab:summary'),
                    ),
                  ],
                ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            controller: scrollController,
            padding: EdgeInsets.all(14 * k),
            child: _SafePlanMarkdownBody(markdown: document.markdown),
          ),
        ),
      ],
    );
  }
}

Widget? _suppressStepDetailImage(String src, String alt, Widget missing) => null;

/// 步驟詳情的派工說明、審查說明與交付結果 Markdown 區塊：
/// - 經共用的 [preserveMarkdownSingleNewlines] 保留段落內單一換行，不改動表格、清單與程式碼區塊；
/// - 依實際排版高度判斷：超過約 8 行時預設收合至第 6 行底緣（不切半行字、無漸層與陰影），底部顯示「展开全文」；
///   未超過時完整顯示且不出現展開／收起按鈕；
/// - 展開後於標題列右側與內容底部同時提供「收起」，按底部「收起」後將視口錨定回本區塊標題；
/// - 手機端按鈕高度不少於 44，桌面端支援鍵盤焦點與讀屏標籤；點按內文不觸發展開，收合與展開狀態皆可選取與複製文字。
class _CollapsibleStepMarkdownSection extends StatefulWidget {
  const _CollapsibleStepMarkdownSection({
    super.key,
    required this.sectionId,
    required this.title,
    this.trailingClock,
    required this.markdown,
    required this.expanded,
    required this.onChanged,
  });

  final String sectionId;
  final String title;
  final String? trailingClock;
  final String markdown;
  final bool expanded;
  final ValueChanged<bool> onChanged;

  @override
  State<_CollapsibleStepMarkdownSection> createState() => _CollapsibleStepMarkdownSectionState();
}

class _CollapsibleStepMarkdownSectionState extends State<_CollapsibleStepMarkdownSection> {
  static const double _kFontSize = 12.2;
  static const double _kLineHeightPx = 18.0;

  final _headerKey = GlobalKey();
  final _topCollapseHitKey = GlobalKey();
  late final _focus = FocusNode(debugLabel: 'flow-step-detail-selection:${widget.sectionId}', skipTraversal: true);
  late String _raw = widget.markdown;
  late String _formatted = preserveMarkdownSingleNewlines(_raw);
  var _overflow = false;

  @override
  void didUpdateWidget(_CollapsibleStepMarkdownSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.markdown != _raw) {
      _raw = widget.markdown;
      _formatted = preserveMarkdownSingleNewlines(_raw);
    }
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _onOverflowChanged(bool overflow) {
    if (mounted && overflow != _overflow) {
      setState(() => _overflow = overflow);
    }
  }

  void _collapseFromBottom() {
    final headerCtx = _headerKey.currentContext;
    final scrollableState = headerCtx == null ? null : Scrollable.maybeOf(headerCtx);
    final position = scrollableState?.position;
    final headerObj = headerCtx?.findRenderObject();
    final scrollObj = scrollableState?.context.findRenderObject();
    if (position != null &&
        headerObj is RenderBox &&
        scrollObj is RenderBox &&
        headerObj.hasSize &&
        scrollObj.hasSize) {
      final k = cssPx(context);
      final headerTopInViewport = headerObj.localToGlobal(Offset.zero, ancestor: scrollObj).dy;
      if (headerTopInViewport < 12 * k || headerTopInViewport > scrollObj.size.height * 0.55) {
        final target = (position.pixels + headerTopInViewport - 12 * k).clamp(0.0, position.maxScrollExtent);
        position.jumpTo(target);
      }
    }
    widget.onChanged(false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _headerKey.currentContext;
      if (ctx == null) return;
      final sc = Scrollable.maybeOf(ctx);
      final hObj = ctx.findRenderObject();
      final sObj = sc?.context.findRenderObject();
      if (sc == null || hObj is! RenderBox || sObj is! RenderBox || !hObj.hasSize || !sObj.hasSize) return;
      final top = hObj.localToGlobal(Offset.zero, ancestor: sObj).dy;
      if (top < 0 || top > sObj.size.height - 48) {
        Scrollable.ensureVisible(ctx, alignment: 0.02, duration: Duration.zero);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lineExtent = MediaQuery.textScalerOf(context).scale(_kFontSize) * (_kLineHeightPx / _kFontSize);
    final showButtons = _overflow;
    final isExpanded = widget.expanded;

    final mdView = MarkdownView(
      _formatted,
      fontSize: _kFontSize,
      lineHeight: _kLineHeightPx / _kFontSize,
      compact: true,
      compactHeadings: true,
      color: c.fg,
      richPreview: false,
      image: _suppressStepDetailImage,
      richImage: null,
      onFile: null,
      onFileAt: null,
      onLink: (href) {
        if (externalUri(href) != null) unawaited(openUrl(context, href));
      },
      codeBlockTools: false,
      horizontalScrollCodeBlocks: true,
      live: false,
      shrinkWrap: false,
    );

    final collapsibleBody = MarkdownCollapsibleRegion(
      open: isExpanded,
      visibleLines: 6,
      collapseThresholdLines: 8,
      lineHeight: lineExtent,
      onOverflowChanged: _onOverflowChanged,
      child: mdView,
    );

    final selectableBody = SelectionContainer.maybeOf(context) != null
        ? collapsibleBody
        : SelectionArea(focusNode: _focus, child: collapsibleBody);

    final touch = UiScale.touchOf(context);

    return _HeaderPriorityHitBox(
      enabled: touch && showButtons && isExpanded,
      targetKey: _topCollapseHitKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(height: 14 * k),
          Row(
            key: _headerKey,
            children: [
              Expanded(
                child: Text(
                  widget.title,
                  key: ValueKey('flow-detail-section-header:${widget.sectionId}'),
                  style: TapText.sans(11.4, weight: FontWeight.w600, color: c.mutedFg),
                ),
              ),
              if (widget.trailingClock != null)
                Text(widget.trailingClock!, style: TapText.mono(11.0, color: c.mutedFg)),
              if (showButtons && isExpanded) ...[
                if (widget.trailingClock != null) SizedBox(width: 8 * k),
                KeyedSubtree(
                  key: _topCollapseHitKey,
                  child: _StepMarkdownHeaderCollapseButton(
                    key: ValueKey('flow-detail-collapse-top:${widget.sectionId}'),
                    semanticsLabel: '收起，${widget.title}',
                    onTap: () => widget.onChanged(false),
                  ),
                ),
              ],
            ],
          ),
          SizedBox(height: 5 * k),
          Container(
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(math.max(0.0, TapSizes.radiusSm * k - k)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(10 * k, 10 * k, 10 * k, (showButtons ? 8 : 10) * k),
                    child: selectableBody,
                  ),
                  if (showButtons)
                    SelectionContainer.disabled(
                      child: _StepMarkdownBottomToggleBar(
                        key: ValueKey('flow-detail-toggle-bottom:${widget.sectionId}'),
                        label: isExpanded ? '收起' : '展开全文',
                        semanticsLabel: isExpanded ? '收起，${widget.title}' : '展开全文，${widget.title}',
                        onTap: isExpanded ? _collapseFromBottom : () => widget.onChanged(true),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 在不撐高標題列排版高度的前提下，讓標題列右側「收起」的 44×44 觸控範圍可跨越上下相鄰間距與卡片上緣命中。
class _HeaderPriorityHitBox extends SingleChildRenderObjectWidget {
  const _HeaderPriorityHitBox({required this.enabled, required this.targetKey, required super.child});

  final bool enabled;
  final GlobalKey targetKey;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderHeaderPriorityHitBox(enabled, targetKey);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderHeaderPriorityHitBox)
      ..enabled = enabled
      ..targetKey = targetKey;
  }
}

class _RenderHeaderPriorityHitBox extends RenderProxyBox {
  _RenderHeaderPriorityHitBox(this.enabled, this.targetKey);

  bool enabled;
  GlobalKey targetKey;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!hasSize || !size.contains(position)) return false;
    if (enabled) {
      final targetObj = targetKey.currentContext?.findRenderObject();
      if (targetObj is RenderBox && targetObj.attached && targetObj.hasSize) {
        final origin = targetObj.localToGlobal(Offset.zero, ancestor: this);
        final center = origin + Offset(targetObj.size.width / 2, targetObj.size.height / 2);
        final hitRect = Rect.fromCenter(
          center: center,
          width: math.max(44.0, targetObj.size.width),
          height: math.max(44.0, targetObj.size.height),
        );
        if (hitRect.contains(position)) {
          final clamped = Offset(
            (position.dx - origin.dx).clamp(0.0, math.max(0.0, targetObj.size.width - 0.01)),
            (position.dy - origin.dy).clamp(0.0, math.max(0.0, targetObj.size.height - 0.01)),
          );
          if (targetObj.hitTest(result, position: clamped)) return true;
        }
      }
    }
    return super.hitTest(result, position: position);
  }
}

class _StepMarkdownHeaderCollapseButton extends StatefulWidget {
  const _StepMarkdownHeaderCollapseButton({super.key, required this.semanticsLabel, required this.onTap});

  final String semanticsLabel;
  final VoidCallback onTap;

  @override
  State<_StepMarkdownHeaderCollapseButton> createState() => _StepMarkdownHeaderCollapseButtonState();
}

class _StepMarkdownHeaderCollapseButtonState extends State<_StepMarkdownHeaderCollapseButton> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final resolvedColor = c.link == c.brand ? (theme.dark ? const Color(0xFF6FA3D8) : const Color(0xFF2B6CB0)) : c.link;
    final fg = _hover ? mix(c.fg, 0.2, resolvedColor, space: MixSpace.srgb) : resolvedColor;

    return TouchHitPad(
      minWidth: 44,
      minHeight: 44,
      enabled: touch,
      child: FocusTap(
        onTap: widget.onTap,
        radius: 4 * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          enabled: true,
          label: widget.semanticsLabel,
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
                padding: EdgeInsets.symmetric(horizontal: 4 * k),
                child: Text(
                  '收起',
                  style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w500, color: fg),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _StepMarkdownBottomToggleBar extends StatefulWidget {
  const _StepMarkdownBottomToggleBar({
    super.key,
    required this.label,
    required this.semanticsLabel,
    required this.onTap,
  });

  final String label;
  final String semanticsLabel;
  final VoidCallback onTap;

  @override
  State<_StepMarkdownBottomToggleBar> createState() => _StepMarkdownBottomToggleBarState();
}

class _StepMarkdownBottomToggleBarState extends State<_StepMarkdownBottomToggleBar> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final resolvedColor = c.link == c.brand ? (theme.dark ? const Color(0xFF6FA3D8) : const Color(0xFF2B6CB0)) : c.link;
    final fg = _hover ? mix(c.fg, 0.2, resolvedColor, space: MixSpace.srgb) : resolvedColor;
    final bg = _hover && !touch ? mix(c.fg, theme.dark ? 0.06 : 0.035, c.panelBg, space: MixSpace.srgb) : c.panelBg;

    return TouchHitPad(
      minWidth: 44,
      minHeight: 44,
      enabled: touch,
      child: FocusTap(
        onTap: widget.onTap,
        radius: 0,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          enabled: true,
          label: widget.semanticsLabel,
          onTap: widget.onTap,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: touch ? MouseCursor.defer : SystemMouseCursors.click,
            onEnter: touch ? null : (_) => setState(() => _hover = true),
            onExit: touch ? null : (_) => setState(() => _hover = false),
            child: NoSelectTap(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: Container(
                constraints: BoxConstraints(minHeight: touch ? 44.0 : 28 * k),
                padding: EdgeInsets.symmetric(horizontal: 10 * k),
                alignment: Alignment.centerLeft,
                decoration: BoxDecoration(
                  color: bg,
                  border: Border(
                    top: BorderSide(color: c.border, width: k),
                  ),
                ),
                child: Text(
                  widget.label,
                  style: TapText.sans(11.6, weight: FontWeight.w500, color: fg),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 安全的方案 Markdown 渲染元件：不載入任何遠端或本機圖片、不解析或執行原始 HTML、不自動開啟本機檔案連結。
class _SafePlanMarkdownBody extends StatelessWidget {
  const _SafePlanMarkdownBody({required this.markdown});

  final String markdown;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    if (markdown.trim().isEmpty) {
      return Text('暂无方案内容', style: TapText.sans(12.0, color: c.mutedFg));
    }
    return MarkdownView(
      markdown,
      fontSize: 12.6,
      lineHeight: 1.55,
      compact: true,
      richPreview: false,
      image: null,
      richImage: null,
      onFile: null,
      onFileAt: null,
      onLink: (_) {},
      codeBlockTools: false,
      live: false,
      shrinkWrap: true,
    );
  }
}

class _RequirementSummaryPane extends StatelessWidget {
  const _RequirementSummaryPane({
    required this.snapshot,
    required this.selected,
    required this.hasPlanDocument,
    required this.controller,
    this.scrollController,
    required this.inSheet,
    this.utcOffsetMinutes,
  });

  final FlowDiagramSnapshot snapshot;
  final FlowDiagramSelected selected;
  final bool hasPlanDocument;
  final TeamFlowDiagramController controller;
  final ScrollController? scrollController;
  final bool inSheet;
  final int? utcOffsetMinutes;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final items = buildRequirementSummaryItems(snapshot, selectedOverride: selected);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!inSheet || hasPlanDocument)
          Container(
            padding: EdgeInsets.fromLTRB(12 * k, 8.5 * k, 12 * k, 8.5 * k),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: c.border, width: k),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '本需求摘要 · ${selected.id}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(12.6, weight: FontWeight.w700, color: c.fg),
                  ),
                ),
                if (hasPlanDocument)
                  SegmentedSwitch<FlowRightPaneTab>(
                    compact: true,
                    semanticsLabel: '方案与摘要切换',
                    value: controller.rightTab,
                    onChanged: controller.setRightTab,
                    items: const [
                      SegmentedSwitchItem(
                        value: FlowRightPaneTab.planDocument,
                        label: '正文',
                        itemKey: ValueKey('flow-right-tab:plan'),
                      ),
                      SegmentedSwitchItem(
                        value: FlowRightPaneTab.summary,
                        label: '需求摘要',
                        itemKey: ValueKey('flow-right-tab:summary'),
                      ),
                    ],
                  )
                else
                  Text('由新到旧', style: TapText.sans(11.2, color: c.mutedFg)),
              ],
            ),
          ),
        Expanded(
          child: ListView(
            controller: scrollController,
            padding: EdgeInsets.all(14 * k),
            children: [
              if (items.isEmpty)
                Text('暂无已记录的步骤摘要', style: TapText.sans(12.0, color: c.mutedFg))
              else
                for (var i = 0; i < items.length; i++) ...[
                  if (i > 0)
                    Padding(
                      padding: EdgeInsets.symmetric(vertical: 7 * k),
                      child: Container(height: k, color: c.border),
                    ),
                  _SummaryRecordTile(
                    item: items[i],
                    utcOffsetMinutes: utcOffsetMinutes,
                    onTap: () => controller.selectNode(items[i].nodeId),
                  ),
                ],
            ],
          ),
        ),
      ],
    );
  }
}

class _SummaryRecordTile extends StatelessWidget {
  const _SummaryRecordTile({required this.item, this.utcOffsetMinutes, required this.onTap});

  final FlowRequirementSummaryItem item;
  final int? utcOffsetMinutes;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);

    final (glyph, accent) = switch (item.tone) {
      FlowSummaryItemTone.running => ('●', c.brand),
      FlowSummaryItemTone.success => ('✓', c.success),
      FlowSummaryItemTone.warning => ('●', c.warning),
      FlowSummaryItemTone.danger => ('↩', c.destructive),
      FlowSummaryItemTone.quota => ('■', _quotaAccent(theme)),
      FlowSummaryItemTone.neutral => ('·', c.mutedFg),
    };
    final clockStr = item.at > 0 ? formatFlowClock(item.at, utcOffsetMinutes: utcOffsetMinutes) : null;
    final taskCode = item.taskCode;

    return FocusTap(
      onTap: onTap,
      radius: 4 * k,
      unit: k,
      child: Semantics(
        button: true,
        label: [if (taskCode != null) '任务 $taskCode', item.title].join('，'),
        onTap: onTap,
        excludeSemantics: true,
        child: NoSelectTap(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 2.5 * k,
            children: [
              LayoutBuilder(
                builder: (context, rowBox) {
                  final glyphStyle = TapText.sans(11.6, height: 17.5, weight: FontWeight.w700, color: accent);
                  final clockStyle = TapText.mono(11.2, height: 17.5, color: c.mutedFg);
                  final titleStyle = TapText.sans(12.0, height: 17.5, weight: FontWeight.w600, color: c.fg);
                  final codeStyle = TapText.mono(
                    11.0,
                    height: 17.5,
                    weight: FontWeight.w500,
                    color: c.mutedFg,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

                  var showCode = taskCode != null;
                  if (showCode && rowBox.maxWidth.isFinite) {
                    final baseStyle = DefaultTextStyle.of(context).style;
                    final scaler = MediaQuery.textScalerOf(context);
                    final dir = Directionality.of(context);
                    double measure(String s, TextStyle st) {
                      final tp = TextPainter(
                        text: TextSpan(text: s, style: baseStyle.merge(st)),
                        maxLines: 1,
                        textDirection: dir,
                        textScaler: scaler,
                      )..layout(maxWidth: double.infinity);
                      final w = tp.width;
                      tp.dispose();
                      return w;
                    }

                    final fixedW =
                        measure(glyph, glyphStyle) +
                        5 * k +
                        (clockStr != null ? (measure(clockStr, clockStyle) + 5 * k) : 0.0) +
                        5 * k +
                        measure(taskCode, codeStyle);
                    final minTitleWidth = scaler.scale(12.0) * 9.5;
                    if (rowBox.maxWidth - fixedW < minTitleWidth) {
                      showCode = false;
                    }
                  }

                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 5 * k,
                    children: [
                      Text(glyph, style: glyphStyle),
                      if (clockStr != null) Text(clockStr, style: clockStyle),
                      Expanded(child: Text(item.title, style: titleStyle)),
                      if (showCode) Text(taskCode!, maxLines: 1, style: codeStyle),
                    ],
                  );
                },
              ),
              () {
                final hasChanges = item.changes != null && (item.changes!.added > 0 || item.changes!.removed > 0);
                final spans = <InlineSpan>[];
                void addSep() {
                  if (spans.isNotEmpty) {
                    spans.add(
                      TextSpan(
                        text: ' · ',
                        style: TapText.sans(11.3, height: 16.5, color: c.mutedFg),
                      ),
                    );
                  }
                }

                if (item.detail != null && item.detail!.isNotEmpty) {
                  spans.add(
                    TextSpan(
                      text: item.detail!,
                      style: TapText.sans(11.4, height: 16.5, color: c.fg2),
                    ),
                  );
                }
                if (hasChanges) {
                  addSep();
                  spans.add(
                    TextSpan(
                      style: TapText.mono(10.8, height: 16.5, weight: FontWeight.w600),
                      children: [
                        TextSpan(
                          text: '+${item.changes!.added}',
                          style: TextStyle(color: c.success),
                        ),
                        TextSpan(
                          text: ' −${item.changes!.removed}',
                          style: TextStyle(color: c.destructive),
                        ),
                      ],
                    ),
                  );
                }
                if (item.durationText != null && item.durationText!.isNotEmpty) {
                  addSep();
                  spans.add(
                    TextSpan(
                      text: item.durationText!,
                      style: TapText.sans(11.2, height: 16.5, color: c.mutedFg),
                    ),
                  );
                }
                if (spans.isEmpty) return const SizedBox.shrink();
                return Padding(
                  padding: EdgeInsets.only(left: 15 * k),
                  child: Text.rich(TextSpan(children: spans)),
                );
              }(),
            ],
          ),
        ),
      ),
    );
  }
}
